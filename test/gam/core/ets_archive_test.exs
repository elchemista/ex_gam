Code.require_file("../helper.exs", __DIR__)

defmodule ExGAM.Core.ETSArchiveTest do
  use ExUnit.Case, async: true

  alias ExGAM.Ledger
  alias ExGAM.Ledger.{Entry, Reader}
  alias ExGAM.Ledger.Store.{ETS, Support}

  test "retained keys detach from large transport frames and still identify the same request" do
    opts = [server: start_supervised!({ETS, compressed: true, hot_entries: 1}), recorded_at: 1]
    frame = :binary.copy("ab", 1_000_000)
    domain = binary_part(frame, 0, 72)
    id = binary_part(frame, 101, 80)
    payloads = [%{"value" => 1}]

    assert {:ok, 1} = ETS.append(domain, id, payloads, 0, opts)
    assert {:ok, %{entries: [first]}} = ETS.load(domain, server: opts[:server])
    assert :binary.referenced_byte_size(first.domain_ref) == byte_size(domain)
    assert :binary.referenced_byte_size(first.batch_id) == byte_size(id)

    assert {:ok, 2} = ETS.append(domain, "other", payloads, 1, opts)
    table = :sys.get_state(opts[:server]).table

    assert [{{:batch, key, batch}, {0, 1, <<_::binary-size(64)>>}}] =
             :ets.lookup(table, {:batch, domain, id})

    assert :binary.referenced_byte_size(key) == byte_size(domain)
    assert :binary.referenced_byte_size(batch) == byte_size(id)

    assert {:ok, identity} = Entry.batch_identity(domain, id, payloads, 0)
    expected = Support.batch_info(id, identity, 0, first)
    assert {:ok, ^expected} = ETS.lookup_batch(domain, id, server: opts[:server])
    assert {:ok, 1} = ETS.append(domain, id, payloads, 0, opts)
    assert {:error, {:batch_identity_conflict, ^id}} = ETS.append(domain, id, [%{}], 0, opts)
  end

  test "a running owner can still read its earlier uncompressed batch index" do
    pid = start_supervised!({ETS, []})
    assert {:ok, 1} = ETS.append("d", "b", [%{}], 0, server: pid, recorded_at: 1)
    assert {:ok, info} = ETS.lookup_batch("d", "b", server: pid)

    :sys.replace_state(pid, fn state ->
      true =
        :ets.insert(
          state.table,
          {{:batch, "d", "b"}, {info.identity_digest, 0, 1, info.head_digest}}
        )

      state
    end)

    assert {:ok, ^info} = ETS.lookup_batch("d", "b", server: pid)
    assert {:ok, 1} = ETS.append("d", "b", [%{}], 0, server: pid, recorded_at: 2)
  end

  test "the unread page follows only its exact domain and revision and is released on idle" do
    pid = start_supervised!({ETS, compressed: true, hot_entries: 4})
    opts = [server: pid]

    for domain <- ["a", "b"], n <- 1..8 do
      payloads = [%{"text" => "private-value-#{domain}-#{n}"}]

      assert {:ok, ^n} =
               ETS.append(domain, "id-#{n}", payloads, n - 1, server: pid, recorded_at: n)
    end

    assert {:ok, _} = ETS.read_batch("a", 1, opts)
    assert %{replay: [%{revision: 2}, _, _]} = :sys.get_state(pid)
    refute inspect(:sys.get_status(pid), limit: :infinity) =~ "private-value"
    assert {:ok, %{entries: [%{domain_ref: "b", revision: 2}]}} = ETS.read_batch("b", 2, opts)
    assert {:ok, %{entries: [%{domain_ref: "b", revision: 3}]}} = ETS.read_batch("b", 3, opts)
    assert %{replay: [%{revision: 4}]} = :sys.get_state(pid)
    assert {:ok, %{entries: [%{revision: 1}]}} = ETS.read_batch("b", 1, opts)
    send(pid, :timeout)
    refute Map.has_key?(:sys.get_state(pid), :replay)
    assert {:ok, _} = ETS.read_batch("a", 1, opts)
    assert {:ok, _} = ETS.head("a", opts)
    refute Map.has_key?(:sys.get_state(pid), :replay)
  end

  test "an oversized batch never leaves an inflated tail in the owner" do
    pid = start_supervised!({ETS, compressed: true, hot_entries: 2})
    big = [%{"payload" => :binary.copy("a", 530_000)}]
    assert {:ok, 1} = ETS.append("d", "big", big, 0, server: pid, recorded_at: 1)

    for n <- 2..4 do
      assert {:ok, ^n} = ETS.append("d", "small-#{n}", [%{}], n - 1, server: pid, recorded_at: n)
    end

    assert {:ok, %{entries: [entry]}} = ETS.read_batch("d", 1, server: pid)
    assert entry.payload == hd(big)
    refute Map.has_key?(:sys.get_state(pid), :replay)
  end

  test "mixed batches traverse the default hot boundary with one immutable history" do
    pid = start_supervised!({ETS, compressed: true})
    opts = [server: pid]
    sizes = List.duplicate([1, 3, 70, 5], 16) |> List.flatten()

    head =
      Enum.reduce(sizes, 0, fn k, n ->
        payload = %{kind: :sample, n: n}
        next = n + k

        assert {:ok, ^next} =
                 ETS.append("d", "batch-#{n}", List.duplicate(payload, k), n,
                   server: pid,
                   recorded_at: n
                 )

        next
      end)

    assert [{_, page}] = :ets.lookup(:sys.get_state(pid).table, {:archive, "d", 1})
    assert is_binary(page)
    assert {:ok, %{revision: ^head} = snapshot} = ETS.load("d", opts)
    assert {:ok, _} = Ledger.verify_snapshot(snapshot)

    for after_revision <- [0, 3, 73, 74, 500, head - 1, head] do
      assert {:ok, part} = ETS.load_from("d", after_revision, opts)
      assert part.entries === Enum.drop(snapshot.entries, after_revision)
    end

    cursor = %{revision: 0, head_digest: Entry.genesis_digest()}

    assert {:ok, ^head} =
             Reader.reduce({ETS, opts}, "d", cursor, 0, fn batch, count ->
               assert hd(batch).revision == count + 1
               assert length(batch) == hd(batch).batch_size
               {:ok, count + length(batch)}
             end)

    refute Map.has_key?(:sys.get_state(pid), :replay)
  end
end
