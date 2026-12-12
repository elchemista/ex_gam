defmodule ExGAM.Attempt.History do
  @moduledoc false

  alias ExGAM.Attempt
  alias ExGAM.GovernedAct.{ReadIndex, Reads, State}

  # The Domain verifies the Scope and Act binding before selecting a history.
  def from_projection(%State{} = state, %Attempt{} = attempt) do
    outcomes = ReadIndex.outcomes_for(state, :attempt, attempt.ref)
    Reads.group(state.read_index.selection, :act_duties, attempt.act_ref)
    causes = Map.get(state.read_index.duties.duties_by_act, attempt.act_ref, MapSet.new())
    duties = Map.take(state.duties, MapSet.to_list(causes))

    %{
      attempt: attempt,
      outcomes: ordered(state, outcomes, attempt),
      duties: ordered(state, duties, attempt)
    }
  end

  defp ordered(state, records, attempt) do
    records
    |> Map.values()
    |> Enum.filter(&(&1.act_ref == attempt.act_ref and &1.attempt_ref == attempt.ref))
    |> Enum.sort_by(&event_order(state, &1.ref))
  end

  def event_order(state, ref) do
    case Map.get(state.event_metadata, ref) do
      %{revision: revision} -> {revision, ref}
      nil -> {0, ref}
    end
  end
end
