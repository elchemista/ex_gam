defmodule ExGAM.Facade.Proposal do
  @moduledoc false

  # Host-side orchestration, not another kernel or process. The Domain commits
  # admission before Runner receives a Grant; only capability-free results
  # return through ExGAM.propose/3. A fallback is one new governed proposal,
  # never recursion or a retry of an uncertain external effect.
  alias ExGAM.Attempt.Runner
  alias ExGAM.{Candidate, Domain, Failure, Fallback, Scope, Surface}
  alias ExGAM.Domain.Admission.Fence
  alias ExGAM.Domain.{Effects, Sequencer}
  alias ExGAM.Facade.Access
  alias ExGAM.Proposal.Result, as: ProposalResult

  @execution_options [:sequencer_opts, :on_result]

  @doc "Runs a public proposal and its declared, non-recursive fallback through normal admission."
  @spec run(Scope.t(), Candidate.t() | map() | keyword(), keyword()) ::
          {:ok, ProposalResult.t()} | {:error, term()}
  def run(%Scope{} = scope, candidate, opts) when is_list(opts) do
    run_built(scope, :propose, {:ok, candidate}, opts)
  end

  def run(_scope, _candidate, _opts), do: {:error, :invalid_proposal}

  @doc false
  def run_built(_scope, operation, {:ok, %Scope{} = current, candidate}, opts),
    do: run_built(current, operation, {:ok, candidate}, opts)

  def run_built(scope, operation, built, opts) do
    callback = if Keyword.keyword?(opts), do: Keyword.get(opts, :on_result)

    result =
      with {:ok, candidate} <- built,
           :ok <- validate_public_execution_options(opts),
           :ok <- validate_callback(callback) do
        run_proposal(scope, candidate, Keyword.delete(opts, :on_result))
      end

    finish(result, callback, scope, operation)
  end

  defp finish({:ok, _proposal} = result, callback, _scope, _operation)
       when not is_function(callback, 1), do: result

  defp finish(result, callback, scope, operation) do
    domain_ref =
      case scope.domain do
        %Domain{ref: ref} -> ref
        _ -> nil
      end

    notification =
      case result do
        {:ok, proposal} ->
          proposal

        {:error, reason} ->
          report(scope, %Failure{
            stage: :proposal,
            operation: operation,
            domain_ref: domain_ref,
            reason: reason
          })
      end

    case is_function(callback, 1) && Effects.invoke(callback, notification) do
      {:error, reason} ->
        failure = %Failure{
          stage: :delivery,
          operation: :on_result,
          domain_ref: domain_ref,
          reason: reason,
          result: result
        }

        {:error, report(scope, failure)}

      _ ->
        result
    end
  end

  defp report(scope, failure) do
    with {:ok, domain} <- Access.resolve_domain(scope.domain) do
      Effects.report_proposal_failure(domain.server, failure)
    end

    failure
  end

  defp validate_callback(nil), do: :ok
  defp validate_callback(callback) when is_function(callback, 1), do: :ok
  defp validate_callback(_), do: {:error, :invalid_on_result}

  @doc false
  @spec run_activity(Scope.t(), Candidate.t(), reference(), Fence.origin()) ::
          {:ok, ProposalResult.t()} | {:error, term()}
  def run_activity(%Scope{} = scope, candidate, token, origin),
    do: run_proposal(scope, candidate, activity: {token, origin})

  defp run_proposal(scope, candidate, opts) do
    with {:ok, scope} <- Access.rebind_scope(scope),
         {:ok, candidate} <- Candidate.new(candidate),
         {:ok, primary} <- submit_and_run(scope, candidate, opts),
         {:ok, fallback} <- declared_fallback(scope, primary, opts) do
      {:ok, %ProposalResult{primary: primary, fallback: fallback}}
    end
  end

  defp submit_and_run(scope, candidate, opts) do
    with {:ok, admission} <-
           Access.sequencer_result(
             fn -> submit(scope, candidate, opts) end,
             :domain_submission_failed
           ) do
      run_admission(scope.domain.server, {:ok, admission}, Keyword.delete(opts, :activity))
    end
  end

  defp submit(scope, candidate, opts) do
    case opts[:activity] do
      {token, origin} ->
        Sequencer.submit_activity(scope.domain.server, scope.context, candidate, token, origin)

      nil ->
        Sequencer.submit(
          scope.domain.server,
          scope.context,
          candidate,
          Keyword.get(opts, :sequencer_opts, [])
        )
    end
  end

  defp declared_fallback(
         _scope,
         %Runner.Result{decision: %{outcome: :admitted}},
         _opts
       ),
       do: {:ok, :not_applicable}

  defp declared_fallback(
         _scope,
         %Runner.Result{decision: %{outcome: :undecidable}},
         _opts
       ),
       do: {:ok, :not_applicable}

  defp declared_fallback(
         _scope,
         %Runner.Result{decision: %{outcome: :unknown_class}},
         _opts
       ),
       do: {:ok, :silence}

  defp declared_fallback(
         scope,
         %Runner.Result{decision: %{outcome: :refused} = decision},
         opts
       ) do
    with {:ok, surface} <- Access.scoped_query(scope, {:surface, decision.surface_revision}),
         {:ok, policy} <- Surface.fallback(surface, decision.candidate_class),
         {:ok, fallback} <- Fallback.materialize(policy, decision, scope.context) do
      execute_fallback(scope, fallback, opts)
    end
  end

  defp declared_fallback(_scope, %Runner.Result{}, _opts),
    do: {:error, :invalid_primary_decision_outcome}

  defp execute_fallback(_scope, :silence, _opts), do: {:ok, :silence}

  defp execute_fallback(scope, {mode, candidate}, opts)
       when mode in [:candidate_template, :governed_handoff] do
    # This is deliberately not propose/3: a refused fallback ends this path.
    # Recursion is bounded by control flow, not by guessing an identity prefix.
    with {:ok, result} <- submit_and_run(scope, candidate, opts) do
      {:ok, %{mode: mode, result: result}}
    end
  end

  defp run_admission(sequencer, admission, opts) do
    case Access.safe_call(
           fn -> Runner.run(sequencer, admission, opts) end,
           :execution_orchestration_failed
         ) do
      {:ok, result} -> result
      {:error, _reason} = error -> error
    end
  end

  defp validate_public_execution_options(opts) do
    with :ok <- Access.validate_keyword(opts, :execution_options),
         :ok <- Access.validate_known_options(opts, @execution_options, :execution),
         {:ok, sequencer_opts} <- Access.nested_keyword(opts, :sequencer_opts) do
      Access.validate_sequencer_options(sequencer_opts)
    end
  end
end
