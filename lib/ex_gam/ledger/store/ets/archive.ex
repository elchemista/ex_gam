defmodule ExGAM.Ledger.Store.ETS.Archive do
  @moduledoc false

  alias ExGAM.Ledger.Entry

  # Seal whole batches. Keep work off the append path until a page is due.
  # A single large batch stays indivisible, just as in the active table.
  @page_entries 64
  @page_bytes 524_288

  @spec rotate(:ets.tid(), binary(), pos_integer(), pos_integer() | :infinity) :: :ok
  def rotate(_, _, _, :infinity), do: :ok
  def rotate(_, _, revision, keep) when revision <= keep, do: :ok

  def rotate(table, domain, revision, keep) do
    cutoff = revision - keep
    size = min(keep, @page_entries)

    case :ets.next(table, {:entries, domain, 0}) do
      {:entries, ^domain, first} when first + size - 1 <= cutoff ->
        seal(table, domain, first, min(first + size - 1, cutoff), cutoff)

      _ ->
        :ok
    end
  end

  defp seal(table, domain, first, last, cutoff) do
    batches = collect(table, domain, first, last, cutoff, @page_bytes, [])

    if batches != [] do
      page = batches |> Enum.reverse() |> List.flatten()
      # Only the ledger owner can write the protected table. Preserve every
      # field, including the original digests, in this VM-local representation.
      bytes = :erlang.term_to_binary(page, compressed: 3)
      true = :ets.insert_new(table, {{:archive, domain, first}, bytes})

      Enum.each(batches, fn [entry | _] ->
        :ets.delete(table, {:entries, domain, entry.revision})
      end)
    end

    :ok
  end

  defp collect(_, _, next, last, _, budget, acc) when next > last or budget <= 0, do: acc

  defp collect(table, domain, next, last, cutoff, budget, acc) do
    # Never copy a large batch repeatedly while it straddles the boundary.
    key = {:entries, domain, next}

    case :ets.next(table, key) do
      {:entries, ^domain, following} when following - 1 <= cutoff ->
        batch = :ets.lookup_element(table, key, 2)
        left = budget - :erlang.external_size(batch)

        if left >= 0 or acc == [] do
          collect(table, domain, following, last, cutoff, left, [batch | acc])
        else
          acc
        end

      _ ->
        acc
    end
  end

  @spec from(:ets.tid(), binary(), pos_integer()) :: [Entry.t()]
  def from(table, domain, revision) do
    # Active rows form a suffix, archived pages form the preceding prefix.
    case :ets.prev(table, {:entries, domain, revision + 1}) do
      {:entries, ^domain, first} ->
        batch = :ets.lookup_element(table, {:entries, domain, first}, 2)
        Enum.drop(batch, revision - first)

      _ ->
        {:archive, ^domain, first} = key = :ets.prev(table, {:archive, domain, revision + 1})
        bytes = :ets.lookup_element(table, key, 2)
        Enum.drop(:erlang.binary_to_term(bytes, [:safe]), revision - first)
    end
  end
end
