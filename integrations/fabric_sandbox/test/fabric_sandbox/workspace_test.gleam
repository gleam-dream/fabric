import fabric_sandbox/workspace.{
  FileTooLarge, InvalidPath, NoSuchFile, TooManyFiles, WorkspaceFull,
}

fn empty() -> workspace.Workspace {
  workspace.new(workspace.limits())
}

pub fn paths_are_normalized_test() {
  assert workspace.normalize("/a//./b/") == Ok("a/b")
  assert workspace.normalize("./notes.md") == Ok("notes.md")
  assert workspace.normalize("a/../b") == Error(InvalidPath("a/../b"))
  assert workspace.normalize("/") == Error(InvalidPath("/"))
  assert workspace.normalize("") == Error(InvalidPath(""))
}

pub fn write_read_delete_test() {
  let assert Ok(ws) = workspace.write(empty(), "/a/b.txt", <<"hi">>)
  assert workspace.read(ws, "a/b.txt") == Ok(<<"hi">>)
  assert workspace.exists(ws, "./a/b.txt")
  let assert Ok(ws) = workspace.write(ws, "a/b.txt", <<"hello">>)
  assert workspace.byte_count(ws) == 5
  assert workspace.file_count(ws) == 1
  let assert Ok(ws) = workspace.delete(ws, "a/b.txt")
  assert workspace.read(ws, "a/b.txt") == Error(NoSuchFile("a/b.txt"))
  assert workspace.delete(ws, "a/b.txt") == Error(NoSuchFile("a/b.txt"))
  assert workspace.byte_count(ws) == 0
}

pub fn list_is_sorted_by_prefix_test() {
  let assert Ok(ws) = workspace.write(empty(), "b", <<>>)
  let assert Ok(ws) = workspace.write(ws, "a/2", <<>>)
  let assert Ok(ws) = workspace.write(ws, "a/1", <<>>)
  assert workspace.list(ws, "") == ["a/1", "a/2", "b"]
  assert workspace.list(ws, "a/") == ["a/1", "a/2"]
}

/// A prefix is normalized as a path is, keeping a trailing `/`.
pub fn list_normalizes_its_prefix_test() {
  let assert Ok(ws) = workspace.write(empty(), "notes/a", <<>>)
  let assert Ok(ws) = workspace.write(ws, "notes2", <<>>)
  let assert Ok(ws) = workspace.write(ws, "b", <<>>)
  assert workspace.list(ws, "./notes") == ["notes/a", "notes2"]
  assert workspace.list(ws, "/notes") == ["notes/a", "notes2"]
  assert workspace.list(ws, "./notes/") == ["notes/a"]
  assert workspace.list(ws, "//notes//") == ["notes/a"]
  assert workspace.list(ws, ".") == ["b", "notes/a", "notes2"]
  assert workspace.list(ws, "/") == ["b", "notes/a", "notes2"]
  assert workspace.list(ws, "../notes") == []
}

pub fn limits_refuse_and_change_nothing_test() {
  let limits =
    workspace.limits()
    |> workspace.with_max_file_bytes(3)
    |> workspace.with_max_files(2)
    |> workspace.with_max_total_bytes(5)
  let ws = workspace.new(limits)
  assert workspace.write(ws, "a", <<"1234">>) == Error(FileTooLarge("a", 4, 3))
  let assert Ok(ws) = workspace.write(ws, "a", <<"123">>)
  assert workspace.write(ws, "b", <<"123">>) == Error(WorkspaceFull(5))
  let assert Ok(ws) = workspace.write(ws, "b", <<"12">>)
  assert workspace.write(ws, "c", <<>>) == Error(TooManyFiles(2))
  // Replacing a file counts its new size only.
  let assert Ok(ws) = workspace.write(ws, "a", <<"1">>)
  assert workspace.byte_count(ws) == 3
}

pub fn default_limits_test() {
  let limits = workspace.limits()
  assert workspace.max_file_bytes(limits) == 4_194_304
  assert workspace.max_files(limits) == 1000
  assert workspace.max_total_bytes(limits) == 33_554_432
}

pub fn tree_names_contents_test() {
  let assert Ok(a) = workspace.write(empty(), "x", <<"1">>)
  let assert Ok(a) = workspace.write(a, "y", <<"2">>)
  let assert Ok(b) = workspace.write(empty(), "y", <<"2">>)
  let assert Ok(b) = workspace.write(b, "x", <<"1">>)
  assert workspace.tree(a) == workspace.tree(b)
  // A path and its bytes cannot trade places.
  let assert Ok(c) = workspace.write(empty(), "x1", <<>>)
  let assert Ok(d) = workspace.write(empty(), "x", <<"1">>)
  assert workspace.tree(c) != workspace.tree(d)
  assert workspace.tree(empty()) != workspace.tree(d)
  let text = workspace.tree_to_string(workspace.tree(a))
  assert workspace.parse_tree(text) == Ok(workspace.tree(a))
  assert workspace.parse_tree("XYZ") == Error(Nil)
}

pub fn restore_keeps_files_test() {
  let assert Ok(ws) = workspace.write(empty(), "x", <<"abc">>)
  let restored = workspace.restore(workspace.limits(), workspace.files(ws))
  assert workspace.tree(restored) == workspace.tree(ws)
  assert workspace.byte_count(restored) == 3
}
