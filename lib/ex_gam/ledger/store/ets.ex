defmodule ExGAM.Ledger.Store.ETS do
  @moduledoc """
  Volatile ETS Store for Domain ledgers.

  One GenServer owns a protected ETS table and serializes compare-and-swap
  transitions. A batch becomes acknowledged only in the same callback that
  installs every linked Entry and its idempotency index. This adapter is
  intended for development, tests, and ephemeral Domains; it makes no
  durability claim across owner-process failure.

  Each recent batch has one row for its ordered Entries and one for its identity.
  A separate cursor tracks the Domain head. Appending or
  looking up an identity never copies prior history onto the owner's heap;
  only load/export reconstruct a complete snapshot. One ETS insert publishes
  the new Entries, cursor and batch identity together.

  `:compressed` (default `false`) trades per-row encoding/decoding work for a
  smaller table. It does not change batch visibility or durability guarantees.

  `:hot_entries` keeps a minimum number of recent revisions in ordinary
  batch rows per Domain. Older complete batches share compressed pages.
  It defaults to 1,000 with `:compressed` enabled and `:infinity` otherwise.

  `:fault_injection` (or `:fault`) may be set to `:before_commit` or
  `:after_commit`. Both return `{:error, :ambiguous}`; the latter installs the
  batch first, allowing recovery code to exercise identity lookup.
  """

  use GenServer

  @behaviour ExGAM.Ledger.Store

  alias ExGAM.Ledger
  alias ExGAM.Ledger.Entry
  alias ExGAM.Ledger.Store.ETS.Archive
  alias ExGAM.Ledger.Store.Support

  @start_options [
    :name,
    :timeout,
    :debug,
    :spawn_opt,
    :hibernate_after,
    :compressed,
    :hot_entries
  ]
  @read_options [:server, :timeout]
  @append_options @read_options ++ [:recorded_at, :fault_injection, :fault]

  @type append_context :: %{
          revision: non_neg_integer(),
          head_digest: Entry.digest(),
          batches: %{optional(String.t()) => Ledger.batch_info()}
        }

  @doc "Starts an empty volatile ledger Store."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ [])

  def start_link(opts) when is_list(opts) do
    with :ok <- validate_options(opts, @start_options),
         compressed when is_boolean(compressed) <- Keyword.get(opts, :compressed, false) do
      keep = Keyword.get(opts, :hot_entries, if(compressed, do: 1_000, else: :infinity))

      if keep == :infinity or (is_integer(keep) and keep > 0) do
        GenServer.start_link(
          __MODULE__,
          {compressed, keep},
          Keyword.drop(opts, [:compressed, :hot_entries])
        )
      else
        {:error, :invalid_ledger_ets_hot_entries}
      end
    else
      {:error, _} = error -> error
      _invalid -> {:error, :invalid_ledger_ets_compressed}
    end
  end

  def start_link(_opts), do: {:error, :invalid_ledger_ets_options}

  @impl ExGAM.Ledger.Store
  def append(domain_ref, batch_id, payloads, expected_revision, opts) do
    with :ok <- validate_options(opts, @append_options),
         {:ok, server} <- server(opts) do
      GenServer.call(
        server,
        {:append, domain_ref, batch_id, payloads, expected_revision, opts},
        timeout(opts, :infinity)
      )
    end
  end

  @impl ExGAM.Ledger.Store
  def load(domain_ref, opts) do
    with :ok <- validate_options(opts, @read_options),
         {:ok, server} <- server(opts) do
      GenServer.call(server, {:load, domain_ref}, timeout(opts, 30_000))
    end
  end

  @impl ExGAM.Ledger.Store
  def load_from(domain_ref, revision, opts)
      when is_integer(revision) and revision >= 0 do
    with :ok <- validate_options(opts, @read_options),
         {:ok, server} <- server(opts) do
      GenServer.call(server, {:load_from, domain_ref, revision}, timeout(opts, 30_000))
    end
  end

  def load_from(_domain_ref, _revision, _opts), do: {:error, :invalid_ledger_cursor}

  @impl ExGAM.Ledger.Store
  def head(domain_ref, opts) do
    with :ok <- validate_options(opts, @read_options),
         {:ok, server} <- server(opts) do
      GenServer.call(server, {:head, domain_ref}, timeout(opts, 30_000))
    end
  end

  @impl ExGAM.Ledger.Store
  def read_batch(domain_ref, first_revision, opts)
      when is_integer(first_revision) and first_revision > 0 do
    with :ok <- validate_options(opts, @read_options),
         {:ok, server} <- server(opts) do
      GenServer.call(server, {:read_batch, domain_ref, first_revision}, timeout(opts, 30_000))
    end
  end

  def read_batch(_domain_ref, _revision, _opts), do: {:error, :invalid_ledger_cursor}

  @impl ExGAM.Ledger.Store
  def lookup_batch(domain_ref, batch_id, opts) do
    with :ok <- validate_options(opts, @read_options),
         {:ok, server} <- server(opts) do
      GenServer.call(server, {:lookup_batch, domain_ref, batch_id}, timeout(opts, 30_000))
    end
  end

  @impl ExGAM.Ledger.Store
  def export(domain_ref, opts) do
    # Capture one coherent snapshot under the owner's serialization, then hash
    # and encode in the caller. A host can use a short-lived Task for exports;
    # neither its temporary heap nor verification work belongs in the writer.
    with {:ok, snapshot} <- load(domain_ref, opts) do
      Ledger.export_snapshot(snapshot)
    end
  end

  @impl GenServer
  def init({compressed, keep}) do
    # Only this owner reads/writes the table; read_concurrency adds no benefit.
    options =
      if compressed, do: [:compressed, :ordered_set, :protected], else: [:ordered_set, :protected]

    table = :ets.new(__MODULE__, options)
    {:ok, %{table: table, hot_entries: keep}}
  end

  @impl GenServer
  def handle_call(
        {:read_batch, domain, revision},
        _from,
        %{replay: [%Entry{domain_ref: domain, revision: revision} | _] = entries} = state
      ) do
    read_at(entries, state)
  end

  # A non-sequential read or any other operation releases the previous page.
  def handle_call(request, from, %{replay: _} = state),
    do: handle_call(request, from, Map.delete(state, :replay))

  def handle_call(
        {:append, domain_ref, batch_id, payloads, expected_revision, opts},
        _from,
        state
      ) do
    reply_and_state =
      with {:ok, identity} <-
             Entry.batch_identity(domain_ref, batch_id, payloads, expected_revision),
           {:ok, recorded_at} <- Support.recorded_at(opts),
           {:ok, fault} <- Support.fault_phase(opts) do
        domain = append_context(state.table, domain_ref, batch_id)

        append_batch(
          state,
          domain,
          {domain_ref, batch_id},
          payloads,
          expected_revision,
          recorded_at,
          identity,
          fault
        )
      else
        {:error, _reason} = error -> {error, state}
      end

    {reply, state} = reply_and_state
    {:reply, reply, state}
  end

  def handle_call({:load, domain_ref}, _from, state) do
    {:reply, load_snapshot(state.table, domain_ref), state}
  end

  def handle_call({:load_from, domain_ref, revision}, _from, state) do
    {:reply, load_snapshot(state.table, domain_ref, revision), state}
  end

  def handle_call({:head, domain_ref}, _from, state) do
    {:reply, lookup(state.table, {:domain, domain_ref}), state}
  end

  def handle_call({:read_batch, domain_ref, first_revision}, _from, state) do
    case lookup(state.table, {:domain, domain_ref}) do
      {:ok, %{revision: head}} when first_revision <= head ->
        read_at(Archive.from(state.table, domain_ref, first_revision), state)

      _ ->
        {:reply, :not_found, state}
    end
  end

  def handle_call({:lookup_batch, domain_ref, batch_id}, _from, state) do
    {:reply, batch_info(state.table, domain_ref, batch_id), state}
  end

  @impl GenServer
  def handle_info(:timeout, %{replay: _} = state),
    do: {:noreply, Map.delete(state, :replay), :hibernate}

  def handle_info(_message, state), do: {:noreply, Map.delete(state, :replay)}

  @impl GenServer
  def format_status(status), do: %{status | state: Map.delete(status.state, :replay)}

  # A verified traversal asks for exactly the next batch. Keep only the unread
  # tail of one immutable page across these calls, never one page per Domain.
  # A batch larger than the normal page budget is stored alone and leaves no tail.
  defp read_at([%Entry{batch_index: 0} = first | _] = page, state) do
    case Entry.verify(first) do
      :ok ->
        {entries, rest} = Enum.split(page, first.batch_size)
        last = List.last(entries)

        snapshot = %{
          domain_ref: first.domain_ref,
          revision: last.revision,
          head_digest: last.digest,
          entries: entries,
          recovery: nil
        }

        if rest == [],
          do: {:reply, {:ok, snapshot}, Map.delete(state, :replay)},
          else: {:reply, {:ok, snapshot}, Map.put(state, :replay, rest), 1_000}

      error ->
        {:reply, error, Map.delete(state, :replay)}
    end
  end

  defp read_at(_, state), do: {:reply, {:error, :ledger_cursor_inside_batch}, state}

  @spec append_batch(
          map(),
          append_context(),
          {String.t(), String.t()},
          [map()],
          non_neg_integer(),
          non_neg_integer(),
          Entry.digest(),
          nil | :before_commit | :after_commit
        ) :: {{:ok, non_neg_integer()} | {:error, term()}, map()}
  defp append_batch(
         state,
         domain,
         {domain_ref, batch_id},
         payloads,
         expected_revision,
         recorded_at,
         identity,
         fault
       ) do
    case Support.append_status(domain, batch_id, identity, expected_revision, fault) do
      {:existing, revision} ->
        {{:ok, revision}, state}

      {:error, reason} ->
        {{:error, reason}, state}

      :new ->
        commit_batch(
          state,
          domain,
          {domain_ref, batch_id},
          payloads,
          expected_revision,
          recorded_at,
          identity,
          fault
        )
    end
  end

  @spec commit_batch(
          map(),
          append_context(),
          {String.t(), String.t()},
          [map()],
          non_neg_integer(),
          non_neg_integer(),
          Entry.digest(),
          nil | :after_commit
        ) :: {{:ok, non_neg_integer()} | {:error, term()}, map()}
  defp commit_batch(
         state,
         domain,
         {domain_ref, batch_id},
         payloads,
         expected_revision,
         recorded_at,
         identity,
         fault
       ) do
    # Domain and batch keys survive even after the payload is archived.
    # A short slice of a transport frame must not pin that frame indefinitely.
    domain_ref = detach_key(domain_ref)
    batch_id = detach_key(batch_id)

    case Entry.build_batch(
           domain_ref,
           batch_id,
           payloads,
           expected_revision,
           recorded_at,
           domain.head_digest
         ) do
      {:ok, entries} ->
        last = List.last(entries)
        cursor = %{revision: last.revision, head_digest: last.digest}
        info = {expected_revision, last.revision, pack_digests(identity, last.digest)}

        rows = [
          {{:domain, domain_ref}, cursor},
          {{:batch, domain_ref, batch_id}, info},
          {{:entries, domain_ref, expected_revision + 1}, entries}
        ]

        true = :ets.insert(state.table, rows)
        :ok = Archive.rotate(state.table, domain_ref, last.revision, state.hot_entries)
        reply = if fault == :after_commit, do: {:error, :ambiguous}, else: {:ok, last.revision}
        {reply, state}

      {:error, _reason} = error ->
        {error, state}
    end
  end

  @spec server(keyword()) :: {:ok, GenServer.server()} | {:error, term()}
  defp server(opts) when is_list(opts) do
    case Keyword.fetch(opts, :server) do
      {:ok, server} -> {:ok, server}
      :error -> {:error, :ledger_ets_store_server_required}
    end
  end

  defp detach_key(key) do
    if :binary.referenced_byte_size(key) > byte_size(key), do: :binary.copy(key), else: key
  end

  # The shared append classifier only needs the current cursor and the requested
  # identity. No historical entries or other batch identities enter this context.
  defp append_context(table, domain_ref, batch_id) do
    cursor =
      case lookup(table, {:domain, domain_ref}) do
        {:ok, cursor} -> cursor
        :not_found -> %{revision: 0, head_digest: Entry.genesis_digest()}
      end

    batches =
      case batch_info(table, domain_ref, batch_id) do
        {:ok, info} -> %{batch_id => info}
        :not_found -> %{}
      end

    Map.put(cursor, :batches, batches)
  end

  # Preserve both complete SHA-256 digests in one 64-byte value. The public
  # batch metadata still uses the original canonical lowercase hex strings.
  defp pack_digests(identity, digest), do: :binary.decode_hex(identity <> digest)

  defp batch_info(table, domain_ref, id) do
    case lookup(table, {:batch, domain_ref, id}) do
      {:ok, {expected, last, <<identity::binary-size(32), digest::binary-size(32)>>}} ->
        info(
          id,
          Base.encode16(identity, case: :lower),
          expected,
          last,
          Base.encode16(digest, case: :lower)
        )

      {:ok, {identity, expected, last, digest}} ->
        info(id, identity, expected, last, digest)

      :not_found ->
        :not_found
    end
  end

  defp info(id, identity, expected, last, digest),
    do:
      {:ok,
       Support.batch_info(id, identity, expected, expected + 1, last, last - expected, digest)}

  defp load_snapshot(table, domain_ref, after_revision \\ 0) do
    case lookup(table, {:domain, domain_ref}) do
      {:ok, cursor} ->
        entries = suffix(table, domain_ref, after_revision, cursor.revision)

        {:ok, Map.merge(cursor, %{domain_ref: domain_ref, entries: entries, recovery: nil})}

      :not_found ->
        :not_found
    end
  end

  # load_from/3 permits a cursor inside a batch. Seek directly to the
  # containing row and skip only its consumed prefix, never earlier history.
  defp suffix(_, _, after_revision, head) when after_revision >= head, do: []

  defp suffix(table, domain, after_revision, head) do
    (after_revision + 1)
    |> Stream.unfold(fn
      revision when revision > head ->
        nil

      revision ->
        page = Archive.from(table, domain, revision)
        {page, revision + length(page)}
    end)
    |> Enum.concat()
  end

  defp lookup(table, key) do
    case :ets.lookup(table, key) do
      [{^key, value}] -> {:ok, value}
      [] -> :not_found
    end
  end

  @spec timeout(keyword(), timeout()) :: timeout()
  defp timeout(opts, default), do: Keyword.get(opts, :timeout, default)

  defp validate_options(opts, allowed) do
    Support.validate_options(
      opts,
      allowed,
      :invalid_ledger_ets_options,
      :unknown_ledger_ets_options
    )
  end
end
