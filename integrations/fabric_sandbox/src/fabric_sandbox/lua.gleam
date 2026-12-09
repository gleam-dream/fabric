//// The evaluator: one Lua chunk, run by Luerl in its own process over a
//// workspace. The chunk reaches nothing outside its Lua state except the
//// workspace, through the `fs` table, and `print`. Luerl's sandbox removes
//// `io`, `file`, `require`, `load`, `dofile` and the `os` functions that
//// reach the system; `os.time`, `os.clock` and `os.date` remain.
////
//// The `fs` table, over paths relative to the workspace root:
////
//// - `fs.read(path)` returns the file's contents.
//// - `fs.write(path, text)` creates or replaces the file.
//// - `fs.delete(path)` removes the file.
//// - `fs.list([prefix])` returns the sorted paths that start with `prefix`,
////   normalized as a path is, keeping a trailing `/`.
//// - `fs.exists(path)` returns whether the file exists.
////
//// A refused operation (a missing file, a bad path, a passed limit) raises
//// a Lua error that names the reason; `pcall` catches it.

import fabric_sandbox/workspace.{type Workspace}
import gleam/bit_array
import gleam/int
import gleam/option.{type Option}
import gleam/result
import gleam/time/duration.{type Duration}

/// What bounds one evaluation.
pub opaque type Bounds {
  Bounds(output_bytes: Int, timeout_ms: Int, heap_bytes: Int)
}

/// How one evaluation ended.
pub type Evaluation {
  /// The chunk ran to its end, or stopped at a Lua error. The workspace
  /// holds every change made before it stopped. `output` is what `print`
  /// wrote, then the chunk's returned values, one line each, kept up to the
  /// workspace's file limit; `output_bytes` counts all of it.
  Finished(
    workspace: Workspace,
    output: BitArray,
    output_bytes: Int,
    error: Option(String),
  )
  /// The chunk ran past its time and was killed. Nothing it did is kept.
  TimedOut
  /// The chunk's process passed its heap bound and was killed. Nothing it
  /// did is kept.
  HeapExceeded
  /// The evaluator itself failed. Nothing the chunk did is kept.
  Failed(reason: String)
}

/// The default bounds: 16 KiB of output in a tool result, 10 seconds and
/// about 400 MB of process heap.
pub fn bounds() -> Bounds {
  Bounds(output_bytes: 16 * 1024, timeout_ms: 10_000, heap_bytes: 400_000_000)
}

/// The most output, in bytes, that a tool result shows; at least 1. The
/// rest is kept in a workspace file the result names.
pub fn with_output_bytes(bounds: Bounds, bytes: Int) -> Bounds {
  Bounds(..bounds, output_bytes: int.max(1, bytes))
}

/// How long one evaluation may run; at least 1 ms.
pub fn with_timeout(bounds: Bounds, timeout: Duration) -> Bounds {
  Bounds(..bounds, timeout_ms: int.max(1, duration.to_milliseconds(timeout)))
}

/// The heap of the evaluating process, in bytes, including the binaries it
/// references; at least 1 MB.
pub fn with_heap_bytes(bounds: Bounds, bytes: Int) -> Bounds {
  Bounds(..bounds, heap_bytes: int.max(1_000_000, bytes))
}

pub fn output_bytes(bounds: Bounds) -> Int {
  bounds.output_bytes
}

pub fn timeout_ms(bounds: Bounds) -> Int {
  bounds.timeout_ms
}

pub fn heap_bytes(bounds: Bounds) -> Int {
  bounds.heap_bytes
}

/// The longest string that `string.rep` or `table.concat` builds, in bytes:
/// a quarter of the heap bound. The heap bound is checked only when the
/// process collects garbage, so one call that builds a huge string at once
/// would pass it before the check; these two refuse such a string before
/// building it instead, with a Lua error.
pub fn string_bytes(bounds: Bounds) -> Int {
  bounds.heap_bytes / 4
}

/// Runs `code` over `workspace`. Blocks the caller for at most the bound's
/// time; the evaluation runs in a process of its own.
pub fn evaluate(
  workspace: Workspace,
  code: String,
  bounds: Bounds,
) -> Evaluation {
  ffi_evaluate(
    code,
    workspace,
    Files(read:, write:, delete:, list:, exists:),
    prelude(string_bytes(bounds)),
    bounds.timeout_ms,
    #(
      bounds.heap_bytes,
      workspace.max_file_bytes(workspace.workspace_limits(workspace)),
    ),
  )
}

/// Bytes as UTF-8 text, each invalid sequence replaced by U+FFFD.
@external(erlang, "fabric_sandbox_ffi", "lossy_text")
pub fn lossy_text(bytes: BitArray) -> String

/// The workspace operations the `fs` table calls, over raw Lua strings.
type Files {
  Files(
    read: fn(Workspace, BitArray) -> Result(BitArray, String),
    write: fn(Workspace, BitArray, BitArray) -> Result(Workspace, String),
    delete: fn(Workspace, BitArray) -> Result(Workspace, String),
    list: fn(Workspace, BitArray) -> List(String),
    exists: fn(Workspace, BitArray) -> Bool,
  )
}

@external(erlang, "fabric_sandbox_ffi", "evaluate")
fn ffi_evaluate(
  code: String,
  workspace: Workspace,
  files: Files,
  prelude: String,
  timeout_ms: Int,
  memory: #(Int, Int),
) -> Evaluation

fn path(bytes: BitArray) -> Result(String, String) {
  bit_array.to_string(bytes)
  |> result.replace_error(
    workspace.describe(workspace.InvalidPath(lossy_text(bytes))),
  )
}

fn read(ws: Workspace, path_bytes: BitArray) -> Result(BitArray, String) {
  use path <- result.try(path(path_bytes))
  workspace.read(ws, path) |> result.map_error(workspace.describe)
}

fn write(
  ws: Workspace,
  path_bytes: BitArray,
  bytes: BitArray,
) -> Result(Workspace, String) {
  use path <- result.try(path(path_bytes))
  workspace.write(ws, path, bytes) |> result.map_error(workspace.describe)
}

fn delete(ws: Workspace, path_bytes: BitArray) -> Result(Workspace, String) {
  use path <- result.try(path(path_bytes))
  workspace.delete(ws, path) |> result.map_error(workspace.describe)
}

fn list(ws: Workspace, prefix: BitArray) -> List(String) {
  workspace.list(ws, lossy_text(prefix))
}

fn exists(ws: Workspace, path_bytes: BitArray) -> Bool {
  case bit_array.to_string(path_bytes) {
    Ok(path) -> workspace.exists(ws, path)
    Error(Nil) -> False
  }
}

/// Lua run before the model's code, with `cap` the longest string
/// `string.rep` and `table.concat` build.
///
/// Luerl 1.5.1 leaves `string.gmatch` a stub that always fails; this one
/// follows Lua 5.4's: a leading `^` is an ordinary character, not an
/// anchor, an empty match right where the previous match ended is
/// skipped, an `init` past the end starts just after it, and a subject or
/// pattern that is neither a string nor a number is a `string expected`
/// error. Drop it once a Luerl release implements `gmatch`.
///
/// `string.rep` and `table.concat` build their whole result in one
/// allocation, which the heap bound sees only at the next garbage
/// collection; the wrappers count the result's bytes first and refuse one
/// longer than `cap`.
fn prelude(cap: Int) -> String {
  "local cap = " <> int.to_string(cap) <> "\n" <> prelude_body
}

const prelude_body =
  "
do
  local find, sub, unpack = string.find, string.sub, table.unpack
  local rep, concat = string.rep, table.concat
  local type, tostring, tonumber, error = type, tostring, tonumber, error
  local tointeger = math.tointeger

  local function length(value)
    if type(value) == 'string' then return #value end
    if type(value) == 'number' then return #tostring(value) end
    return nil
  end

  local function refuse(name, bytes)
    error(name .. ' would build a string of ' .. bytes
      .. ' bytes; one string holds at most ' .. cap .. ' bytes')
  end

  string.rep = function(s, n, sep)
    local each, count = length(s), tonumber(n)
    local between = sep == nil and 0 or length(sep)
    if each and between and count and count > 1 and each + between > 0 then
      if count > cap then refuse('string.rep', 'more than ' .. cap) end
      local bytes = each * count + between * (count - 1)
      if bytes > cap then refuse('string.rep', bytes) end
    end
    if sep == nil then return rep(s, n) end
    return rep(s, n, sep)
  end

  table.concat = function(t, sep, i, j)
    if type(t) == 'table' then
      local between = sep == nil and 0 or length(sep)
      local first, last = tonumber(i or 1), tonumber(j or #t)
      if between and first and last then
        local bytes = 0
        for k = first, last do
          local size = length(t[k])
          if size == nil then break end
          bytes = bytes + size + (k > first and between or 0)
          if bytes > cap then refuse('table.concat', 'more than ' .. cap) end
        end
      end
    end
    return concat(t, sep, i, j)
  end

  local function text(value, n)
    if type(value) == 'number' then return tostring(value) end
    if type(value) ~= 'string' then
      error('bad argument #' .. n .. [[ to 'gmatch' (string expected, got ]]
        .. type(value) .. ')')
    end
    return value
  end

  string.gmatch = function(s, pattern, init)
    s = text(s, 1)
    pattern = text(pattern, 2)
    if sub(pattern, 1, 1) == '^' then pattern = '%' .. pattern end
    local position = 1
    if init ~= nil then
      position = tointeger(tonumber(init))
      if position == nil then
        error([[bad argument #3 to 'gmatch' (number expected, got ]]
          .. type(init) .. ')')
      end
    end
    if position < 0 then position = #s + position + 1 end
    if position < 1 then position = 1 end
    if position > #s + 1 then position = #s + 1 end
    local last = nil
    return function()
      while position <= #s + 1 do
        local found = {find(s, pattern, position)}
        local b, e = found[1], found[2]
        if b == nil then
          position = #s + 2
          return nil
        end
        if e == last then
          position = b + 1
        else
          position = e + 1
          last = e
          if #found > 2 then return unpack(found, 3, #found) end
          return sub(s, b, e)
        end
      end
      return nil
    end
  end
end
"
