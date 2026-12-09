# Fabric PostgreSQL adapter instructions

- This nested package owns PostgreSQL storage and maintenance for Fabric's
  leased backend. The application owns its pog pool; parent Fabric owns
  controllers, effect fences, records, approvals, attachments and family budgets.
- Read [native design](docs/design/design.typ),
  [vocabulary](docs/design/CONTEXT.typ), [coverage](docs/COVERAGE.md) and
  [ADRs](docs/adr/) before changing storage guarantees. Parent instructions,
  skills configuration and GitHub tracker continue to apply.
- Preserve fixture and license provenance when changing retained evidence. README examples use the parent shared Snips command for synchronization; compiled adapter tests own their behavior. A test checks that the SQL copies match the runtime migration statements.
- Use the parent `nix develop` shell. Run database tests only through
  `integrations/fabric_postgres/scripts/test-postgres.sh`; it creates and removes
  its own private cluster. Never select a production database for verification.
- From the parent repository, render the nested layer with
  `nix run .#design-gate-render -- integrations/fabric_postgres/docs/design integrations/fabric_postgres/docs/design/design-layer.pdf`.

- Context commands use the parent app with the nested layer path:
  `nix run .#design-gate-context -- integrations/fabric_postgres/docs/design --estimate`.
  Run native
  layer apps sequentially because their ignored `.render` workspace is shared.
- No separate flake, issue tracker, pool or universal durability abstraction is
  introduced here. Never inspect or copy `.env.local` or credential values.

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
