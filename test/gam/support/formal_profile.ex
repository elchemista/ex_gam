defmodule ExGAM.Test.FormalProfile do
  @moduledoc false

  import ExUnit.Assertions

  alias ExGAM.{Candidate, Consent, Domain, Presentation, Scope}
  alias ExGAM.Canonical.Value
  alias ExGAM.Domain.Sequencer
  alias ExGAM.V04Test.{Fixture, Ingress, Runtime}

  # No released attempt exists in the premature receipt case.
  @behaviour ExGAM.Attempt.Observer
  @impl true
  def observe(_act, _attempt, _input, _opts), do: flunk("unexpected receipt lookup")

  def start(genesis) do
    Runtime.reset(Fixture.default_now())
    namespace = "formal-#{System.unique_integer([:positive])}"
    assert genesis["root"]["ceiling"] == genesis["budget"]
    assert genesis["root"]["ancestors"] == []

    f =
      Fixture.start_domain(
        namespace: namespace,
        meter_ceiling: genesis["budget"],
        name: {:via, Registry, {ExGAM.Domain.Registry, "v0.4:#{namespace}:domain"}},
        revocation_mode: :retained_controller,
        additional_mandates: &show_only/1,
        late_observer: __MODULE__,
        consent: true,
        governance_allowed: true
      )

    assert {:ok, _} = Fixture.observe_payment(f, Fixture.paid_evidence(f))
    {:ok, worker} = Scope.new(Domain.handle(f.server, f.refs.domain), Fixture.context(f))

    %{
      fixture: f,
      genesis: genesis,
      worker: worker,
      approvals: %{},
      grants: %{},
      releases: [],
      accepted: []
    }
  end

  def step(state, command) do
    before = projection(state)
    {accepted, next} = apply_command(state, command)

    unless accepted do
      after_command = projection(next)
      assert before.meters == after_command.meters
      assert before.duties == after_command.duties
      assert before.acts == after_command.acts
    end

    %{next | accepted: state.accepted ++ [accepted]}
  end

  def summary(%{fixture: f} = state) do
    projection = projection(state)
    account = projection.meters[f.mandate.ref][f.refs.meter]

    assert account.ceiling ==
             account.available + account.reserved + account.suspended +
               account.spent + account.delegated

    open =
      for {id, act_ref} <- state.releases,
          Enum.any?(projection.duties, fn {_, duty} ->
            duty.act_ref == act_ref and duty.status == :open
          end),
          do: id

    %{
      "accepted" => state.accepted,
      "spent" => account.ceiling - account.available,
      "openDuties" => open,
      "policyLimit" => f.mandate.meters[f.refs.meter]
    }
  end

  defp projection(state), do: Sequencer.projection(state.fixture.server)

  defp apply_command(state, %{
         "attest" => %{"actor" => actor, "fact" => %{"consent" => %{"request" => request}}}
       }) do
    assert actor == state.genesis["approver"]
    f = state.fixture
    presentation = present(f, candidate(state, request), request)
    act = show(f, presentation)

    assert {:ok, approval} =
             Presentation.response_evidence(
               Fixture.context(f),
               presentation,
               act,
               :supports,
               Runtime.now(),
               payload: %{"response" => "supports"}
             )

    assert {:ok, ^approval} = Fixture.observe_payment(f, approval)
    {true, put_in(state.approvals[request["id"]], {presentation.ref, approval.ref})}
  end

  defp apply_command(state, %{"commit" => %{"act" => %{"admit" => %{"request" => request}}}}) do
    f = state.fixture
    attrs = candidate(state, request)

    bound =
      case state.approvals[request["id"]] do
        nil ->
          Map.update!(attrs, :identity_key, &("unapproved:" <> &1))

        {presentation, approval} ->
          attrs
          |> Map.put(:presentation_ref, presentation)
          |> Map.update!(:evidence_refs, &(&1 ++ [approval]))
      end

    before = projection(state)

    case Sequencer.submit(f.server, Fixture.context(f), bound) do
      {:ok, %{act: nil}} ->
        {false, state}

      {:ok, %{act: act, grant: grant}} ->
        if Map.has_key?(before.acts, act.ref),
          do: {false, state},
          else: {true, put_in(state.grants[request], grant)}
    end
  end

  defp apply_command(state, %{"enable" => %{"executor" => executor, "request" => request}}) do
    f = state.fixture
    original = state.grants[request]

    grant =
      if executor == request["scope"]["executor"],
        do: original,
        else: %{original | executor_ref: executor}

    case Sequencer.consume_grant(f.server, grant) do
      {:ok, act, attempt, _} ->
        outcome = Fixture.outcome(f, act, attempt, :ambiguous)
        assert {:ok, ^outcome} = Sequencer.record_outcome(f.server, outcome)

        assert {:ok, %{duties: [%{status: :open}]}} =
                 ExGAM.attempt_history(state.worker, attempt.ref)

        {true, %{state | releases: state.releases ++ [{request["id"], act.ref}]}}

      {:error, reason}
      when reason in [:invalid_grant, :grant_executor_mismatch, :consequence_retry_contained] ->
        {false, state}
    end
  end

  defp apply_command(state, %{"commit" => %{"act" => %{"revoke" => revoke}}}) do
    f = state.fixture
    assert revoke["actor"] == state.genesis["controller"]
    assert revoke["mandate"] == state.genesis["root"]
    context = Fixture.context(f, authenticated_principal_ref: f.refs.grantor)
    {:ok, controller} = Scope.new(Domain.handle(f.server, f.refs.domain), context)

    assert {:ok, result} =
             ExGAM.revoke_mandate(controller, f.mandate.ref, identity_key: "formal-revoke")

    assert result.primary.act.class == "mandate.revoke"
    {true, state}
  end

  defp apply_command(state, %{"attest" => %{"actor" => actor, "fact" => %{"receipt" => receipt}}}) do
    assert actor == state.genesis["observer"]
    assert state.releases == []

    missing = Value.digest!(receipt["request"])

    assert {:error, {:late_observation_attempt_not_found, ^missing}} =
             ExGAM.record_late_observation(state.worker, missing, receipt)

    {false, state}
  end

  defp apply_command(state, %{"commit" => %{"act" => %{"dispose" => dispose}}}) do
    assert dispose["actor"] == state.genesis["root"]["holder"]
    assert {:ok, []} = ExGAM.duties(state.worker)
    assert dispose["basis"] == %{"observed" => %{"outcome" => "succeeded"}}
    f = state.fixture
    missing = Value.digest!(dispose["duty"]["cause"])

    disposition = %{
      kind: :condition_met,
      duty_ref: "duty:" <> missing,
      opening_digest: missing,
      cause_key: {:ambiguous_outcome, missing},
      supporting_refs: ["outcome:" <> missing],
      meter_resolution: :settle
    }

    assert {:ok, %{primary: %{act: nil}}} =
             ExGAM.dispose_duty(state.worker, disposition, %{
               identity_key: "premature-disposition",
               requested_mandate_ref: f.mandate.ref,
               accountable_ref: f.mandate.accountable_ref,
               purpose_ref: f.refs.purpose
             })

    {false, state}
  end

  defp candidate(state, request) do
    f = state.fixture
    root = state.genesis["root"]
    scope = request["scope"]
    assert Map.drop(scope, ~w(target purpose)) == Map.drop(root["scope"], ~w(target purpose))

    target =
      if scope["target"] == root["scope"]["target"],
        do: f.refs.payment_target,
        else: scope["target"]

    purpose =
      if scope["purpose"] == root["scope"]["purpose"], do: f.refs.purpose, else: scope["purpose"]

    proposer =
      if request["proposer"] == root["holder"], do: f.refs.proposer, else: f.refs.accountable

    mandate =
      if request["mandate"] == root, do: f.mandate.ref, else: Value.digest!(request["mandate"])

    attrs =
      Fixture.refund_candidate(f, request["cost"],
        identity_key: "formal:" <> Value.digest!(request)
      )

    {:ok, digest} = Consent.data_digest(request)

    consent = %{
      schema_version: 1,
      recipient_refs: [f.refs.proposer],
      data_digest: digest,
      cost: request["cost"],
      purpose_ref: purpose,
      purpose_params: attrs.purpose_params,
      risk: "refund",
      reversibility: false,
      alternatives: ["cancel"]
    }

    attrs
    |> Map.merge(%{
      target_refs: [target],
      purpose_ref: purpose,
      proposer_ref: proposer,
      requested_mandate_ref: mandate,
      consent: consent
    })
    |> put_in([:consequence, "destination_ref"], target)
    |> put_in([:disclosure, :destination_refs], [target])
  end

  defp present(f, attrs, request) do
    {:ok, draft} = Candidate.new(attrs)

    {:ok, presentation} =
      attrs.consent
      |> Map.drop([:schema_version, :data_digest])
      |> Map.merge(%{
        candidate_binding_ref: Candidate.presentation_binding_ref(draft),
        scope_ref: f.refs.scope,
        approval_source_refs: [Ingress.ref()],
        data: request,
        renderer_ref: "formal",
        rendered_payload: JSON.encode!(request),
        prepared_at: Runtime.now()
      })
      |> Presentation.new()

    assert {:ok, ^presentation} =
             Sequencer.record_presentation(f.server, Fixture.context(f), presentation)

    presentation
  end

  # An approver can see a proposed gift, even when the refund mandate excludes it.
  defp show_only(root) do
    {:ok, mandate} =
      ExGAM.Mandate.new(%{
        root
        | ref: nil,
          purpose_ref: "gift",
          classes: [Presentation.show_class()],
          meters: %{}
      })

    [mandate]
  end

  defp show(f, presentation) do
    mandate =
      Enum.find(
        [f.mandate | f.additional_mandates],
        &(&1.purpose_ref == presentation.purpose_ref)
      )

    attrs =
      Fixture.refund_candidate(f, 1)
      |> Map.merge(%{
        identity_key: "show:" <> presentation.ref,
        purpose_ref: presentation.purpose_ref,
        requested_mandate_ref: mandate.ref,
        class: Presentation.show_class(),
        row: Presentation.show_row(),
        consequence: Presentation.show_consequence(presentation),
        consent: nil,
        disclosure: presentation.disclosure,
        target_refs: presentation.recipient_refs,
        meter_requests: %{}
      })

    assert {:ok, %{act: act, grant: grant, decision: decision}} =
             Sequencer.submit(f.server, Fixture.context(f), attrs)

    assert decision.outcome == :admitted, inspect(decision.reasons)
    assert {:ok, ^act, attempt, _} = Sequencer.consume_grant(f.server, grant)
    Runtime.set_time(Runtime.now() + 1)
    receipt = Fixture.receipt_evidence(f, act.ref)
    assert {:ok, ^receipt} = Fixture.record_receipt(f, receipt)
    outcome = Fixture.outcome(f, act, attempt, :succeeded, [receipt.ref])
    assert {:ok, ^outcome} = Sequencer.record_outcome(f.server, outcome)
    Runtime.set_time(Runtime.now() + 1)
    act
  end
end
