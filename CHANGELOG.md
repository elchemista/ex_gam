# Changelog

## 0.1.2

- Read a single scoped Attempt with `ExGAM.attempt_history/2`. Outcomes and
  directly caused Duties follow ledger order. The query uses existing indexes.
- Return the original Outcome on redelivery of the same verified late receipt,
  including after a restart. Validate the timeout before calling the observer.
  The [quickstart](examples/quickstart.exs) recovers a lost reply.
- Store ETS entries by batch, pack digests and detach identifiers from large
  input buffers. With compression enabled, keep at least 1,000 recent revisions
  per Domain by default and archive older complete batches in lossless pages.
  Sequential replay reuses one page. [Storage and upgrade notes](docs/storage.md#ets-table-size).
- Reject integers that clearly exceed the remaining wire size before converting
  them to decimal. Valid encodings and digests stay unchanged.
- Compare shared scenarios with the pinned [GAM profile](docs/conformance.md).
  The governed runtime API remains at 0.4.0.
- Deliver typed Domain events and failures to a callback, an event handler or Phoenix PubSub. Proposal callbacks can propagate a delivery failure with the original reply.

## 0.1.1

- Read stored projection rows from the embedded Spectre GAM kernel with `ExGAM.Domain.Projection.Rows.decode_archived/1`.

## 0.1.0

First standalone release of the Governed Act Model kernel for Elixir/OTP, extracted from Spectre.

- Start supervised domains, authenticate callers and submit governed proposals through `ExGAM`.
- Implement host behaviours for ingress, execution, evidence, credential release and ledger storage.
- Use the bundled ETS, Disk, Mnesia and PostgreSQL ledger adapters.
