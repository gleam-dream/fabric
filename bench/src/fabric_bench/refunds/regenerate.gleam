//// Writes the refund desk's generated workspaces and answer keys under
//// `data/refunds/<size>/`, from the bench directory:
////
//// ```sh
//// cd bench && gleam run -m fabric_bench/refunds/regenerate
//// ```
////
//// Each size's workspace goes to `workspace/`, its answer key beside it in
//// `answer-key.json`, so a copy of the workspace never holds the key. The
//// workspace directory is replaced whole. A test checks that the committed
//// files are what the generator writes.

import fabric_bench/arm
import fabric_bench/refunds/grade
import fabric_bench/refunds/workspace.{type Size, Large, Small}
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/result
import gleam/string
import simplifile

/// Where a size's files go, relative to the bench directory.
pub fn directory(size: Size) -> String {
  "data/refunds/" <> workspace.size_name(size)
}

pub fn main() -> Nil {
  case list.try_each([Small, Large], write) {
    Ok(Nil) -> Nil
    Error(problem) -> {
      io.println_error("regenerate: " <> problem)
      halt(1)
    }
  }
}

@external(erlang, "erlang", "halt")
fn halt(status: Int) -> Nil

fn write(size: Size) -> Result(Nil, String) {
  let generated = workspace.generate(size)
  let root = directory(size)
  let files = root <> "/workspace"
  let describe = fn(error) { simplifile.describe_error(error) }
  let _ = simplifile.delete(files)
  use Nil <- result.try(
    list.try_each(generated.files, fn(file) {
      let path = files <> "/" <> file.0
      let parent =
        string.split(path, "/") |> list.reverse |> list.drop(1) |> list.reverse
      use Nil <- result.try(
        simplifile.create_directory_all(string.join(parent, "/")),
      )
      simplifile.write(path, file.1)
    })
    |> result.map_error(describe),
  )
  use Nil <- result.try(
    simplifile.write(
      root <> "/answer-key.json",
      json.to_string(grade.key_to_json(generated.key)) <> "\n",
    )
    |> result.map_error(describe),
  )
  let tokens =
    list.fold(generated.files, 0, fn(sum, file) { sum + arm.tokens_of(file.1) })
  io.println(
    root
    <> ": "
    <> int.to_string(list.length(generated.files))
    <> " files, about "
    <> int.to_string(tokens)
    <> " tokens of evidence, "
    <> int.to_string(list.length(generated.key.refunds))
    <> " refunds and "
    <> int.to_string(list.length(generated.key.flags))
    <> " flags expected",
  )
  Ok(Nil)
}
