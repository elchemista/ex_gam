Code.require_file("../helper.exs", __DIR__)

defmodule ExGAM.Core.LedgerStoreBoundaryTest do
  use ExUnit.Case, async: true

  alias ExGAM.Ledger
  alias ExGAM.Ledger.Store
  alias ExGAM.Ledger.Store.ETS
  alias ExGAM.Ledger.Writer

  defmodule HostStore do
    @behaviour ExGAM.Ledger.Store

    @impl true
    def append(domain, batch, payloads, revision, opts) do
      if Keyword.get(opts, :commit_first, false) do
        {:ok, _} =
          ETS.append(domain, batch, payloads, revision, Keyword.fetch!(opts, :backing_opts))
      end

      respond(:append, opts)
    end

    @impl true
    def load(_domain, opts), do: respond(:load, opts)
    @impl true
    def lookup_batch(_domain, _batch, opts), do: respond(:lookup_batch, opts)
    @impl true
    def export(_domain, opts), do: respond(:export, opts)

    defp respond(operation, opts) do
      send(Keyword.fetch!(opts, :observer), {:store_callback, operation, opts})

      case Keyword.fetch!(opts, :response) do
        :raise -> raise "private database credentials"
        :throw -> throw({:private, "database credentials"})
        :exit -> exit({:private, "database credentials"})
        {:reply, reply} -> reply
      end
    end
  end

  setup do
    server = start_supervised!({ETS, []})
    backing = {ETS, server: server}
    payloads = [%{"event" => "first"}, %{"event" => "second"}]
    assert {:ok, 2} = Store.append(backing, "tenant-A", "batch-A", payloads, 0, recorded_at: 1)

    assert {:ok, 1} =
             Store.append(backing, "tenant-B", "batch-B", [%{"other" => true}], 0, recorded_at: 1)

    {:ok, snapshot} = Ledger.load(backing, "tenant-A")
    {:ok, exported} = Ledger.export(backing, "tenant-A")

    %{
      backing: backing,
      server: server,
      payloads: payloads,
      snapshot: snapshot,
      exported: exported
    }
  end

  test "ETS stores one payload row per batch and seeks inside it without changing logical revisions",
       c do
    opts = [server: c.server]
    assert {:ok, 4} = Store.append(c.backing, "tenant-A", "second", c.payloads, 2, recorded_at: 2)
    assert {:ok, 4} = Store.append(c.backing, "tenant-A", "second", c.payloads, 2, recorded_at: 2)
    # Two domains, three batches, three idempotency records.
    assert :ets.info(:sys.get_state(c.server).table, :size) == 8
    assert {:ok, snapshot} = ETS.load("tenant-A", opts)
    assert {:ok, _} = Ledger.verify_snapshot(snapshot)

    for position <- 0..5 do
      assert {:ok, part} = ETS.load_from("tenant-A", position, opts)
      assert part.entries == Enum.drop(snapshot.entries, position)
      assert part.head_digest == snapshot.head_digest
    end

    assert {:ok, %{entries: entries}} = ETS.read_batch("tenant-A", 3, opts)
    assert entries == Enum.drop(snapshot.entries, 2)
    assert {:error, :ledger_cursor_inside_batch} = ETS.read_batch("tenant-A", 4, opts)
    assert :not_found = ETS.read_batch("tenant-A", 5, opts)
    assert :not_found = ETS.read_batch("absent", 1, opts)
  end

  test "cold pages preserve batch boundaries, revisions, digest chain and retries across Domains" do
    {:ok, pid} = ETS.start_link(hot_entries: 4, compressed: true)
    opts = [server: pid]
    table = :sys.get_state(pid).table
    payloads = [%{"value" => "original"}, %{"value" => "other"}]

    for domain <- ["a", "b"], n <- 0..5 do
      revision = 2 * n

      assert {:ok, _} =
               ETS.append(domain, "id-#{n}", payloads, revision, opts ++ [recorded_at: 1])
    end

    for domain <- ["a", "b"] do
      assert [{_, page}] = :ets.lookup(table, {:archive, domain, 1})
      assert is_binary(page)
      assert :ets.lookup(table, {:entries, domain, 3}) == []
      assert [{_, [_, _]}] = :ets.lookup(table, {:entries, domain, 9})
      assert {:ok, full} = ETS.load(domain, opts)
      assert {:ok, _} = Ledger.verify_snapshot(full)

      for offset <- 0..12 do
        assert {:ok, suffix} = ETS.load_from(domain, offset, opts)
        assert suffix.entries == Enum.drop(full.entries, offset)
      end

      for n <- 0..5 do
        assert {:ok, batch} = ETS.read_batch(domain, 2 * n + 1, opts)
        assert batch.entries == Enum.slice(full.entries, 2 * n, 2)
        assert {:error, :ledger_cursor_inside_batch} = ETS.read_batch(domain, 2 * n + 2, opts)
      end

      assert {:ok, 2} = ETS.append(domain, "id-0", payloads, 0, opts ++ [recorded_at: 1])

      assert {:error, _} =
               ETS.append(domain, "id-0", [%{"other" => 1}], 0, opts ++ [recorded_at: 1])

      assert {:ok, ^full} = ETS.load(domain, opts)
    end

    GenServer.stop(pid)
  end

  test "an old batch stays intact until its last entry leaves the hot window" do
    assert {:error, :invalid_ledger_ets_hot_entries} = ETS.start_link(hot_entries: 0)
    {:ok, pid} = ETS.start_link(hot_entries: 2)
    table = :sys.get_state(pid).table
    opts = [server: pid]

    assert {:ok, 4} =
             ETS.append("d", "first", List.duplicate(%{"n" => 1}, 4), 0, opts ++ [recorded_at: 1])

    assert {:ok, 5} = ETS.append("d", "next", [%{"n" => 2}], 4, opts ++ [recorded_at: 1])
    assert [] == :ets.lookup(table, {:archive, "d", 1})

    assert {:error, :ambiguous} =
             ETS.append(
               "d",
               "end",
               [%{"n" => 3}],
               5,
               opts ++ [recorded_at: 1, fault: :after_commit]
             )

    assert {:ok, 6} = ETS.append("d", "end", [%{"n" => 3}], 5, opts ++ [recorded_at: 1])
    assert [{_, data}] = :ets.lookup(table, {:archive, "d", 1})
    assert is_binary(data)
    assert {:ok, snapshot} = ETS.load("d", opts)
    assert {:ok, _} = Ledger.verify_snapshot(snapshot)
    GenServer.stop(pid)
  end

  test "normalization preserves host options without executing callbacks" do
    config = host(:raise, timeout: 123)
    assert Store.normalize(config) == {:ok, config}
    assert Store.normalize(HostStore) == {:ok, {HostStore, []}}
    refute_received {:store_callback, _, _}
  end

  test "the ETS adapter rejects malformed startup, cursors and missing owner bindings" do
    assert {:error, :invalid_ledger_ets_options} = ETS.start_link(nil)
    assert {:error, :invalid_ledger_ets_compressed} = ETS.start_link(compressed: :yes)
    assert {:error, :invalid_ledger_cursor} = ETS.load_from("tenant-A", -1, [])
    assert {:error, :invalid_ledger_cursor} = ETS.read_batch("tenant-A", 0, [])
    assert {:error, :ledger_ets_store_server_required} = ETS.load("tenant-A", [])
  end

  test "malformed adapter options are rejected before callback invocation" do
    for options <- [["bad"], %{}, nil] do
      assert {:error, _} = Store.normalize({HostStore, options})

      assert {:error, :invalid_ledger_store_options} =
               Store.load(host(:raise), "tenant-A", options)
    end

    refute_received {:store_callback, _, _}
  end

  test "missing callbacks are configuration errors, not uncertain commits" do
    assert {:error, {:ledger_store_callback_missing, __MODULE__, :append, 5}} =
             Store.append(__MODULE__, "tenant-A", "batch", [%{}], 0, [])
  end

  test "an unavailable module is detected before attempting I/O" do
    assert {:error, {:ledger_store_not_loaded, NotAnExistingLedgerAdapter}} =
             Store.load(NotAnExistingLedgerAdapter, "tenant-A", [])
  end

  test "call-specific options override adapter defaults without dropping private host configuration" do
    assert :not_found =
             Store.load(host({:reply, :not_found}, timeout: 10, private: :handle), "tenant-A",
               timeout: 20
             )

    assert_receive {:store_callback, :load, opts}
    assert opts[:timeout] == 20
    assert opts[:private] == :handle
  end

  for kind <- [:raise, :throw, :exit] do
    test "#{kind} after a real append is ambiguous and the complete batch remains recoverable",
         c do
      config =
        host(unquote(kind), commit_first: true, backing_opts: [server: c.server, recorded_at: 2])

      assert {:error, :ambiguous} =
               Store.append(config, "tenant-A", "batch-next", [%{"next" => 3}], 2, [])

      assert {:ok, snapshot} = Ledger.load(c.backing, "tenant-A")
      assert snapshot.revision == 3
      assert Enum.map(snapshot.entries, & &1.payload) == c.payloads ++ [%{"next" => 3}]
      assert {:ok, %{last_revision: 3}} = Ledger.lookup_batch(c.backing, "tenant-A", "batch-next")

      assert {:ok, 3} =
               Store.append(c.backing, "tenant-A", "batch-next", [%{"next" => 3}], 2,
                 recorded_at: 2
               )

      assert Ledger.load(c.backing, "tenant-A") == {:ok, snapshot}
    end
  end

  test "a malformed append acknowledgment cannot be promoted to success", c do
    for reply <- [:ok, nil, true, {:ok, -1}, {:ok, 1.0}, {:ok, %{revision: 3}}] do
      assert Store.append(host({:reply, reply}), "tenant-A", "batch-next", [%{}], 2, []) ==
               {:error, :ambiguous}
    end

    assert Ledger.load(c.backing, "tenant-A") == {:ok, c.snapshot}
  end

  test "an explicit CAS conflict remains distinguishable from uncertainty" do
    assert Store.append(host({:reply, {:error, :conflict}}), "tenant-A", "batch", [%{}], 2, []) ==
             {:error, :conflict}
  end

  test "an explicit storage rejection is not converted into a false success" do
    assert Store.append(host({:reply, {:error, :disk_full}}), "tenant-A", "batch", [%{}], 2, []) ==
             {:error, :disk_full}
  end

  for operation <- [:load, :lookup_batch, :export] do
    test "#{operation} distinguishes not-found from backend failure" do
      assert invoke(unquote(operation), host({:reply, :not_found})) == :not_found
      assert invoke(unquote(operation), host({:reply, {:error, :offline}})) == {:error, :offline}
    end

    test "#{operation} contains exceptions without exposing private diagnostic text" do
      assert invoke(unquote(operation), host(:raise)) ==
               {:error, {:ledger_store_exception, HostStore, unquote(operation), RuntimeError}}
    end

    test "#{operation} contains throws and exits without exposing private terms" do
      for kind <- [:throw, :exit] do
        assert invoke(unquote(operation), host(kind)) ==
                 {:error, {:ledger_store_failure, HostStore, unquote(operation), kind}}
      end
    end

    test "#{operation} rejects non-map success replies" do
      for value <- [nil, true, [], 1, "snapshot"] do
        assert invoke(unquote(operation), host({:reply, {:ok, value}})) ==
                 {:error, {:invalid_ledger_store_reply, HostStore, unquote(operation)}}
      end
    end
  end

  test "public load verifies a valid snapshot returned by a host adapter", c do
    assert Ledger.load(host({:reply, {:ok, c.snapshot}}), "tenant-A") == {:ok, c.snapshot}
  end

  test "public load rejects another tenant's otherwise valid snapshot", c do
    {:ok, other} = Ledger.load(c.backing, "tenant-B")

    assert {:error, :ledger_domain_mismatch} =
             Ledger.load(host({:reply, {:ok, other}}), "tenant-A")
  end

  test "public export rejects another tenant's otherwise valid export", c do
    {:ok, other} = Ledger.export(c.backing, "tenant-B")

    assert {:error, :ledger_domain_mismatch} =
             Ledger.export(host({:reply, {:ok, other}}), "tenant-A")

    assert Ledger.export(host({:reply, {:ok, c.exported}}), "tenant-A") == {:ok, c.exported}
  end

  test "public load checks entry digests instead of trusting snapshot shape", c do
    [entry | rest] = c.snapshot.entries
    altered = %{entry | payload: %{"forged" => true}}
    snapshot = %{c.snapshot | entries: [altered | rest]}

    assert {:error, {:ledger_entry_digest_mismatch, 1}} =
             Ledger.load(host({:reply, {:ok, snapshot}}), "tenant-A")
  end

  test "public export checks entry digests instead of trusting a successful adapter response",
       c do
    [entry | rest] = c.exported["entries"]

    exported =
      Map.put(c.exported, "entries", [Map.put(entry, "payload", %{"forged" => true}) | rest])

    assert {:error, {:ledger_entry_digest_mismatch, 1}} =
             Ledger.export(host({:reply, {:ok, exported}}), "tenant-A")
  end

  test "a snapshot summary cannot hide a truncated atomic batch", c do
    [first | _] = c.snapshot.entries
    snapshot = %{c.snapshot | entries: [first], revision: 1, head_digest: first.digest}

    assert {:error, {:incomplete_ledger_batch, "batch-A"}} =
             Ledger.load(host({:reply, {:ok, snapshot}}), "tenant-A")
  end

  test "invalid domain identifiers never reach the adapter" do
    for domain <- [nil, 1, ""] do
      assert {:error, _} = Ledger.load(host(:raise), domain)
      assert {:error, _} = Ledger.export(host(:raise), domain)
      assert {:error, _} = Ledger.lookup_batch(host(:raise), domain, "batch")
    end

    refute_received {:store_callback, _, _}
  end

  test "invalid lookup batch identifiers never reach the adapter" do
    for batch <- [nil, 1, ""] do
      assert {:error, _} = Ledger.lookup_batch(host(:raise), "tenant-A", batch)
    end

    refute_received {:store_callback, _, _}
  end

  test "writer preserves identity validation errors instead of blaming a valid timestamp" do
    for {domain, batch, payloads, revision} <- [
          {"", "batch", [%{}], 0},
          {"tenant-A", "", [%{}], 0},
          {"tenant-A", "batch", [%{}], 0.0},
          {"tenant-A", "batch", [], 0},
          {"tenant-A", "batch", ["not a payload"], 0}
        ] do
      assert {:error, reason} = Ledger.batch_identity(domain, batch, payloads, revision)

      assert Writer.append(host(:raise), domain, batch, payloads, revision, recorded_at: 0) ==
               {:error, reason}
    end

    refute_received {:store_callback, _, _}
  end

  test "writer distinguishes malformed options from a missing or malformed acquisition time" do
    for opts <- [nil, %{}, ["bad"], [{:recorded_at, 1} | :broken]] do
      assert Writer.append(host(:raise), "tenant-A", "batch", [%{}], 0, opts) ==
               {:error, :invalid_ledger_options}
    end

    for opts <- [
          [],
          [recorded_at: nil],
          [recorded_at: false],
          [recorded_at: -1],
          [recorded_at: 1.0],
          [recorded_at: {:error, :forged_validation_error}]
        ] do
      assert Writer.append(host(:raise), "tenant-A", "batch", [%{}], 0, opts) ==
               {:error, :ledger_recorded_at_required}
    end

    refute_received {:store_callback, _, _}
  end

  test "writer preserves store conflicts and ambiguous replies after valid local validation" do
    for reply <- [{:error, :conflict}, {:error, :ambiguous}, {:error, :disk_full}] do
      assert Writer.append(host({:reply, reply}), "tenant-A", "batch", [%{}], 0, recorded_at: 0) ==
               reply

      assert_receive {:store_callback, :append, opts}
      assert opts[:recorded_at] === 0
    end
  end

  test "writer commits a real atomic batch once and keeps its acquisition time", c do
    assert {:ok, 4} =
             Writer.append(c.backing, "tenant-A", "writer-batch", c.payloads, 2, recorded_at: 7)

    assert {:ok, snapshot} = Ledger.load(c.backing, "tenant-A")
    assert Enum.map(Enum.drop(snapshot.entries, 2), & &1.recorded_at) == [7, 7]

    assert {:ok, 4} =
             Writer.append(c.backing, "tenant-A", "writer-batch", c.payloads, 2, recorded_at: 7)

    assert Ledger.load(c.backing, "tenant-A") === {:ok, snapshot}
  end

  defp host(response, opts \\ []),
    do: {HostStore, Keyword.merge([observer: self(), response: response], opts)}

  defp invoke(:load, store), do: Store.load(store, "tenant-A", [])
  defp invoke(:lookup_batch, store), do: Store.lookup_batch(store, "tenant-A", "batch-A", [])
  defp invoke(:export, store), do: Store.export(store, "tenant-A", [])
end
