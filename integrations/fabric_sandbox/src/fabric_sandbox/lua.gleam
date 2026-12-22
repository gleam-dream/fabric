//// The evaluator: one Lua chunk, run by Luerl in its own process over a
//// workspace. The chunk reaches nothing outside its Lua state except the
//// workspace, through the `fs` table, and `print`; the `json` table only
//// converts values. Luerl's sandbox removes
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
//// - `fs.read_tree(tree, path)` returns a file of another tree, named by
////   its id as a tool result names it, such as a sub-agent's final tree.
//// - `fs.list_tree(tree, [prefix])` lists that tree's paths as `fs.list`
////   does.
////
//// Another tree is read only, and only through `Reach.trees`: a tree no
//// one holds any more, or a malformed id, raises a Lua error. One
//// evaluation fetches each tree it reads once.
////
//// The `tools` table, when the evaluation may call reads (`with_tools`):
//// `tools.<name>(arguments)` calls one, `tools.all{{name, arguments}, ...}`
//// several at once. The time limit (`with_timeout`) counts only the time
//// the code runs: its clock stops while the code waits for reads.
////
//// The `json` table, in every evaluation, converts natively, outside Lua,
//// by the rules values follow to and from the reads (`with_tools`):
////
//// - `json.decode(text)` returns the value JSON text holds.
//// - `json.encode(value)` returns the value as JSON text, object keys in
////   sorted order; `nil` is `null`. A result longer than `string_bytes`
////   is refused unbuilt.
//// - `json.null` is the one value JSON null reads as; `tools.null` is the
////   same value.
////
//// A conversion runs in the evaluation's own time and heap, as Lua code
//// building the same values would, only faster.
////
//// A refused operation (a missing file, a bad path, a passed limit) raises
//// a Lua error that names the reason; `pcall` catches it.

import fabric_sandbox/workspace.{type Workspace}
import gleam/bit_array
import gleam/int
import gleam/list as glist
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
  /// The evaluator, or something the chunk reached, crashed. Nothing the
  /// chunk did is kept. `reason` names the crash's class and kind, never its
  /// terms, which can hold secrets; the raw crash is a debug log event in
  /// the domain `[fabric_sandbox, crash]`.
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

/// How long one evaluation's code may run; at least 1 ms. Time it waits
/// for the reads it calls (`with_tools`) is not counted.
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

/// The longest string that one library call builds at once, in bytes: a
/// quarter of the heap bound. The heap bound is checked only when the
/// process collects garbage, so one call that builds a huge string in a
/// single allocation would pass it before the check. `string.rep`,
/// `table.concat`, `string.gsub`, `string.format`, `os.date` and
/// `json.encode` can each build a string many times longer than their
/// arguments; they refuse such
/// a string before building it instead, with a Lua error. `print` builds
/// only the output it keeps. `..` joins two strings, so its result is at
/// most twice the longest string the heap bound let live; that bound is
/// left to collection.
pub fn string_bytes(bounds: Bounds) -> Int {
  bounds.heap_bytes / 4
}

/// What an evaluation reaches beyond its own workspace and its output.
pub opaque type Reach {
  Reach(
    trees: fn(String) -> Result(Workspace, String),
    tool_names: List(String),
    call_tools: fn(List(#(String, String))) -> List(Result(String, String)),
  )
}

/// Nothing beyond the workspace: `fs.read_tree` and `fs.list_tree` raise,
/// and the `tools` table holds only `tools.all` and `tools.null`
/// (`json.null`).
pub fn reach() -> Reach {
  Reach(
    trees: fn(_) { Error("no other tree is reachable here") },
    tool_names: [],
    call_tools: fn(calls) {
      glist.map(calls, fn(call: #(String, String)) {
        Error("no tool " <> call.0 <> " here")
      })
    },
  )
}

/// Lets the code call the tools `names` as `tools.<name>(arguments)`, and
/// several at once with `tools.all{{name, arguments}, ...}`. `call` takes
/// each call's name and arguments as JSON, and returns, in order, each
/// output as JSON or the message of the Lua error its call raises.
///
/// Arguments go to JSON as tables do: a table with keys 1..n is an array,
/// one with string keys an object, an empty one `{}`, and `nil` or
/// `tools.null` `null`; no arguments are `{}`. These are `json.encode`'s
/// rules too. A table with only number
/// keys that are not 1..n (an array with gaps), with one key both as a
/// number and as a string, or that holds itself, a string that is not
/// UTF-8, a function and a number that is not finite raise a Lua error
/// naming the read, as does a `tools.all` batch whose keys are not 1..n.
/// An output comes back as a table for an object, a sequence from 1 for an
/// array, a string, number or boolean, and `tools.null` for null; an
/// integer beyond 64 bits comes back as a float, as Lua reads such a
/// numeral, and an output that is not JSON, or holds a number beyond any
/// float, raises a Lua error naming the read. `json.decode` reads text
/// the same way.
pub fn with_tools(
  reach: Reach,
  names: List(String),
  call: fn(List(#(String, String))) -> List(Result(String, String)),
) -> Reach {
  Reach(..reach, tool_names: names, call_tools: call)
}

/// Lets `fs.read_tree` and `fs.list_tree` read the trees `find` returns,
/// by the id text a tool result names; `find` answers why it has none.
pub fn with_trees(
  reach: Reach,
  find: fn(String) -> Result(Workspace, String),
) -> Reach {
  Reach(..reach, trees: find)
}

/// Runs `code` over `workspace`. Blocks the caller for at most the bound's
/// time; the evaluation runs in a process of its own.
pub fn evaluate(
  workspace: Workspace,
  code: String,
  bounds: Bounds,
) -> Evaluation {
  evaluate_reaching(workspace, code, bounds, reach())
}

/// `evaluate`, with `reach` for what lies beyond the workspace.
pub fn evaluate_reaching(
  workspace: Workspace,
  code: String,
  bounds: Bounds,
  reach: Reach,
) -> Evaluation {
  let trees = reach.trees
  ffi_evaluate(
    code,
    workspace,
    Files(
      read:,
      write:,
      delete:,
      list:,
      exists:,
      tree: tree(trees, _),
      tree_read: read,
      tree_list: list,
      tool_names: reach.tool_names,
      call_tools: reach.call_tools,
    ),
    prelude(string_bytes(bounds)),
    bounds.timeout_ms,
    #(
      bounds.heap_bytes,
      workspace.max_file_bytes(workspace.workspace_limits(workspace)),
      string_bytes(bounds),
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
    /// Another tree by its id; the evaluator fetches each tree once.
    tree: fn(BitArray) -> Result(Workspace, String),
    tree_read: fn(Workspace, BitArray) -> Result(BitArray, String),
    tree_list: fn(Workspace, BitArray) -> List(String),
    tool_names: List(String),
    call_tools: fn(List(#(String, String))) -> List(Result(String, String)),
  )
}

/// The tree named by the id text `id`.
fn tree(
  trees: fn(String) -> Result(Workspace, String),
  id: BitArray,
) -> Result(Workspace, String) {
  case bit_array.to_string(id) {
    Ok(text) -> trees(text)
    Error(Nil) -> Error("no tree has the id " <> lossy_text(id))
  }
}

@external(erlang, "fabric_sandbox_ffi", "evaluate")
fn ffi_evaluate(
  code: String,
  workspace: Workspace,
  files: Files,
  prelude: String,
  timeout_ms: Int,
  memory: #(Int, Int, Int),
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

/// Lua run before the model's code, with `cap` the longest string one
/// library call builds (`string_bytes`).
///
/// Luerl 1.5.1 leaves `string.gmatch` a stub that always fails; this one
/// follows Lua 5.4's: a leading `^` is an ordinary character, not an
/// anchor, an empty match right where the previous match ended is
/// skipped, an `init` past the end starts just after it, and a subject or
/// pattern that is neither a string nor a number is a `string expected`
/// error. Drop it once a Luerl release implements `gmatch`.
///
/// `string.rep`, `table.concat`, `string.gsub`, `string.format` and
/// `os.date` build their whole result in one allocation, which the heap
/// bound sees only at the next garbage collection; the wrappers bound the
/// result's bytes first and refuse one longer than `cap`. Each bound reads
/// what Luerl's own function reads: `table.concat` reads its table raw, as
/// Luerl does.
fn prelude(cap: Int) -> String {
  "local cap = " <> int.to_string(cap) <> "\n" <> prelude_body
}

const prelude_body =
  "
do
  local find, sub, unpack = string.find, string.sub, table.unpack
  local rep, concat = string.rep, table.concat
  local gsub, format, pack = string.gsub, string.format, table.pack
  local date = os.date
  local rawlen, rawget = rawlen, rawget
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

  -- Luerl's concat reads the table raw, ignoring __len and __index, so the
  -- count reads it raw too.
  table.concat = function(t, sep, i, j)
    if type(t) == 'table' then
      local between = sep == nil and 0 or length(sep)
      local first, last = tonumber(i or 1), tonumber(j or rawlen(t))
      if between and first and last then
        local bytes = 0
        for k = first, last do
          local size = length(rawget(t, k))
          if size == nil then break end
          bytes = bytes + size + (k > first and between or 0)
          if bytes > cap then refuse('table.concat', 'more than ' .. cap) end
        end
      end
    end
    return concat(t, sep, i, j)
  end

  -- Luerl's gsub refuses an explicit nil count.
  local function substitute(s, pattern, repl, n)
    if n == nil then return gsub(s, pattern, repl) end
    return gsub(s, pattern, repl, n)
  end

  -- The result is the subject's unreplaced bytes and each replacement, so
  -- the subject's length plus every replacement's bounds it. A function or
  -- table replacement is counted as it answers; a string one is counted
  -- once the matches are known: its literal bytes for each match, and the
  -- subject's length for each capture it names, since the captures of
  -- distinct matches never overlap.
  string.gsub = function(s, pattern, repl, n)
    local subject = length(s)
    if subject == nil then return substitute(s, pattern, repl, n) end
    local kind = type(repl)
    if kind == 'string' or kind == 'number' then
      local text = tostring(repl)
      local _, matches = substitute(s, pattern, function() end, n)
      local captures, at = 0, find(text, '%%%d')
      while at do
        captures = captures + 1
        at = find(text, '%%%d', at + 2)
      end
      local bytes = subject + matches * #text + captures * subject
      if bytes > cap then refuse('string.gsub', 'up to ' .. bytes) end
      return substitute(s, pattern, repl, n)
    end
    if kind ~= 'function' and kind ~= 'table' then
      return substitute(s, pattern, repl, n)
    end
    local answer = repl
    if kind == 'table' then answer = function(key) return repl[key] end end
    local bytes = subject
    local counted = function(...)
      local value = answer(...)
      local size = length(value)
      if size and value then
        bytes = bytes + size
        if bytes > cap then refuse('string.gsub', 'more than ' .. cap) end
      end
      return value
    end
    return substitute(s, pattern, counted, n)
  end

  -- string.format passes each string argument of %s through whole, so the
  -- format's length plus every string argument's bounds the bytes that
  -- arrive as binaries; numbers and padding are built as lists, which the
  -- heap bound sees. A table argument is formatted by its __tostring,
  -- called once here so that its string is counted too.
  string.format = function(fmt, ...)
    local bytes = length(fmt)
    if bytes == nil then return format(fmt, ...) end
    local args = pack(...)
    for k = 1, args.n do
      local value = args[k]
      if type(value) == 'table' then
        value = tostring(value)
        args[k] = value
      end
      if type(value) == 'string' then
        bytes = bytes + #value
        if bytes > cap then refuse('string.format', 'more than ' .. cap) end
      end
    end
    return format(fmt, unpack(args, 1, args.n))
  end

  -- os.date replaces each two-byte directive with up to 24 bytes (%c).
  os.date = function(fmt, ...)
    if type(fmt) == 'string' and #fmt * 12 > cap then
      refuse('os.date', 'up to ' .. #fmt * 12)
    end
    return date(fmt, ...)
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
