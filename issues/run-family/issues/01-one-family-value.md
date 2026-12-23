# One family value replaces five state fields

Status: needs-info
Category: enhancement

Blocked on the decisions in `../PRD.md`.

## What to build

- `Family` as the PRD describes it, in both controllers' states.
- New agent and graph record versions that store it; an earlier child record
  is refused, an earlier root record is read as a root.
- The deletions the PRD lists.
- The migration guide: the upgrade order, finishing families first and the
  removed event. ADR 0040, ADR 0010 and the design layer follow.

## Acceptance criteria

- No code reads another run's record to learn a run's root, chain or source.
- A child state without a complete chain cannot be constructed or decoded.
- A tool call never fails because its chain could not be read.
