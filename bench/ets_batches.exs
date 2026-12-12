defmodule ExGAM.ETSBatchBenchmark do
  @moduledoc false
  alias ExGAM.Ledger.Store.ETS

  @spec run(boolean(), pos_integer() | :infinity) :: :ok
  def run(compressed, hot) do
    {:ok, pid} = ETS.start_link(compressed: compressed, hot_entries: hot)
    domain = String.duplicate("x", 72)
    opts = [server: pid]
    count = String.to_integer(System.get_env("BATCHES", "600"))

    payloads =
      for k <- 1..6, do: %{"kind" => "state", "keys" => Enum.to_list(1..9), "ref" => "ref-#{k}"}

    {us, :ok} =
      :timer.tc(fn ->
        Enum.each(1..count, fn i ->
          {:ok, _} =
            ETS.append(domain, "batch-#{i}", payloads, (i - 1) * 6, opts ++ [recorded_at: i])
        end)
      end)

    table = :sys.get_state(pid).table

    {pages, packed, recent} =
      :ets.foldl(
        fn
          {{:archive, _, _}, data}, {n, bytes, live} -> {n + 1, bytes + byte_size(data), live}
          {{:entries, _, _}, batch}, {n, bytes, live} -> {n, bytes, live + length(batch)}
          _, acc -> acc
        end,
        {0, 0, 0},
        table
      )

    # Measure before asking for a second, fully expanded copy of the ledger.
    :erlang.garbage_collect(pid)
    :erlang.garbage_collect(self())
    vm = :erlang.memory()
    {:ok, snapshot} = ETS.load(domain, opts)
    {:ok, _} = ExGAM.Ledger.verify_snapshot(snapshot)

    IO.inspect(%{
      hot_entries: hot,
      recent: recent,
      pages: pages,
      packed_bytes: packed,
      vm_total_bytes: vm[:total],
      vm_binary_bytes: vm[:binary],
      rows: :ets.info(table, :size),
      bytes: :ets.info(table, :memory) * :erlang.system_info(:wordsize),
      entries: length(snapshot.entries),
      us: us,
      compressed: compressed
    })

    GenServer.stop(pid)
  end
end

case System.get_env("HOT_ENTRIES") do
  nil ->
    for {c, hot} <- [{false, :infinity}, {true, :infinity}, {true, 1000}],
        do: ExGAM.ETSBatchBenchmark.run(c, hot)

  "0" ->
    ExGAM.ETSBatchBenchmark.run(true, :infinity)

  value ->
    ExGAM.ETSBatchBenchmark.run(true, String.to_integer(value))
end
