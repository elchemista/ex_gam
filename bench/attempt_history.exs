# Compare the terms returned by the Domain for the same read in RAM.
# These are external term sizes, independent of ETS or VM heap allocation.
Code.require_file("../examples/outbox.ex", __DIR__)

alias ExGAM.Ledger.Store.ETS

{:ok, ledger} = ETS.start_link(compressed: true)
app = Outbox.Example.start({ETS, server: ledger})
{:ok, context} = ExGAM.authenticate(app.domain, "outbox:scope", app.session_token)
{:ok, scope} = ExGAM.open_scope(app.domain, context, opened_at: ExGAM.Clock.System.now())
{:ok, first} = Outbox.Notes.append(scope, app.mandate, "first", "outbox:notes", "hello")
attempt = first.primary.attempt
outcome = first.primary.outcome

for n <- 2..100 do
  {:ok, %{primary: %{outcome: %{status: :succeeded}}}} =
    Outbox.Notes.append(scope, app.mandate, "note-#{n}", "outbox:notes", "hello #{n}")

  if n in [2, 10, 100] do
    {:ok, view} = ExGAM.view(scope)
    ^n = length(view.attempts)
    {:ok, history} = ExGAM.attempt_history(scope, attempt.ref)
    %{attempt: ^attempt, outcomes: [^outcome], duties: []} = history

    IO.inspect(%{
      attempts: n,
      view_bytes: :erlang.external_size(view),
      history_bytes: :erlang.external_size(history)
    })
  end
end
