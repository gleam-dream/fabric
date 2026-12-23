import fabric_sandbox/lua
import fabric_sandbox/workspace
import gleam/bit_array
import gleam/erlang/process.{type Pid}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import gleam/time/duration

fn evaluate(code: String) -> lua.Evaluation {
  lua.evaluate(workspace.new(workspace.limits()), code, lua.bounds())
}

/// What the chunk printed, with `error: ...` appended when it stopped at
/// a Lua error.
fn output(code: String) -> String {
  case evaluate(code) {
    lua.Finished(output:, error: None, ..) -> lua.lossy_text(output)
    lua.Finished(output:, error: Some(message), ..) ->
      lua.lossy_text(output) <> "error: " <> message
    other -> string.inspect(other)
  }
}

// string.gmatch, the polyfill ------------------------------------------------

pub fn gmatch_words_test() {
  assert output(
      "for w in string.gmatch('one two  three', '%a+') do print(w) end",
    )
    == "one\ntwo\nthree\n"
}

pub fn gmatch_as_a_method_test() {
  assert output("for w in ('a b'):gmatch('%S+') do print(w) end") == "a\nb\n"
}

pub fn gmatch_key_value_pairs_test() {
  assert output(
      "for k, v in ('a=1, b = 2,c=x'):gmatch('(%w+)%s*=%s*(%w+)') do print(k, v) end",
    )
    == "a\t1\nb\t2\nc\tx\n"
}

pub fn gmatch_lines_test() {
  assert output("for l in ('x\\ny\\n\\nz'):gmatch('[^\\n]+') do print(l) end")
    == "x\ny\nz\n"
  // An empty line is an empty match, as in Lua 5.4.
  assert output(
      "for l in ('x\\ny\\n\\nz'):gmatch('([^\\n]*)\\n?') do print('[' .. l .. ']') end",
    )
    == "[x]\n[y]\n[]\n[z]\n"
}

pub fn gmatch_position_captures_test() {
  assert output("for p in ('hello'):gmatch('()l') do print(p) end") == "3\n4\n"
}

pub fn gmatch_skips_an_empty_match_after_a_match_test() {
  assert output("for a in ('abc'):gmatch('%a*') do print('[' .. a .. ']') end")
    == "[abc]\n"
  assert output("for a in ('a,b'):gmatch('%a*') do print('[' .. a .. ']') end")
    == "[a]\n[b]\n"
}

pub fn gmatch_leading_caret_is_not_an_anchor_test() {
  assert output("for w in ('^a ^b c'):gmatch('^%a') do print(w) end")
    == "^a\n^b\n"
}

pub fn gmatch_numbers_and_init_test() {
  assert output(
      "local s = 0 for n in ('1, 22, 333'):gmatch('%d+') do s = s + tonumber(n) end print(math.tointeger(s))",
    )
    == "356\n"
  assert output("for w in ('ab cd ef'):gmatch('%a+', 4) do print(w) end")
    == "cd\nef\n"
}

/// Lua 5.4 moves an init past the end back to just after it, where an
/// empty pattern still matches once.
pub fn gmatch_init_past_the_end_test() {
  assert output(
      "local n = 0 for m in ('abc'):gmatch('', 10) do n = n + 1 print('[' .. m .. ']') end print(n)",
    )
    == "[]\n1\n"
  assert output(
      "local n = 0 for m in ('abc'):gmatch('%a', 10) do n = n + 1 end print(n)",
    )
    == "0\n"
  assert output("for w in ('ab cd'):gmatch('%a+', -2) do print(w) end")
    == "cd\n"
}

pub fn gmatch_wants_a_string_subject_test() {
  assert output("print(pcall(string.gmatch, nil, '%a'))")
    == "false\tbad argument #1 to 'gmatch' (string expected, got nil)\n"
  assert output("print(pcall(string.gmatch, 'a', {}))")
    == "false\tbad argument #2 to 'gmatch' (string expected, got table)\n"
  assert output("print(pcall(string.gmatch, 'a', '%a', {}))")
    == "false\tbad argument #3 to 'gmatch' (number expected, got table)\n"
  // A number is a string to gmatch, as in Lua.
  assert output(
      "local last for d in string.gmatch(2024, '%d') do last = d end print(last)",
    )
    == "4\n"
}

pub fn gmatch_without_match_test() {
  assert output(
      "local n = 0 for w in ('abc'):gmatch('%d') do n = n + 1 end print(n)",
    )
    == "0\n"
}

// Standard functions models commonly use -------------------------------------

pub fn string_functions_test() {
  assert output(
      "print(('abc'):rep(2, ','), ('Hi'):upper(), ('Hi'):lower(), ('hello'):sub(2, -2), ('abc'):reverse(), #'abc', ('abc'):len())",
    )
    == "abc,abc\tHI\thi\tell\tcba\t3\t3\n"
  assert output(
      "print(string.format('%5.2f|%d|%s|%x|%-3s|%q', 3.14159, 42, 'hi', 255, 'x', 'a'))",
    )
    == " 3.14|42|hi|ff|x  |\"a\"\n"
  assert output("print(('a.b'):find('.', 1, true))") == "2\t2\n"
  assert output("print(('key = val'):match('^(%w+)%s*=%s*(%w+)$'))")
    == "key\tval\n"
  assert output("print(('  trim  '):match('^%s*(.-)%s*$') .. '|')") == "trim|\n"
  assert output("print(('hello world'):gsub('o', '0'))") == "hell0 w0rld\t2\n"
  assert output("print((('ab'):gsub('%w', function(c) return c:upper() end)))")
    == "AB\n"
  assert output("print((('hello'):gsub('l', {l = 'L'})))") == "heLLo\n"
  assert output("print(('abc'):byte(1, -1))") == "97\t98\t99\n"
  assert output("print(string.char(72, 105))") == "Hi\n"
  assert output("print(('%d items'):format(3))") == "3 items\n"
}

pub fn table_functions_test() {
  assert output(
      "local t = {3, 1, 2} table.sort(t) print(table.concat(t, ',')) table.sort(t, function(a, b) return a > b end) print(table.concat(t, ','))",
    )
    == "1,2,3\n3,2,1\n"
  assert output(
      "local t = {} table.insert(t, 'a') table.insert(t, 1, 'b') print(table.remove(t), table.remove(t, 1), #t)",
    )
    == "a\tb\t0\n"
  assert output("print(table.unpack({1, 2, 3}))") == "1\t2\t3\n"
  assert output("print(table.pack(1, 2, nil).n)") == "3\n"
}

pub fn math_functions_test() {
  assert output(
      "print(math.floor(3.7), math.ceil(3.2), math.max(1, 5, 3), math.min(2, 0), math.abs(-3), math.sqrt(16), math.fmod(7, 3), math.tointeger(3.0))",
    )
    == "3\t4\t5\t0\t3\t4.0\t1\t3\n"
  assert output("print(7 // 2, 7 % 3, 2 ^ 10, 3 & 5, 1 << 4)")
    == "3\t1\t1024.0\t1\t16\n"
  assert output("print(math.type(1), math.type(1.0), math.huge > 0)")
    == "integer\tfloat\ttrue\n"
  assert output("local r = math.random(1, 10) print(r >= 1 and r <= 10)")
    == "true\n"
}

pub fn basic_functions_test() {
  assert output("print(tonumber('ff', 16) == 255, tonumber('x'), type({}))")
    == "true\tnil\ttable\n"
  assert output("print(select(2, 'a', 'b', 'c'))") == "b\tc\n"
  assert output(
      "local n = 0 for _, v in pairs({a = 1, b = 2}) do n = n + v end for _, v in ipairs({10, 20}) do n = n + v end print(n)",
    )
    == "33\n"
  assert output("print(pcall(error, 'boom'))") == "false\tboom\n"
  assert output(
      "local t = setmetatable({}, {__index = function(_, k) return k .. '!' end}) print(t.hi, rawget(t, 'hi'))",
    )
    == "hi!\tnil\n"
  assert output("print(os.time() > 0, os.date('%Y') ~= nil)") == "true\ttrue\n"
  assert output("print(utf8.char(72, 228), utf8.len('h\\u{e4}'))") == "Hä\t2\n"
}

/// Functions Luerl 1.5.1 lacks or answers unlike Lua 5.3. A failure here
/// means a release changed one: update the README's list.
pub fn known_gaps_test() {
  assert output("print(table.move, coroutine, string.pack)")
    == "nil\tnil\tnil\n"
  // Lua 5.3 answers integers here.
  assert output("print(tonumber('42'), select('#', 1, 2))") == "42.0\t2.0\n"
  // goto stops the evaluator rather than raising a Lua error.
  let assert lua.Failed(_) = evaluate("goto done ::done::")
}

// The sandbox -----------------------------------------------------------------

pub fn system_reach_is_removed_test() {
  assert output(
      "for _, f in ipairs({'io', 'file', 'require', 'load', 'dofile', 'loadstring', 'package'}) do print(type(_G[f]) == 'function') end print(type(os.execute), type(os.getenv), type(os.remove))",
    )
    == "false\nfalse\nfalse\nfalse\nfalse\nfalse\nfalse\nstring\tstring\tstring\n"
}

pub fn returned_values_follow_printed_output_test() {
  assert output("print('first') return 1, 'two'") == "first\n1\ttwo\n"
}

pub fn lua_errors_are_text_test() {
  assert output("print('before') error('custom failure')")
    == "before\nerror: custom failure"
  assert output("local x = nil return x.y")
    == "error: invalid index in nil: 'y'"
  let assert lua.Finished(error: Some(message), ..) = evaluate("local x = ")
  assert string.starts_with(message, "line 1:")
}

// The fs table -----------------------------------------------------------------

pub fn fs_functions_test() {
  let assert lua.Finished(workspace: after, output:, error: None, ..) =
    evaluate(
      "fs.write('a/b.txt', 'hello') fs.write('/a/c.txt', 42) fs.write('d', 'x') fs.delete('d')
       print(fs.read('a/b.txt'), fs.read('a/c.txt'), fs.exists('a/b.txt'), fs.exists('d'))
       print(table.concat(fs.list(), ','), #fs.list('a/c'))",
    )
  assert lua.lossy_text(output)
    == "hello\t42\ttrue\tfalse\na/b.txt,a/c.txt\t1\n"
  assert workspace.list(after, "") == ["a/b.txt", "a/c.txt"]
}

pub fn fs_list_normalizes_its_prefix_test() {
  assert output(
      "fs.write('notes/a', '') fs.write('b', '') print(#fs.list('./notes'), #fs.list('/notes/'), #fs.list('.'))",
    )
    == "1\t1\t2\n"
}

pub fn fs_refusals_are_lua_errors_test() {
  assert output("fs.read('missing')") == "error: no such file: missing"
  assert output("print(pcall(fs.read, 'missing'))")
    == "false\tno such file: missing\n"
  assert output("fs.write('../up', 'x')")
    == "error: invalid path \"../up\": use a relative path of at most 512 bytes without .. segments"
  assert output("fs.write('t', {})")
    == "error: fs.write expects a path and a string"
}

pub fn writes_before_an_error_are_kept_test() {
  let assert lua.Finished(workspace: after, error: Some(_), ..) =
    evaluate("fs.write('kept', 'yes') error('later')")
  assert workspace.read(after, "kept") == Ok(<<"yes">>)
}

pub fn workspace_limits_apply_test() {
  let limits =
    workspace.limits()
    |> workspace.with_max_file_bytes(4)
    |> workspace.with_max_files(2)
  let assert lua.Finished(error: Some(message), ..) =
    lua.evaluate(workspace.new(limits), "fs.write('a', '12345')", lua.bounds())
  assert message == "a would be 5 bytes; a file holds at most 4"
  let assert lua.Finished(workspace: after, error: Some(message), ..) =
    lua.evaluate(
      workspace.new(limits),
      "fs.write('a', '1') fs.write('b', '2') fs.write('c', '3')",
      lua.bounds(),
    )
  assert message == "the workspace holds at most 2 files"
  assert workspace.list(after, "") == ["a", "b"]
}

// Bounds -----------------------------------------------------------------------

pub fn timeout_kills_and_keeps_nothing_test() {
  let bounds = lua.bounds() |> lua.with_timeout(duration.milliseconds(200))
  assert lua.evaluate(
      workspace.new(workspace.limits()),
      "fs.write('a', 'b') while true do end",
      bounds,
    )
    == lua.TimedOut
}

/// Fabric kills a tool's task on cancellation or on its tool timeout, which
/// can be shorter than the evaluation's own. The evaluation must not
/// outlive the process that asked for it.
pub fn a_killed_caller_takes_its_evaluation_with_it_test() {
  let assert [] = evaluators()
  let bounds = lua.bounds() |> lua.with_timeout(duration.seconds(60))
  let caller =
    process.spawn_unlinked(fn() {
      lua.evaluate(
        workspace.new(workspace.limits()),
        "while true do end",
        bounds,
      )
    })
  let assert Ok([_]) = eventually(fn() { evaluators() != [] }, 2000)
  process.kill(caller)
  let assert Ok([]) = eventually(fn() { evaluators() == [] }, 1000)
}

/// The watchdog starts before the chunk runs, so a caller that died before
/// it started is noticed too: a monitor of a dead process fires at once.
pub fn a_caller_already_gone_takes_its_evaluation_with_it_test() {
  assert watched_by_a_dead_caller() == Ok(Nil)
}

@external(erlang, "fabric_sandbox_test_ffi", "watched_by_a_dead_caller")
fn watched_by_a_dead_caller() -> Result(Nil, Nil)

@external(erlang, "fabric_sandbox_test_ffi", "evaluators")
fn evaluators() -> List(Pid)

/// The evaluators once `ready` holds, polling for up to `within_ms`.
fn eventually(ready: fn() -> Bool, within_ms: Int) -> Result(List(Pid), Nil) {
  case ready(), within_ms <= 0 {
    True, _ -> Ok(evaluators())
    False, True -> Error(Nil)
    False, False -> {
      process.sleep(10)
      eventually(ready, within_ms - 10)
    }
  }
}

pub fn heap_bound_kills_test() {
  let bounds =
    lua.bounds()
    |> lua.with_heap_bytes(20_000_000)
    |> lua.with_timeout(duration.seconds(20))
  assert lua.evaluate(
      workspace.new(workspace.limits()),
      "local t = {} for i = 1, 10000000 do t[i] = i end",
      bounds,
    )
    == lua.HeapExceeded
}

/// What a chunk printed, or its error, under a 20 MB heap bound, whose
/// string cap is 5 MB.
fn bounded_output(code: String) -> String {
  let bounds =
    lua.bounds()
    |> lua.with_heap_bytes(20_000_000)
    |> lua.with_timeout(duration.seconds(20))
  assert lua.string_bytes(bounds) == 5_000_000
  case lua.evaluate(workspace.new(workspace.limits()), code, bounds) {
    lua.Finished(output:, error: None, ..) -> lua.lossy_text(output)
    lua.Finished(output:, error: Some(message), ..) ->
      lua.lossy_text(output) <> "error: " <> message
    other -> string.inspect(other)
  }
}

/// One `string.rep` would allocate its whole result before the heap bound
/// is next checked, so a result past the string cap is refused unbuilt.
pub fn string_rep_past_the_cap_is_refused_test() {
  assert bounded_output("return #string.rep('x', 5000000)") == "5000000\n"
  assert bounded_output("return #string.rep('x', 4000000, 'y')")
    == "error: string.rep would build a string of 7999999 bytes; one string holds at most 5000000 bytes"
  // A count past the cap is refused before the bytes are multiplied out.
  assert bounded_output("return #string.rep('x', 200000000)")
    == "error: string.rep would build a string of more than 5000000 bytes; one string holds at most 5000000 bytes"
  assert bounded_output("return #('ab'):rep(2000000, ',')")
    == "error: string.rep would build a string of 5999999 bytes; one string holds at most 5000000 bytes"
  assert bounded_output("return #string.rep('x', 1e18)")
    == "error: string.rep would build a string of more than 5000000 bytes; one string holds at most 5000000 bytes"
  assert bounded_output("print(pcall(string.rep, 'xy', 3000000))")
    == "false\tstring.rep would build a string of 6000000 bytes; one string holds at most 5000000 bytes\n"
  // The case that once took 1.65 GB, under the default bounds.
  assert output(
      "local s = string.rep('x', 1000000) return #string.rep(s, 1500)",
    )
    == "error: string.rep would build a string of 1500000000 bytes; one string holds at most 100000000 bytes"
}

pub fn table_concat_past_the_cap_is_refused_test() {
  assert bounded_output(
      "local s, t = string.rep('x', 100000), {} for i = 1, 4 do t[i] = s end return #table.concat(t, ',')",
    )
    == "400003\n"
  assert bounded_output(
      "local s, t = string.rep('x', 1000000), {} for i = 1, 6 do t[i] = s end return #table.concat(t)",
    )
    == "error: table.concat would build a string of more than 5000000 bytes; one string holds at most 5000000 bytes"
  // Only the elements asked for count.
  assert bounded_output(
      "local s = string.rep('x', 1000000) local t = {s, 'a', 'b', 'c', s, s, s, s, s, s} return table.concat(t, '', 2, 4)",
    )
    == "abc\n"
}

/// The count reads the table raw, as Luerl's concat does: a `__len` that
/// hides the elements does not hide their bytes.
pub fn table_concat_counts_the_raw_table_test() {
  assert bounded_output(
      "local s = string.rep('x', 1000000)
       local t = setmetatable({s, s, s, s, s, s}, {__len = function() return 0 end})
       return #table.concat(t)",
    )
    == "error: table.concat would build a string of more than 5000000 bytes; one string holds at most 5000000 bytes"
  // An __index that answers for missing elements adds nothing to count.
  assert bounded_output(
      "local s = string.rep('x', 1000000)
       local t = setmetatable({'a', 'b'}, {__index = function() return s end})
       return table.concat(t)",
    )
    == "ab\n"
}

pub fn string_gsub_past_the_cap_is_refused_test() {
  let refused =
    "string.gsub would build a string of more than 5000000 bytes; one string holds at most 5000000 bytes"
  // A function that answers each match with a large string.
  assert bounded_output(
      "local r = string.rep('x', 1000000)
       return #(('.'):rep(100):gsub('.', function() return r end))",
    )
    == "error: " <> refused
  // A table whose entry is a large string.
  assert bounded_output(
      "local t = {['.'] = string.rep('x', 1000000)}
       return #(('.'):rep(100):gsub('.', t))",
    )
    == "error: " <> refused
  // A string that names the whole match many times. The subject is kept
  // small enough that counting its matches stays well within the heap.
  assert bounded_output(
      "local s = string.rep('x', 60000)
       return #(s:gsub('.+', ('%0'):rep(100)))",
    )
    == "error: string.gsub would build a string of up to 6060200 bytes; one string holds at most 5000000 bytes"
  // Ordinary replacements still work, and pcall catches a refusal.
  assert bounded_output(
      "print((('a b c'):gsub('%w', function(w) return w:upper() end)))
       print((('a b'):gsub('%w', {a = 'x'})))
       print((('a b'):gsub('(%w)', '<%1>')))
       print(pcall(string.gsub, ('.'):rep(100), '.', function() return ('x'):rep(1000000) end))",
    )
    == "A B C\nx b\n<a> <b>\nfalse\t" <> refused <> "\n"
}

pub fn string_format_past_the_cap_is_refused_test() {
  assert bounded_output(
      "local s, t = string.rep('x', 1000000), {}
       for i = 1, 100 do t[i] = s end
       return #string.format(('%s'):rep(100), table.unpack(t))",
    )
    == "error: string.format would build a string of more than 5000000 bytes; one string holds at most 5000000 bytes"
  // A table's __tostring string counts too.
  assert bounded_output(
      "local s = string.rep('x', 1000000)
       local big = setmetatable({}, {__tostring = function() return s end})
       return #string.format(('%s'):rep(10), big, big, big, big, big, big, big, big, big, big)",
    )
    == "error: string.format would build a string of more than 5000000 bytes; one string holds at most 5000000 bytes"
  assert bounded_output(
      "local named = setmetatable({}, {__tostring = function() return 'n' end})
       return string.format('%s=%d %5.1f %q', named, 3, 2.5, 'a')",
    )
    == "n=3   2.5 \"a\"\n"
}

pub fn os_date_past_the_cap_is_refused_test() {
  assert bounded_output("return #os.date(('%c'):rep(250000))")
    == "error: os.date would build a string of up to 6000000 bytes; one string holds at most 5000000 bytes"
  assert bounded_output("return #os.date('%Y-%m-%d', 0)") == "10\n"
}

/// `print` builds only the output it keeps, however often a line names a
/// large string.
pub fn print_builds_only_the_kept_output_test() {
  let assert lua.Finished(output:, output_bytes:, error: None, ..) =
    lua.evaluate(
      workspace.new(workspace.limits() |> workspace.with_max_file_bytes(4)),
      "local s = string.rep('x', 1000000)
       local t = {} for i = 1, 200 do t[i] = s end
       print(table.unpack(t))",
      lua.bounds() |> lua.with_heap_bytes(20_000_000),
    )
  assert output == <<"xxxx">>
  assert output_bytes == 200 * 1_000_000 + 199 + 1
}

pub fn output_is_kept_up_to_the_file_limit_test() {
  let limits = workspace.limits() |> workspace.with_max_file_bytes(10)
  let assert lua.Finished(output:, output_bytes:, ..) =
    lua.evaluate(
      workspace.new(limits),
      "for i = 1, 10 do print('line') end",
      lua.bounds(),
    )
  assert output == <<"line\nline\n">>
  assert output_bytes == 50
}

// fs.read_tree and fs.list_tree ----------------------------------------------

fn reaching(code: String) -> String {
  let other =
    workspace.restore(workspace.limits(), [
      #("a/one.txt", <<"1">>),
      #("b.txt", <<"2">>),
    ])
  let reach =
    lua.reach()
    |> lua.with_trees(fn(id) {
      case id == "known" {
        True -> Ok(other)
        False -> Error("no tree has the id " <> id)
      }
    })
  case
    lua.evaluate_reaching(
      workspace.new(workspace.limits()),
      code,
      lua.bounds(),
      reach,
    )
  {
    lua.Finished(output:, error: None, ..) -> lua.lossy_text(output)
    lua.Finished(output:, error: Some(message), ..) ->
      lua.lossy_text(output) <> "error: " <> message
    other -> string.inspect(other)
  }
}

pub fn read_tree_reads_another_tree_test() {
  assert reaching("print(fs.read_tree('known', 'b.txt'))") == "2\n"
  assert reaching("print(table.concat(fs.list_tree('known'), ','))")
    == "a/one.txt,b.txt\n"
  assert reaching("print(table.concat(fs.list_tree('known', 'a/'), ','))")
    == "a/one.txt\n"
}

pub fn read_tree_raises_for_an_unknown_tree_or_file_test() {
  assert string.contains(
    reaching("fs.read_tree('gone', 'b.txt')"),
    "error: no tree has the id gone",
  )
  assert string.contains(reaching("fs.read_tree('known', 'c.txt')"), "error: ")
  assert reaching("print(pcall(fs.list_tree, 'gone'))")
    |> string.starts_with("false\t")
}

pub fn without_reach_read_tree_raises_test() {
  assert string.contains(
    output("fs.read_tree('known', 'b.txt')"),
    "error: no other tree is reachable here",
  )
}

/// A crash of what Lua reaches, here a persistence that panics, is told by
/// its kind and never by its terms, which can hold credentials.
pub fn a_crash_is_reported_without_its_terms_test() {
  let evaluated = fn(find) {
    lua.evaluate_reaching(
      workspace.new(workspace.limits()),
      "return pcall(fs.read_tree, 'known', 'b.txt')",
      lua.bounds(),
      lua.reach() |> lua.with_trees(find),
    )
  }
  let assert lua.Failed(panicked) =
    evaluated(fn(_) { panic as "password=hunter2" })
  let assert lua.Failed(unmatched) =
    evaluated(fn(_) {
      let assert Ok(found) = connect("password=hunter2")
      found
    })
  let assert lua.Failed(exited) =
    evaluated(fn(_) { exit(#("password=hunter2", 1)) })
  assert panicked == "error: gleam panic"
  assert unmatched == "error: gleam let_assert"
  assert exited == "exit: unrecognized reason"
}

fn connect(url: String) -> Result(Result(workspace.Workspace, String), String) {
  Error("refused by " <> url)
}

@external(erlang, "erlang", "exit")
fn exit(reason: reason) -> anything

pub fn one_evaluation_fetches_each_tree_once_test() {
  let fetches = process.new_subject()
  let other = workspace.restore(workspace.limits(), [#("b.txt", <<"2">>)])
  let reach =
    lua.reach()
    |> lua.with_trees(fn(id) {
      process.send(fetches, id)
      Ok(other)
    })
  let assert lua.Finished(output:, error: None, ..) =
    lua.evaluate_reaching(
      workspace.new(workspace.limits()),
      "print(fs.read_tree('t', 'b.txt'), fs.read_tree('t', 'b.txt'), #fs.list_tree('t'))",
      lua.bounds(),
      reach,
    )
  assert output == <<"2\t2\t1\n">>
  assert process.receive(fetches, 0) == Ok("t")
  assert process.receive(fetches, 0) == Error(Nil)
}

// the tools bridge -------------------------------------------------------------

/// Runs `code` with one tool, `echo`, answered by `answer` from its
/// arguments, under `bounds`.
fn bridged(
  code: String,
  bounds: lua.Bounds,
  answer: fn(String) -> Result(String, String),
) -> String {
  let reach =
    lua.reach()
    |> lua.with_tools(["echo"], fn(calls) {
      list.map(calls, fn(call: #(String, String)) { answer(call.1) })
    })
  case
    lua.evaluate_reaching(
      workspace.new(workspace.limits()),
      code,
      bounds,
      reach,
    )
  {
    lua.Finished(output:, error: None, ..) -> lua.lossy_text(output)
    lua.Finished(output:, error: Some(message), ..) ->
      lua.lossy_text(output) <> "error: " <> message
    other -> string.inspect(other)
  }
}

fn echoed(code: String) -> String {
  bridged(code, lua.bounds(), Ok)
}

pub fn arguments_that_are_not_json_raise_a_lua_error_test() {
  let cyclic = echoed("local t = {} t.self = t print(pcall(tools.echo, t))")
  assert string.starts_with(cyclic, "false\techo: the arguments are not JSON")
  let bytes = echoed("print(pcall(tools.echo, {s = '\\255'}))")
  assert string.starts_with(bytes, "false\techo: the arguments are not JSON")
  let gaps = echoed("print(pcall(tools.echo, {[1] = 'a', [3] = 'c'}))")
  assert string.contains(gaps, "an array with gaps")
  let twice =
    echoed("print(pcall(tools.echo, {[1] = 'a', ['1'] = 'b', x = 1}))")
  assert string.contains(twice, "both as a number and as a string")
  // A sequence is still an array, and string keys an object.
  assert echoed("local v = tools.echo{1, 2} print(#v, v[2])") == "2\t2\n"
}

pub fn a_batch_with_gaps_raises_a_lua_error_test() {
  let gaps =
    echoed("print(pcall(tools.all, {[1] = {'echo', {}}, [3] = {'echo', {}}}))")
  assert string.contains(gaps, "with no gaps")
  assert echoed("print(#tools.all{{'echo', {a = 1}}, {'echo', {b = 2}}})")
    == "2\n"
}

pub fn a_result_lua_cannot_hold_raises_a_lua_error_test() {
  let huge =
    bridged("print(pcall(tools.echo, {}))", lua.bounds(), fn(_) { Ok("1e400") })
  assert string.starts_with(huge, "false\techo: the result is not JSON")
  let broken =
    bridged("print(pcall(tools.echo, {}))", lua.bounds(), fn(_) { Ok("{") })
  assert string.starts_with(broken, "false\techo: the result is not JSON")
  // An integer beyond 64 bits reads as a float, as Lua reads its numeral.
  let big =
    bridged("print(math.type(tools.echo{}))", lua.bounds(), fn(_) {
      Ok("123456789012345678901234567890")
    })
  assert big == "float\n"
}

pub fn time_waiting_for_reads_is_not_counted_test() {
  let bounds = lua.bounds() |> lua.with_timeout(duration.milliseconds(200))
  let slow = fn(arguments) {
    process.sleep(150)
    Ok(arguments)
  }
  // Four reads of 150 ms each: 600 ms waiting, within a 200 ms limit.
  assert bridged("for i = 1, 4 do tools.echo{} end print('done')", bounds, slow)
    == "done\n"
  // The code's own time is still bounded.
  assert bridged("while true do end", bounds, slow) == "TimedOut"
}

// the json table ---------------------------------------------------------------

pub fn json_round_trips_test() {
  assert output(
      "for _, text in ipairs{'{\"a\":1,\"b\":[true,false,\"x\",2.5],\"c\":{\"d\":\"e\"}}', '[1,2,3]', '\"s\"', '7', 'null', 'true'} do
         print(json.encode(json.decode(text)) == text)
       end",
    )
    == "true\ntrue\ntrue\ntrue\ntrue\ntrue\n"
  // Object keys come out sorted, whatever order they went in.
  assert output("print(json.encode{zeta = 1, alpha = {2, 3}, mid = 'm'})")
    == "{\"alpha\":[2,3],\"mid\":\"m\",\"zeta\":1}\n"
}

pub fn json_nested_values_test() {
  assert output(
      "local v = json.decode('{\"rows\":[{\"id\":\"a\",\"tags\":[\"x\",\"y\"]},{\"id\":\"b\",\"tags\":[]}],\"meta\":{\"page\":1,\"of\":12}}')
       print(#v.rows, v.rows[1].tags[2], type(v.rows[2].tags), next(v.rows[2].tags), v.meta.of, math.type(v.meta.page))",
    )
    == "2\ty\ttable\tnil\t12\tinteger\n"
  // An empty table, array or object, is `{}`, as arguments to reads are.
  assert output("print(json.encode{}, json.encode(json.decode('[]')))")
    == "{}\t{}\n"
  assert output("print(json.encode{1, {2, {3, {}}}})") == "[1,[2,[3,{}]]]\n"
}

pub fn json_null_is_one_value_test() {
  assert output(
      "local v = json.decode('[null, {\"x\": null}]')
       print(v[1] == json.null, v[2].x == json.null, json.null == tools.null)
       print(json.encode{json.null, a = nil}, json.encode(nil), json.encode())",
    )
    == "true\ttrue\ttrue\n[null]\tnull\tnull\n"
}

pub fn json_errors_raise_a_lua_error_test() {
  assert output("print(pcall(json.decode, '{'))")
    == "false\tjson.decode: the text is not JSON that Lua can hold\n"
  assert output("print(pcall(json.decode, '1e400'))")
    == "false\tjson.decode: the text is not JSON that Lua can hold\n"
  assert output("print(pcall(json.decode, {}))")
    == "false\tjson.decode expects a string\n"
  assert output("print(pcall(json.encode, {[1] = 'a', [3] = 'c'}))")
    == "false\tjson.encode: the value is not JSON: a table with number keys that are not 1..n, an array with gaps\n"
  assert output("print(pcall(json.encode, {[1] = 'a', ['1'] = 'b', x = 1}))")
    == "false\tjson.encode: the value is not JSON: a table with one key both as a number and as a string\n"
  assert output("local t = {} t.self = t print(pcall(json.encode, t))")
    == "false\tjson.encode: the value is not JSON: a table that holds itself\n"
  assert output("print(pcall(json.encode, {s = '\\255'}))")
    == "false\tjson.encode: the value is not JSON: a string that is not UTF-8 text\n"
  assert output("print(pcall(json.encode, print))")
    == "false\tjson.encode: the value is not JSON: a function or other value JSON cannot hold\n"
  // Uncaught, it ends the evaluation as any Lua error does.
  assert output("json.decode('nope')")
    == "error: json.decode: the text is not JSON that Lua can hold"
}

/// One `json.encode` can repeat one string many times, so its result is
/// bounded as `string.rep`'s is.
pub fn json_encode_past_the_cap_is_refused_test() {
  assert bounded_output(
      "local s = string.rep('x', 1000000) return #json.encode{s, s, s, s}",
    )
    == "4000013\n"
  assert bounded_output(
      "local s = string.rep('x', 1000000) return #json.encode{s, s, s, s, s, s}",
    )
    == "error: json.encode would build a string of 6000019 bytes; one string holds at most 5000000 bytes"
}

/// JSON text from a read reaches Lua as a string when the read's output is
/// text, and `json.decode` reads it.
pub fn json_decodes_a_read_output_string_test() {
  let page = "{\"page\":1,\"rows\":[{\"id\":\"a\"},{\"id\":\"b\"}]}"
  let answer = fn(_) { Ok("\"" <> string.replace(page, "\"", "\\\"") <> "\"") }
  assert bridged(
      "local text = tools.echo{} local v = json.decode(text) print(type(text), #v.rows, v.rows[2].id)",
      lua.bounds(),
      answer,
    )
    == "string\t2\tb\n"
}

/// The conversion runs outside Lua: twelve decodes of a 2,000-row document,
/// about 220 KB each, and a pass over every row take a small part of a
/// one-second limit. A Lua parser over the same pages took most of ten.
pub fn json_decode_of_a_large_document_is_fast_test() {
  let rows =
    int.range(from: 2000, to: 0, with: [], run: fn(rows, i) { [i, ..rows] })
    |> list.map(fn(i) {
      let n = int.to_string(i)
      "{\"id\":\"INV-"
      <> n
      <> "\",\"amount\":"
      <> n
      <> ".25,\"requested_by\":\"user"
      <> int.to_string(i % 50)
      <> "\",\"approved_by\":\"user"
      <> int.to_string(i % 47)
      <> "\",\"tags\":[\"a\",\"b\"],\"note\":null}"
    })
  let document = "[" <> string.join(rows, ",") <> "]"
  let assert Ok(ws) =
    workspace.write(
      workspace.new(workspace.limits()),
      "ledger.json",
      bit_array.from_string(document),
    )
  let bounds = lua.bounds() |> lua.with_timeout(duration.seconds(1))
  let code =
    "local n = 0
     for page = 1, 12 do
       for _, row in ipairs(json.decode(fs.read('ledger.json'))) do
         if row.approved_by == row.requested_by then n = n + 1 end
       end
     end
     print(n)"
  let assert lua.Finished(output:, error: None, ..) =
    lua.evaluate(ws, code, bounds)
  assert output == <<"552\n":utf8>>
}
