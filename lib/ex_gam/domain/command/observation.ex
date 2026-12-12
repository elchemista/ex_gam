defmodule ExGAM.Domain.Command.Observation do
  @moduledoc """
  Records one executor Outcome as an exact governed transaction.

  Outcome normalization and event derivation are pure. The command appends the
  complete observation batch, recovers it, and returns only the durable record.
  CAS conflicts retry from a newly recovered prefix; unresolved durability
  failures stop the owning Sequencer.
  """

  alias ExGAM.Domain.Command.Durability
  alias ExGAM.Domain.Command.Record, as: CommandRecord
  alias ExGAM.Domain.Sequencer.State
  alias ExGAM.Domain.Transaction
  alias ExGAM.GovernedAct.ReadIndex
  alias ExGAM.Kernel.Observation
  alias ExGAM.Outcome

  @doc "Normalizes and durably records an Outcome."
  @spec record(State.t(), Outcome.t() | map() | keyword(), :exact | :late) ::
          {:ok, State.t(), Outcome.t()} | {:error, State.t(), term()}

  def record(state, input, mode \\ :exact) do
    case Outcome.new(input) do
      {:ok, outcome} ->
        record_normalized_observation(state, outcome, mode, state.conflict_retries)

      {:error, reason} ->
        {:error, state, reason}
    end
  end

  defp record_normalized_observation(state, outcome, mode, conflicts_left) do
    case CommandRecord.lookup(state.projection.outcomes, outcome, :outcome_identity_conflict) do
      {:ok, durable} ->
        {:ok, state, durable}

      :not_found ->
        case previous_receipt(state.projection, outcome, mode) do
          nil -> append_observation(state, outcome, mode, conflicts_left)
          durable -> {:ok, state, durable}
        end

      {:error, reason} ->
        {:error, state, reason}
    end
  end

  # Resolve retries at the serialized append boundary, including after a CAS
  # conflict. Direct record_outcome/3 calls keep exact identity semantics.
  defp previous_receipt(projection, %Outcome{evidence_refs: [_ | _]} = outcome, :late) do
    projection
    |> ReadIndex.outcomes_for(:attempt, outcome.attempt_ref)
    |> Map.values()
    |> Enum.filter(&Outcome.same_receipt?(outcome, &1))
    |> Enum.min_by(&ExGAM.Attempt.History.event_order(projection, &1.ref), fn -> nil end)
  end

  defp previous_receipt(_, _, _), do: nil

  defp append_observation(state, outcome, mode, conflicts_left) do
    with {:ok, now} <- Transaction.trusted_recorded_at(state),
         {:ok, payloads} <-
           Observation.payloads(
             state.projection,
             outcome,
             now
           ) do
      Durability.append(
        state,
        payloads,
        now,
        conflicts_left,
        &recovered_outcome(state, &1, outcome),
        &record_normalized_observation(&1, outcome, mode, &2)
      )
    else
      {:error, reason} -> {:error, state, reason}
    end
  end

  defp recovered_outcome(state, projection, outcome) do
    CommandRecord.recover(
      state,
      projection,
      projection.outcomes,
      outcome,
      :outcome_identity_conflict,
      :outcome_not_recovered
    )
  end
end
