Code.require_file("../helper.exs", __DIR__)

defmodule ExGAM.EventHandlerTest do
  use ExUnit.Case, async: false

  alias ExGAM.{Decision, Domain, Failure, Scope}
  alias ExGAM.Domain.{Configuration, Event, Sequencer}
  alias ExGAM.Proposal.Result
  alias ExGAM.V04Test.{Fixture, Runtime}

  defmodule Handler do
    @behaviour ExGAM.EventHandler
    @impl true
    def handle_event(event, opts), do: send(opts[:owner], {:handled, event})
  end

  defmodule Bus do
    def broadcast(owner, "reviews", message), do: send(owner, {:broadcast, message})
  end

  defmodule UnavailableBus do
    def broadcast(_server, _topic, _message), do: {:error, :disconnected}
  end

  setup do
    Runtime.reset(Fixture.default_now())
    :ok
  end

  defp start(opts) do
    ref = "v0.4:effects:domain"

    f =
      Fixture.start_domain(
        [namespace: "effects", name: {:via, Registry, {Domain.Registry, ref}}] ++ opts
      )

    on_exit(fn -> Fixture.stop_domain(f) end)
    {:ok, scope} = Scope.new(Domain.handle(f.server, ref), Fixture.context(f))
    {f, scope}
  end

  test "a handler and a PubSub subscriber receive the same typed facts in ledger order" do
    {f, scope} = start(event_handler: {Handler, owner: self()}, pubsub: {Bus, self(), "reviews"})

    assert_receive {:handled, %Event{record: %Scope.Opening{}} = opened}
    assert_receive {:broadcast, ^opened}
    assert opened.domain_ref == f.refs.domain
    assert {:ok, _} = Fixture.observe_payment(f, Fixture.paid_evidence(f))
    assert {:ok, result} = ExGAM.propose(scope, Fixture.refund_candidate(f, 5))
    assert {:ok, head} = ExGAM.head(scope.domain)

    entries = Enum.filter(Fixture.snapshot(f).entries, &(&1.revision > opened.revision))
    assert List.last(entries).revision == head.revision

    events =
      for entry <- entries do
        assert_receive {:handled, %Event{} = event}
        assert_receive {:broadcast, ^event}
        assert event.revision == entry.revision
        assert event.batch_id == entry.batch_id
        assert event.batch_index == entry.batch_index
        assert event.recorded_at == entry.recorded_at
        assert event.data == entry.payload["data"]
        event
      end

    assert Enum.any?(events, &match?(%Event{record: %Decision{}}, &1))
    assert Enum.any?(events, &(&1.record == result.primary.decision))
    assert Enum.any?(events, &(&1.record == result.primary.outcome))
    assert {:ok, _} = ExGAM.recover_proposal(scope, result)
    refute_receive {:broadcast, %Event{}}
  end

  test "a blocking or failing callback cannot block the domain or undo a durable observation" do
    owner = self()

    handler = fn
      %Event{record: %ExGAM.Evidence{}} ->
        send(owner, {:ready, self()})

        receive do
          :continue -> raise "mail service unavailable"
        end

      %Failure{} = failure ->
        send(owner, {:failure, failure})

      _ ->
        :ok
    end

    {f, _scope} = start(event_handler: handler, pubsub: {Bus, owner, "reviews"})
    assert {:ok, evidence} = Fixture.observe_payment(f, Fixture.paid_evidence(f))
    assert_receive {:ready, worker}
    assert {:ok, head} = Sequencer.head(f.server)
    send(worker, :continue)
    assert_receive {:broadcast, %Event{record: ^evidence, revision: revision} = event}
    assert head.revision >= revision

    assert_receive {:failure,
                    %Failure{
                      stage: :delivery,
                      operation: :event_handler,
                      reason: {:exception, RuntimeError},
                      notification: ^event
                    } = failure}

    assert_receive {:broadcast, ^failure}
    assert {:ok, ^head} = Sequencer.head(f.server)
  end

  test "a publisher error reaches a module handler with the undelivered event" do
    {f, scope} =
      start(event_handler: {Handler, owner: self()}, pubsub: {UnavailableBus, :bus, "reviews"})

    assert_receive {:handled, %Event{record: %Scope.Opening{}} = opening}

    assert_receive {:handled,
                    %Failure{
                      operation: :pubsub,
                      stage: :delivery,
                      reason: :disconnected,
                      notification: ^opening
                    }}

    assert {:ok, head} = ExGAM.head(scope.domain)
    assert head.revision == opening.revision
    assert head.domain_ref == f.refs.domain
  end

  test "losing the delivery worker preserves the domain and later notifications" do
    owner = self()
    {f, _scope} = start(event_handler: fn event -> send(owner, {self(), event}) end)
    assert_receive {worker, %Event{record: %Scope.Opening{}}}

    send(f.server, {:EXIT, worker, :stale})
    assert :sys.get_state(f.server).effect_worker == worker
    ref = Process.monitor(worker)
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^ref, :process, ^worker, :killed}

    # A duplicate exit notification must only replace the worker once.
    send(f.server, {:EXIT, worker, :killed})
    assert :sys.get_state(f.server).effect_worker != worker
    {:ok, evidence} = Fixture.observe_payment(f, Fixture.paid_evidence(f))
    assert_receive {next_worker, %Event{record: ^evidence}}
    assert next_worker != worker
    monitor = Process.monitor(next_worker)
    Fixture.stop_process(f.server)
    assert_receive {:DOWN, ^monitor, :process, ^next_worker, _reason}
  end

  test "immediate and batched domain errors are delivered as structs with the original reason" do
    {f, _scope} = start(event_handler: {Handler, owner: self()})
    context = Fixture.context(f)
    assert {:error, immediate} = Sequencer.submit(f.server, context, %{}, unknown: 42)
    assert_receive {:handled, %Failure{stage: :command, operation: :submit, reason: ^immediate}}
    assert {:error, batched} = Sequencer.submit(f.server, context, %{})
    assert_receive {:handled, %Failure{stage: :command, operation: :submit, reason: ^batched}}
  end

  test "a result hook runs in the caller and can propagate a delivery failure with its original reply" do
    {f, scope} = start([])
    owner = self()

    callback = fn notification ->
      send(owner, {self(), notification})
      {:error, :mailer_offline}
    end

    assert {:error,
            %Failure{
              stage: :delivery,
              reason: :mailer_offline,
              operation: :on_result,
              result: {:ok, %Result{} = result}
            }} =
             ExGAM.propose(scope, Fixture.refund_candidate(f, 5), on_result: callback)

    assert_receive {^owner, ^result}
    assert {:ok, ^result} = ExGAM.recover_proposal(scope, result)
    refute_receive {^owner, _}
  end

  test "a command error propagates through a successful hook, including governance builder errors" do
    {_f, scope} = start([])
    owner = self()
    callback = &send(owner, &1)
    assert {:error, reason} = ExGAM.revoke_mandate(scope, "missing", [], on_result: callback)
    assert_receive %Failure{stage: :proposal, operation: :revoke_mandate, reason: ^reason}

    assert {:error, %Failure{stage: :delivery, reason: :throw, result: {:error, original}}} =
             ExGAM.propose(scope, %{}, on_result: fn _ -> throw(:oops) end)

    assert {:error, ^original} = ExGAM.propose(scope, %{})
  end

  test "a live domain handler also sees local validation and synchronous delivery failures" do
    {_f, scope} = start(event_handler: {Handler, owner: self()})

    assert {:error, %Failure{stage: :delivery} = delivery} =
             ExGAM.propose(scope, %{}, on_result: fn _ -> {:error, :mail_offline} end)

    assert {:error, reason} = delivery.result
    assert_receive {:handled, %Failure{stage: :proposal, operation: :propose, reason: ^reason}}
    assert_receive {:handled, ^delivery}
  end

  test "confirmed ambiguous writes emit once and failed appends emit only an error" do
    owner = self()
    {f, scope} = start(mock_store: true, event_handler: &send(owner, &1))
    evidence = Fixture.paid_evidence(f)

    :ok = ExGAM.Ledger.Store.Mock.push(f.mock, {:append, :before, {:error, :offline}})
    assert {:error, :offline} = Fixture.observe_payment(f, evidence)
    assert_receive %Failure{operation: :observe, reason: :offline}
    refute_receive %Event{record: ^evidence}

    :ok =
      ExGAM.Ledger.Store.Mock.push(f.mock, [
        {:append, :before, {:error, :ambiguous}},
        {:append, :after, {:error, :ambiguous}}
      ])

    assert {:ok, ^evidence} = Fixture.observe_payment(f, evidence)
    assert_receive %Event{record: ^evidence}
    candidate = Fixture.refund_candidate(f, 5)
    assert {:ok, first} = ExGAM.propose(scope, candidate)
    decision = first.primary.decision
    assert_receive %Event{record: ^decision}

    assert {:ok, _} = ExGAM.propose(scope, candidate, on_result: &send(owner, {:done, &1}))
    assert_receive {:done, %Result{primary: %{decision: ^decision}}}
    refute_receive %Event{record: ^decision}
    refute_receive %Event{record: ^evidence}
  end

  test "application defaults reach managed domains and each domain can override a destination" do
    previous = Application.fetch_env(:ex_gam, :event_handler)
    Application.put_env(:ex_gam, :event_handler, {Handler, owner: self()})

    on_exit(fn ->
      case previous do
        {:ok, handler} -> Application.put_env(:ex_gam, :event_handler, handler)
        :error -> Application.delete_env(:ex_gam, :event_handler)
      end
    end)

    {f, _scope} = start([])
    assert_receive {:handled, %Event{record: %Scope.Opening{}}}

    assert {:ok, %{effects: []}} =
             Configuration.new(Keyword.put(f.sequencer_opts, :event_handler, nil))
  end

  test "invalid wiring or callbacks fail before writing" do
    {f, scope} = start([])

    for handler <- [fn -> :ok end, String, {Handler, [:bad]}] do
      assert {:error, :invalid_event_handler} =
               Configuration.new(Keyword.put(f.sequencer_opts, :event_handler, handler))
    end

    assert {:error, :invalid_pubsub} =
             Configuration.new(Keyword.put(f.sequencer_opts, :pubsub, {"bad", ""}))

    assert {:ok, head} = ExGAM.head(scope.domain)

    assert {:error, :invalid_on_result} =
             ExGAM.propose(scope, Fixture.refund_candidate(f, 5), on_result: :oops)

    assert {:ok, ^head} = ExGAM.head(scope.domain)
  end
end
