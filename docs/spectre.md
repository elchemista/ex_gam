# Connecting Spectre to ExGAM

This library hosts the governed kernel and its Domain supervision tree. Spectre continues to own its AgentServer, caller authorization, managed bootstrap policy, ingress, executors, credential integration and result callbacks.

1. Spectre declares ExGAM as a Hex dependency. For local integration tests in a sibling Spectre 0.5.1 checkout, run `SPECTRE_EX_GAM_PATH=../ex_gam mix test test/server/managed_operation_test.exs`. Check the resolved version with `mix deps` in the same environment.
2. At the kernel call sites use `alias ExGAM, as: GAM` or replace qualified `Spectre.GAM.*` references with `ExGAM.*`. Update struct patterns, behaviours, callback types, configured module names and direct registry references together. A struct's module is part of its Elixir type.
3. Let Mix start the `:ex_gam` application as a dependency. Remove the embedded kernel's child from the Spectre supervision tree when switching over. Keep the host's ledger owner or Repo ahead of any domains using it.
4. Retain Spectre's host-facing `submit/4`, `revoke/1` and `resolve_duty/4` entry points in its own facade. They send messages to the AgentServer and enforce its caller contract. Underneath, the managed integration calls ExGAM's authenticated domain APIs.
5. Stop the old domain writer before attaching the new one to the same ledger. Keep the domain reference, persisted policy, attestation verifier, stable adapter references and backend options. Start the recovered domain, compare its revision and head digest, audit its snapshot with the original constitution, then authenticate and resume scopes through the new runtime.

The extraction keeps the SPCV v1 wire format, the existing canonical record tags, hash inputs and built-in contract references, including historical `spectre:` identifiers. Use durable ledger records for handoff. A live PID, struct from the old namespace, checkout capability or in-flight request requires explicit host handling. Application-specific fields containing module names and separately persisted host checkpoints need their own compatibility check.

The projection-load telemetry event in this library is `[:ex_gam, :projection, :load]`. A host that consumes the embedded runtime's telemetry needs to update its subscription.

For offline inspection of a Domain that has not yet reopened, pass its stored
projection row bytes to `ExGAM.Domain.Projection.Rows.decode_archived/1`. This
reads rows written by either kernel and returns ExGAM structs. The canonical
ledger and the stored row bytes stay intact.

### Attempt recovery in Spectre 0.5.1

Spectre's Managed GAM uses `ExGAM.attempt_history/2` when available. It
consults the host's `observe_effect/3` callback for an uncertain execution and
binds the resulting receipt to the original Attempt. The application owns the
external lookup and any business rules. An observed outcome and disposal of a
Duty are separate decisions. The default ephemeral ledger in Spectre enables
ETS compression. See [the storage guide](storage.md#ets-table-size) for
retention and upgrade details.

The outbox example calls the same `ExGAM` facade as a Spectre adapter. [Run the example](../README.md#try-a-governed-operation)

To observe live decisions and approval presentations from Spectre-managed
Domains, configure `:ex_gam` in the host application's runtime config.
For example, `config :ex_gam, event_handler: MyApp.Reviews` applies to newly
started Domains. The handler receives typed records after ledger confirmation.
Spectre continues to route external consent requests through its approval
transport. [Event handlers, PubSub and error propagation](../README.md#react-to-decisions-approvals-and-errors)

For example, this handler clause queues an email when a supporting consent
response is recorded. Match `:contradicts` for a rejection. The presentation
reference identifies the review and the ledger position identifies the email
job for deduplication.

```elixir
def handle_event(
      %ExGAM.Domain.Event{
        domain_ref: domain,
        revision: revision,
        record: %ExGAM.Evidence{
          stance: :supports,
          proposition: %{
            "contract_ref" => "spectre.presentation.approval.v1",
            "presentation_ref" => presentation
          }
        }
      },
      _opts
    ) do
  MyApp.ApprovalEmail.enqueue(presentation, key: {domain, revision})
end
```
