//// The PostgreSQL backend passes Fabric's leased backend conformance
//// checks (`fabric/conformance.checks`), each in a schema of
//// its own.

import fabric/store/conformance
import fabric_postgres
import fabric_postgres/support
import gleam/list
import gleeunit/should

pub fn the_postgres_backend_conforms_test() {
  use connection <- support.using_pool(20)
  conformance.checks(fn() {
    fabric_postgres.backend(support.migrated(connection, "a", support.schema()))
  })
  |> list.filter_map(fn(check) {
    case check.run() {
      Ok(Nil) -> Error(Nil)
      Error(problem) -> Ok(#(check.name, problem))
    }
  })
  |> should.equal([])
}
