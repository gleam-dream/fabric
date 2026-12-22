# An unconfirmed invocation admission is an unknown outcome

<a id="adr-0007"></a>

## Accepted correction — 7 October 2026

- The owner authorized the admission correction with TDD after ecosystem review.
- An unavailable admission cannot establish refusal. Agent StartUnconfirmed and admission StoreUnavailable therefore use the existing OutcomeUnknown kind. This includes unavailable keyed reopen and input verification. Graph callback or input preparation failures remain definite refusals.
- Preserve the attempted run id, existing response codes and response shape. No persisted format changes or automatic retry are needed. A retry retains service, principal and key; recovery remains explicit.
- General operational read/await failure classification remains outside this correction. The retained `consumers/relay_tools/test/invoke_admission_test.gleam` consumer commits initial bytes before losing acknowledgement and blocks readback until a barrier. Its agent and graph cases failed with Refused before the correction and pass with OutcomeUnknown afterward. Same-key recovery retains one record and executes one effect. Definite preparation failure, invalid wait and key reuse remain refusals. The fixture establishes public backend behavior, not PostgreSQL fault or power-loss evidence.
