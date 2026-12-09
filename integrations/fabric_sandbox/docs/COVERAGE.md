# Fabric sandbox design coverage

- One context owns this nested package. Parent Fabric owns runs, tools, policy
  and records; this layer captures the workspace, the evaluator, the sandbox
  process with its tool, and the persistence port.
- Every listed part exists in the nested checkout. Captured rows name their
  design owner; standard infrastructure carries its reason.

| Part                                                                                                                                | Status       | Design owner or reason                                               |
| ----------------------------------------------------------------------------------------------------------------------------------- | ------------ | -------------------------------------------------------------------- |
| `src/fabric_sandbox/workspace.gleam`                                                                                                | captured     | [Workspace](design/design.typ#units)                                 |
| `src/fabric_sandbox/lua.gleam`, `src/fabric_sandbox_ffi.erl`                                                                        | captured     | [Evaluator](design/design.typ#units)                                 |
| `src/fabric_sandbox.gleam`, `src/fabric_sandbox/internal/ask.gleam`                                                                 | captured     | [Sandbox process and tool](design/design.typ#units)                  |
| `src/fabric_sandbox/persistence.gleam`                                                                                              | captured     | [Tree persistence](design/design.typ#units)                          |
| `test/fabric_sandbox` and its process probe `test/fabric_sandbox_test_ffi.erl`: workspace, Lua, sandbox, agent and README scenarios | captured     | [Verification and limits](design/design.typ#verification-and-limits) |
| `gleam.toml`: target, toolchain and Luerl range                                                                                     | captured     | [Verification and limits](design/design.typ#verification-and-limits) |
| `manifest.toml`, conventional test entry point                                                                                      | standard     | Generated dependency resolution and gleeunit entry wiring.           |
| Parent flake/dev shell/runtime gate and tracker                                                                                     | standard     | This package borrows the parent infrastructure.                      |
| README, AGENTS and native documentation                                                                                             | out-of-scope | Usage and instructions are documentation surfaces.                   |
