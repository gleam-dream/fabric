# Keep the benchmark beside the code

<a id="adr-0039"></a>

Proposed with the change that adds it; the pull request's merge accepts it.
The model-managed view was validated with a throwaway prototype: four tasks
with automatic answer checks, three ways of presenting the transcript (the full
transcript, application compaction and the view), scripted models and live
runs on Gemini. Its numbers are the evidence for the view, and they go stale
the moment the view changes unless the benchmark moves with the code.

## Decision

A nested project, `bench/`, in this repository holds the tasks, their answer
checks, the scripted models and the runner. The gate compiles it and runs its
offline checks: the scripted runs and one recorded live run per task, replayed.
Live runs are an explicit command that spends provider tokens and is never part
of the gate; their dated results go in `docs/BENCHMARKS.md`, and no number
becomes a gate threshold.

Rejected: a separate repository, which cannot measure a change in the pull
request that makes it and rots unseen as the API changes; and keeping only the
scripted tasks as tests, which loses the live comparison.

## Consequences

- The repository gains a third nested project, and the gate compiles it.
- A change that alters the requests Fabric sends fails the replayed runs until
  they are recorded again with the live command.
