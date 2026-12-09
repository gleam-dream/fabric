# Fabric sandbox instructions

- This nested package owns the sandbox: the workspace, the Luerl evaluator, the
  sandbox process with its `lua` tool, and the tree persistence port. Parent
  Fabric owns runs, tools, policy, records and the store.
- Read [native design](docs/design/design.typ),
  [vocabulary](docs/design/CONTEXT.typ), [coverage](docs/COVERAGE.md) and
  [ADRs](docs/adr/) before changing what the tool reaches, its bounds or
  persistence. Parent instructions, skills configuration and tracker continue
  to apply; the parent [ADR 0036](../../docs/adr/0036-one-sandbox-package-with-its-own-persistence.md)
  settles the package.
- README examples use the parent shared Snips command for synchronization;
  compiled tests own their behavior.
- Use the parent `nix develop` shell. `gleam test` in this directory runs the
  package's tests; the parent `scripts/test.sh` runs them with the others.
- From the parent repository, render the nested layer with
  `nix run .#design-gate-render -- integrations/fabric_sandbox/docs/design integrations/fabric_sandbox/docs/design/design-layer.pdf`.
  Run native layer apps sequentially because their ignored `.render` workspace
  is shared.
- When a Luerl release implements `string.gmatch`, raise the requirement in
  `gleam.toml` and drop the polyfill in `src/fabric_sandbox/lua.gleam`.

The parent CI runs the imported design checker for every layer:

```sh
nix run .#design-gate-check -- docs/design . --nested-project integrations/fabric_postgres --nested-project integrations/fabric_sandbox
```

## Commit messages

Use a concise subject and an optional explanatory body. Do not add any commit
footers or trailers, including `Co-authored-by`, `Signed-off-by`, `Reviewed-by`,
`Acked-by`, or tool/AI attribution. Do not use `git commit --signoff` or let an
automated tool append a footer. Tracker-comment attribution rules apply only to
tracker comments, never to commit messages.
