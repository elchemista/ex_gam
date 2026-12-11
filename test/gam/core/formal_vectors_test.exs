Code.require_file("../helper.exs", __DIR__)

defmodule ExGAM.Core.FormalVectorsTest do
  use ExUnit.Case, async: false
  alias ExGAM.Domain.Sequencer
  alias ExGAM.V04Test.{Fixture, Runtime}
  alias ExGAM.{Domain, Scope}

  # Use the upstream expansion rules, including references. This is a comparison
  # of shared invariants, not an interpreter for the entire Lean command language.
  unless System.get_env("GAM_FORMAL_PATH"),
    do: @moduletag(skip: "set GAM_FORMAL_PATH to the GAM checkout")

  defp vector(name) do
    dir = Path.join(System.fetch_env!("GAM_FORMAL_PATH"), "conformance")
    file = Path.join([dir, "valid", name <> ".json"])
    {json, 0} = System.cmd("python3", [Path.join(dir, "run.py"), "--expand", file])
    input = JSON.decode!(json)
    expected = JSON.decode!(File.read!(file))["expect"]
    {input["genesis"], input["commands"], expected}
  end

  defp domain(genesis) do
    Runtime.reset(Fixture.default_now())
    namespace = "formal-#{System.unique_integer([:positive])}"

    fixture =
      Fixture.start_domain(
        namespace: namespace,
        meter_ceiling: genesis["budget"],
        name: {:via, Registry, {ExGAM.Domain.Registry, "v0.4:#{namespace}:domain"}},
        revocation_mode: :retained_controller,
        governance_allowed: true
      )

    on_exit(fn -> Fixture.stop_domain(fixture) end)
    assert {:ok, _} = Fixture.observe_payment(fixture, Fixture.paid_evidence(fixture))
    fixture
  end

  defp account(f), do: Sequencer.projection(f.server).meters[f.mandate.ref][f.refs.meter]

  defp candidate(f, request) do
    Fixture.refund_candidate(f, request["cost"], identity_key: "formal-#{request["id"]}")
  end

  test "exact_budget reserves the final unit and refuses excess without changing balances" do
    {genesis, commands, expected} = vector("exact_budget")
    f = domain(genesis)

    decisions =
      for {[consent, admission], [true, accepted]} <-
            Enum.zip(Enum.chunk_every(commands, 2), Enum.chunk_every(expected["accepted"], 2)) do
        request = admission["commit"]["act"]["admit"]["request"]
        assert request == consent["attest"]["fact"]["consent"]["request"]
        previous = account(f)

        assert {:ok, decision} =
                 Sequencer.submit(f.server, Fixture.context(f), candidate(f, request))

        assert decision.act != nil == accepted
        unless accepted, do: assert(account(f) == previous)
        accepted
      end

    assert length(decisions) * 2 == length(commands)
    assert account(f).reserved == expected["spent"]
    assert account(f).available == genesis["budget"] - expected["spent"]
  end

  test "uncertain keeps a released obligation and its allocation after revocation" do
    {genesis, [consent, admission, enable, revoke], expected} = vector("uncertain")
    request = admission["commit"]["act"]["admit"]["request"]
    assert consent["attest"]["fact"]["consent"]["request"] == request
    assert enable["enable"]["request"] == request
    assert revoke["commit"]["act"]["revoke"]["mandate"] == genesis["root"]
    assert expected["accepted"] == [true, true, true, true]
    f = domain(genesis)
    domain = Domain.handle(f.server, f.refs.domain)
    {:ok, worker} = Scope.new(domain, Fixture.context(f))

    {:ok, controller} =
      Scope.new(domain, Fixture.context(f, authenticated_principal_ref: f.refs.grantor))

    assert {:ok, result} = ExGAM.propose(worker, candidate(f, request))
    assert result.primary.outcome.status == :ambiguous

    assert {:ok, revoked} =
             ExGAM.revoke_mandate(controller, f.mandate.ref, identity_key: "formal-revoke")

    assert revoked.primary.act.class == "mandate.revoke"
    assert {:ok, history} = ExGAM.attempt_history(worker, result.primary.attempt.ref)
    assert [%{status: :open}] = history.duties
    assert [request["id"]] == expected["openDuties"]
    assert account(f).suspended == expected["spent"]
  end
end
