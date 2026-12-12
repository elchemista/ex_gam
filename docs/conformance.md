# Comparing ExGAM with the GAM reference kernel

The differential tests run a shared refund profile from
[GAM at 0d65278](https://github.com/elchemista/gam/tree/0d65278d188223728aaa9802fbb518fde3e7e53d/conformance)
in a fresh OTP Domain for each trace. Each command runs against the state left by
the previous command. This is evidence for specific transitions. A general proof
of refinement remains open.

## Running the comparison

Use a trusted checkout of GAM at the revision above. The tests execute its
Python 3 vector expander and, when built, its Lean executable. With Elan
installed and the checkout next to ExGAM, run these commands from ExGAM.

```sh
export GAM_FORMAL_PATH=../gam
(cd "$GAM_FORMAL_PATH/lean" && lake build gam-run)
python3 "$GAM_FORMAL_PATH/conformance/run.py"
mix test test/gam/core/formal_vectors_test.exs --warnings-as-errors
SPECTRE_TEST_PROJECTION=1 mix test test/gam/core/formal_vectors_test.exs --warnings-as-errors
```

The formal conformance workflow builds the pinned kernel and runs its entire
upstream suite. It then compares ExGAM with Lean on the traces below, starting
at Genesis and repeating after every command. This catches transient differences
even when the final state agrees. Each trace also checks the vector's complete
expected result and independently audits the ExGAM ledger.

Local runs without the Lean binary still compare all decisions and the final
state against the expected JSON. Unset `GAM_FORMAL_PATH` to skip this suite.

## Traces checked against ExGAM

| Vector | Behavior |
| --- | --- |
| `valid/genesis` | Initial shared balance and empty history |
| `valid/exact_budget` | Two approvals exhaust the balance exactly. A third admission fails. |
| `valid/uncertain` | Revocation leaves the released obligation open. |
| `adversarial/consent_replay` | Changed cost, changed target, duplicate admission and duplicate release |
| `adversarial/forged_authority` | Unissued mandate, unauthorized purpose and false holder despite consent |
| `invalid/out_of_order` | Missing consent or grant, premature receipt and disposition, incorrect executor, then a valid release |

## How to interpret the results

* **Consent.** The fixture binds the full request to a presentation, executes
  the show Act, records delivery and ingests the approval as Evidence. The
  approver uses synthetic test ingress. A show-only mandate lets the approver
  see an out-of-scope proposal without granting authority to perform it.
* **Acceptance.** A replay that returns an existing Act creates no new
  admission and maps to `false`. Rejections may add audit entries. The tests
  require the Act, meter and Duty projections to remain unchanged.
* **Cost.** Lean charges at admission. ExGAM distinguishes reserved, suspended
  and spent quantities. For these traces, `spent` maps to the portion of the
  original account that is unavailable. The test checks meter conservation.
  The shared profile uses a fixed per-Act limit equal to the initial ceiling.
* **Release.** Lean opens a Duty at release. The fixture consumes the real
  grant and immediately records an ambiguous Outcome to exercise ExGAM's
  unresolved path. The comparison uses the resulting open Duties in release
  order. The extra presentation Acts are internal to the test adapter.
* **Receipts.** A lookup before release must fail before invoking the observer.
  In ExGAM, a verified late Outcome can settle an allocation while independent
  review of an existing Duty remains open. Lean has separate receipt and
  disposition commands. Contradictions and corrections have distinct rules.

The comparison excludes general delegation, policy changes, disputed receipts,
Genesis decoding failures and arbitrary application examples. It exercises
in-memory domains and the test projection store. Production persistence and
external identities require separate integration tests.
