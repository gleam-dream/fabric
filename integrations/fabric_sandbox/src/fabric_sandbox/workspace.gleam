//// A workspace: an in-memory tree of files, each a path and its bytes,
//// bounded in file size, file count and total bytes. A workspace is a
//// value; every change returns a new one. Its tree id names its contents.

import gleam/bit_array
import gleam/crypto
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/result
import gleam/string

/// The bounds a workspace keeps. Writes that would pass one are refused;
/// the workspace is unchanged.
pub opaque type Limits {
  Limits(file_bytes: Int, files: Int, total_bytes: Int)
}

/// A bounded tree of files.
pub opaque type Workspace {
  Workspace(files: Dict(String, BitArray), bytes: Int, limits: Limits)
}

/// The id of a workspace's contents: two workspaces with the same paths
/// and bytes have the same id, and any change gives another.
pub opaque type TreeId {
  TreeId(String)
}

/// Why an operation was refused. Nothing changed.
pub type Refusal {
  /// The path is empty, not UTF-8, longer than `max_path_bytes`, or has a
  /// `..` segment.
  InvalidPath(path: String)
  NoSuchFile(path: String)
  FileTooLarge(path: String, bytes: Int, limit: Int)
  TooManyFiles(limit: Int)
  WorkspaceFull(limit: Int)
}

/// The longest path accepted, in bytes.
pub const max_path_bytes = 512

/// The default limits: files of up to 4 MiB, 1,000 files and 32 MiB in
/// all.
pub fn limits() -> Limits {
  Limits(
    file_bytes: 4 * 1024 * 1024,
    files: 1000,
    total_bytes: 32 * 1024 * 1024,
  )
}

/// The largest file, in bytes; at least 1.
pub fn with_max_file_bytes(limits: Limits, bytes: Int) -> Limits {
  Limits(..limits, file_bytes: int.max(1, bytes))
}

/// The most files; at least 1.
pub fn with_max_files(limits: Limits, files: Int) -> Limits {
  Limits(..limits, files: int.max(1, files))
}

/// The most bytes of all files together; at least 1.
pub fn with_max_total_bytes(limits: Limits, bytes: Int) -> Limits {
  Limits(..limits, total_bytes: int.max(1, bytes))
}

pub fn max_file_bytes(limits: Limits) -> Int {
  limits.file_bytes
}

pub fn max_files(limits: Limits) -> Int {
  limits.files
}

pub fn max_total_bytes(limits: Limits) -> Int {
  limits.total_bytes
}

/// An empty workspace.
pub fn new(limits: Limits) -> Workspace {
  Workspace(files: dict.new(), bytes: 0, limits:)
}

/// A workspace holding `files`, as `files` returned them. The limits bound
/// later writes; restored files are kept even if they pass them.
pub fn restore(limits: Limits, files: List(#(String, BitArray))) -> Workspace {
  let files = dict.from_list(files)
  Workspace(
    files:,
    bytes: dict.fold(files, 0, fn(sum, _, bytes) {
      sum + bit_array.byte_size(bytes)
    }),
    limits:,
  )
}

/// A workspace's limits.
pub fn workspace_limits(workspace: Workspace) -> Limits {
  workspace.limits
}

/// The canonical form of a path: segments separated by one `/`, with no
/// leading `/`, no empty and no `.` segment. `..` is refused.
pub fn normalize(path: String) -> Result(String, Refusal) {
  let segments =
    string.split(path, "/")
    |> list.filter(fn(segment) { segment != "" && segment != "." })
  let normal = string.join(segments, "/")
  case
    normal == ""
    || list.contains(segments, "..")
    || bit_array.byte_size(bit_array.from_string(normal)) > max_path_bytes
  {
    True -> Error(InvalidPath(path))
    False -> Ok(normal)
  }
}

/// A file's bytes.
pub fn read(workspace: Workspace, path: String) -> Result(BitArray, Refusal) {
  use path <- result.try(normalize(path))
  dict.get(workspace.files, path) |> result.replace_error(NoSuchFile(path))
}

/// Whether a file exists at `path`.
pub fn exists(workspace: Workspace, path: String) -> Bool {
  result.is_ok(read(workspace, path))
}

/// Creates or replaces a file.
pub fn write(
  workspace: Workspace,
  path: String,
  bytes: BitArray,
) -> Result(Workspace, Refusal) {
  use path <- result.try(normalize(path))
  let limits = workspace.limits
  let size = bit_array.byte_size(bytes)
  let #(previous, new_file) = case dict.get(workspace.files, path) {
    Ok(old) -> #(bit_array.byte_size(old), False)
    Error(Nil) -> #(0, True)
  }
  let total = workspace.bytes - previous + size
  let count = dict.size(workspace.files)
  case Nil {
    _ if size > limits.file_bytes ->
      Error(FileTooLarge(path, size, limits.file_bytes))
    _ if new_file && count >= limits.files -> Error(TooManyFiles(limits.files))
    _ if total > limits.total_bytes -> Error(WorkspaceFull(limits.total_bytes))
    _ ->
      Ok(
        Workspace(
          ..workspace,
          files: dict.insert(workspace.files, path, bytes),
          bytes: total,
        ),
      )
  }
}

/// Removes a file.
pub fn delete(
  workspace: Workspace,
  path: String,
) -> Result(Workspace, Refusal) {
  use path <- result.try(normalize(path))
  case dict.get(workspace.files, path) {
    Error(Nil) -> Error(NoSuchFile(path))
    Ok(old) ->
      Ok(
        Workspace(
          ..workspace,
          files: dict.delete(workspace.files, path),
          bytes: workspace.bytes - bit_array.byte_size(old),
        ),
      )
  }
}

/// The sorted paths that start with `prefix`, normalized as a path is:
/// `./notes` and `/notes` list what `notes` does, and a trailing `/` is
/// kept, so `notes/` lists only what is inside `notes`. `""`, `.` and `/`
/// list every path; a prefix with a `..` segment lists none.
pub fn list(workspace: Workspace, prefix: String) -> List(String) {
  case list_prefix(prefix) {
    Error(Nil) -> []
    Ok(prefix) ->
      dict.keys(workspace.files)
      |> list.filter(string.starts_with(_, prefix))
      |> list.sort(string.compare)
  }
}

fn list_prefix(prefix: String) -> Result(String, Nil) {
  case normalize(prefix) {
    Ok(normal) ->
      case string.ends_with(prefix, "/") {
        True -> Ok(normal <> "/")
        False -> Ok(normal)
      }
    Error(_) ->
      case
        string.split(prefix, "/")
        |> list.all(fn(segment) { segment == "" || segment == "." })
      {
        True -> Ok("")
        False -> Error(Nil)
      }
  }
}

/// Every file, sorted by path.
pub fn files(workspace: Workspace) -> List(#(String, BitArray)) {
  dict.to_list(workspace.files)
  |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
}

pub fn file_count(workspace: Workspace) -> Int {
  dict.size(workspace.files)
}

/// The bytes of all files together.
pub fn byte_count(workspace: Workspace) -> Int {
  workspace.bytes
}

/// The id of the workspace's contents: the first 128 bits of a SHA-256
/// over every path and its bytes, in path order, as 32 hex digits.
pub fn tree(workspace: Workspace) -> TreeId {
  let encoded =
    list.fold(files(workspace), <<>>, fn(acc, file) {
      let #(path, bytes) = file
      let path = bit_array.from_string(path)
      <<
        acc:bits,
        { bit_array.byte_size(path) }:size(32),
        path:bits,
        { bit_array.byte_size(bytes) }:size(64),
        bytes:bits,
      >>
    })
  let digest = crypto.hash(crypto.Sha256, encoded)
  let assert Ok(head) = bit_array.slice(digest, 0, 16)
  TreeId(string.lowercase(bit_array.base16_encode(head)))
}

pub fn tree_to_string(tree: TreeId) -> String {
  let TreeId(text) = tree
  text
}

/// A tree id from its text: 32 lowercase hex digits.
pub fn parse_tree(text: String) -> Result(TreeId, Nil) {
  case
    string.length(text) == 32
    && string.to_graphemes(text)
    |> list.all(string.contains("0123456789abcdef", _))
  {
    True -> Ok(TreeId(text))
    False -> Error(Nil)
  }
}

/// A refusal as one sentence the model can read.
pub fn describe(refusal: Refusal) -> String {
  case refusal {
    InvalidPath(path) ->
      "invalid path "
      <> string.inspect(path)
      <> ": use a relative path of at most "
      <> int.to_string(max_path_bytes)
      <> " bytes without .. segments"
    NoSuchFile(path) -> "no such file: " <> path
    FileTooLarge(path, bytes, limit) ->
      path
      <> " would be "
      <> int.to_string(bytes)
      <> " bytes; a file holds at most "
      <> int.to_string(limit)
    TooManyFiles(limit) ->
      "the workspace holds at most " <> int.to_string(limit) <> " files"
    WorkspaceFull(limit) ->
      "the workspace holds at most "
      <> int.to_string(limit)
      <> " bytes in all files"
  }
}
