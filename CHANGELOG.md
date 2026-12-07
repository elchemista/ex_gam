# Changelog

## 0.1.2

- Deliver typed Domain events and failures to a callback, an event handler or Phoenix PubSub. Proposal callbacks can propagate a delivery failure with the original reply.

## 0.1.1

- Read stored projection rows from the embedded Spectre GAM kernel with `ExGAM.Domain.Projection.Rows.decode_archived/1`.

## 0.1.0

First standalone release of the Governed Act Model kernel for Elixir/OTP, extracted from Spectre.

- Start supervised domains, authenticate callers and submit governed proposals through `ExGAM`.
- Implement host behaviours for ingress, execution, evidence, credential release and ledger storage.
- Use the bundled ETS, Disk, Mnesia and PostgreSQL ledger adapters.
