//// The throwaway cluster `scripts/test-postgres.sh` starts: its URL, a
//// connection pool per test, and a fresh schema per test.

import fabric/budget
import fabric/graph
import fabric/internal/graph/runtime as graph_runtime
import fabric_postgres.{type Settings}
import gleam/erlang/process
import gleam/int
import pog

@external(erlang, "fabric_postgres_test_ffi", "getenv")
fn getenv(name: String) -> Result(String, Nil)

@external(erlang, "fabric_postgres_test_ffi", "unique")
pub fn unique() -> Int

/// The contents of the file at `path`, relative to the package root.
@external(erlang, "fabric_postgres_test_ffi", "read_file")
pub fn read_file(path: String) -> Result(String, Nil)

/// The names of the entries in the directory at `path`, relative to the
/// package root, in no particular order.
@external(erlang, "fabric_postgres_test_ffi", "list_directory")
pub fn list_directory(path: String) -> Result(List(String), Nil)

/// The throwaway cluster's URL. These tests run only through
/// `scripts/test-postgres.sh`, which sets it; without it they fail rather
/// than pass untested.
pub fn url() -> String {
  case getenv("FABRIC_TEST_DATABASE_URL") {
    Ok(url) -> url
    Error(Nil) ->
      panic as "FABRIC_TEST_DATABASE_URL is unset: run scripts/test-postgres.sh"
  }
}

/// A new pool of `size` connections to the cluster, linked to the caller.
/// EUnit runs a module's tests in one process, so the pool keeps its
/// connections until the suite ends: a test that can scope its pool uses
/// `using_pool`, which keeps the suite well under the cluster's
/// `max_connections`.
pub fn pool(size: Int) -> pog.Connection {
  pool_with(size, fn(config) { config })
}

/// A pool scoped to one scenario, including failed assertions. EUnit can reuse
/// its calling process across scenarios, so links alone do not bound pools.
pub fn using_pool(size: Int, work: fn(pog.Connection) -> a) -> a {
  let assert Ok(config) = pog.url_config(process.new_name("scoped_pool"), url())
  let assert Ok(started) = config |> pog.pool_size(size) |> pog.start
  with_process(started.pid, fn() { work(started.data) })
}

@external(erlang, "fabric_postgres_test_ffi", "with_process")
fn with_process(pid: process.Pid, work: fn() -> a) -> a

/// A new pool of `size` connections, its configuration changed by
/// `configure`, linked to the caller.
pub fn pool_with(
  size: Int,
  configure: fn(pog.Config) -> pog.Config,
) -> pog.Connection {
  let assert Ok(config) =
    pog.url_config(process.new_name("fabric_postgres_test_pool"), url())
  let assert Ok(started) =
    config |> pog.pool_size(size) |> configure |> pog.start
  started.data
}

/// A schema name no other test uses.
pub fn schema() -> String {
  "t" <> int.to_string(unique())
}

/// Settings of `node` over `connection` in `schema`, migrated.
pub fn migrated(
  connection: pog.Connection,
  node: String,
  schema: String,
) -> Settings {
  let assert Ok(settings) =
    fabric_postgres.settings(connection, node:)
    |> fabric_postgres.with_schema(schema)
  let assert Ok(Nil) = fabric_postgres.migrate(settings)
  settings
}

/// `runtime` with a family budget, for a test that builds its runtime in a
/// helper: `graph.with_family_budget` sets one on a spec, before
/// `graph.build`.
pub fn budgeted(
  runtime: graph.Runtime(context, state, answer),
  limits: budget.Limits,
) -> graph.Runtime(context, state, answer) {
  graph_runtime.with_family_budget(runtime, limits)
}
