# Pin the oracle to a public upstream release

<a id="adr-0027"></a>

Accepted by the owner's decision to re-pin the BeamWeaver oracle after the
fork commits it was pinned to were lost. Supersedes the pin and the
fork-durability rationale of
[ADR 0011](0011-limit-oracle-evidence-and-reject-upstream-hazards.md#adr-0011);
its limits and the upstream hazards it records stand.

ADR 0011 pinned the oracle to `lostbean/beam_weaver` commit `d0aa1f9`:
upstream tag v0.1.23 (`60fdcd7`) plus four fork-only durability commits.
Three of them (`3c36caa`, `caaa129`, `9bd7057`) were never pushed and exist
nowhere now, and the fork's public `master` holds `60fdcd7` only. Nobody could
check out the pin, so no fixture could be recaptured and the eight committed
fixtures had a provenance nobody could reproduce.

## Decision

- **The oracle is upstream `caudena/beam_weaver` tag v1.0.2, commit
  `5df5a9a52d3d11a4d6322674e583d43828c2bb34`.** It is a public tag of the
  canonical repository, so any clone can reach it. The license is still
  Apache-2.0 with no NOTICE file.
- **All eight fixtures are recaptured there** with the committed capture
  script. The script needed no API port: every call it makes still exists in
  v1.0.2 with the same meaning, and no scenario changed what it asks the
  oracle to do.
- **The cold-restart scenario stays an executed differential.** v1.0.2 runs it
  on its own Ecto SQLite checkpointer: a VM pauses, exits, and a fresh VM
  resumes and runs the tool once. Its checkpoint loader creates no atoms, so
  the capture no longer preloads every BeamWeaver module before the second
  VM reads the checkpoint; the fresh VM is now as cold as a real restart.
- **The pin, toolchain and recapture steps live in the
  [oracle ledger](../ORACLE.md).** The design layer cites this record and the
  ledger and states no version.

## What changed at the new pin

Every observable Fabric compares is unchanged. The recapture differs from
the old fixtures only in values the comparison already excludes:

- A rejected call's tool message now reads "User rejected the tool call for
  `pay` with reason: …" instead of the reviewer's message alone (an upstream
  1.0.0 change); the final answer embeds it. Rejection wording is excluded.
- A failing tool's error message carries the tool's own text ("Tool error:
  unknown city: Oslo. …"). Error wording is excluded.
- Tool effects inside one concurrent batch were logged in a different order.
  Concurrent effects compare as a multiset.
- The provenance fields name the new repository, commit and toolchain, and
  the files are the script's own output, never reformatted.

The only Fabric test change is the pinned commit the comparison test requires
of every fixture.

## Rejected alternatives

- **Keep the lost pin with a caveat.** A fixture whose capture nobody can
  rerun is not evidence that can be checked, and the ledger's own rule makes
  a changed or unreachable pin require a new capture.
- **Pin to upstream v0.1.23 (`60fdcd7`), the fork's base.** It lacks the
  durability fixes the fork was made for, which the cold-restart scenario was
  attributed to, and every upstream fix since. v1.0.2 runs every scenario,
  the cold restart included, without any fork commit.
- **Reconstruct the lost commits.** Their content is not recoverable from any
  retained source; a reconstruction would be a new, unreviewed fork.
