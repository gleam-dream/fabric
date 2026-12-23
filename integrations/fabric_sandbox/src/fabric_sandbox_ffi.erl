%% Runs one Lua chunk with Luerl in its own process. The only reach outside
%% the Lua state is the `fs` table, whose functions call the Gleam workspace
%% operations given in `Files`, the `tools` table, whose functions call the
%% run's reads through `Files` too, and `print`, which this module captures.
%% The `json` table converts between JSON text and Lua values here, natively,
%% by the same rules the `tools` table's arguments and outputs follow.
%% Everything else (bounds, paths, limits, the result text) is Gleam's.
-module(fabric_sandbox_ffi).
-export([evaluate/6, lossy_text/1, tell/2]).
%% Exported for its test only.
-export([watch/1]).

-define(WORKSPACE, fabric_sandbox_workspace).
-define(OUTPUT, fabric_sandbox_output).
-define(TREES, fabric_sandbox_trees).

%% evaluate(Code, Workspace, Files, Prelude, TimeoutMs, {HeapBytes, OutputCap, StringCap})
%%   -> {finished, Workspace, Output, OutputBytes, none | {some, Message}}
%%    | timed_out | heap_exceeded | {failed, Reason}
%%
%% TimeoutMs bounds the time the code runs: the clock stops while the code
%% waits for the run's reads (`tools`), which tell the caller `waiting` and
%% `running` around the wait.
evaluate(Code, Workspace, Files, Prelude, TimeoutMs, {HeapBytes, OutputCap, StringCap}) ->
    Parent = self(),
    Ref = make_ref(),
    Words = max(1, HeapBytes div erlang:system_info(wordsize)),
    Heap = #{size => Words, kill => true, error_logger => false,
             include_shared_binaries => true},
    {Pid, Monitor} = spawn_opt(
        fun() ->
            watch(Parent),
            Parent ! {Ref, {result, run(Code, Workspace, Files, Prelude, {OutputCap, StringCap}, {Parent, Ref})}}
        end,
        [monitor, {max_heap_size, Heap}]),
    running(Pid, Monitor, Ref, TimeoutMs).

%% The code runs, with Left ms of its time left.
running(Pid, Monitor, Ref, Left) ->
    Since = erlang:monotonic_time(millisecond),
    receive
        {Ref, {result, Result}} ->
            erlang:demonitor(Monitor, [flush]),
            Result;
        {Ref, waiting} ->
            case Left - (erlang:monotonic_time(millisecond) - Since) of
                Rest when Rest > 0 -> waiting(Pid, Monitor, Ref, Rest);
                _ -> time_out(Pid, Monitor, Ref)
            end;
        {Ref, running} ->
            running(Pid, Monitor, Ref, Left - (erlang:monotonic_time(millisecond) - Since));
        {'DOWN', Monitor, process, Pid, Reason} ->
            down(Reason)
    after max(0, Left) ->
        time_out(Pid, Monitor, Ref)
    end.

%% The code waits for the run's reads: its clock is stopped. Fabric's own
%% tool timeout still bounds the whole call.
waiting(Pid, Monitor, Ref, Left) ->
    receive
        {Ref, running} -> running(Pid, Monitor, Ref, Left);
        {Ref, {result, Result}} ->
            erlang:demonitor(Monitor, [flush]),
            Result;
        {'DOWN', Monitor, process, Pid, Reason} -> down(Reason)
    end.

down(killed) -> heap_exceeded;
down(Reason) -> {failed, crash(exit, Reason, [])}.

time_out(Pid, Monitor, Ref) ->
    exit(Pid, kill),
    erlang:demonitor(Monitor, [flush]),
    receive {Ref, {result, _}} -> ok after 0 -> ok end,
    timed_out.

%% Runs Wait, a wait for the run's reads, with the caller's clock stopped.
paused({Parent, Ref}, Wait) ->
    Parent ! {Ref, waiting},
    try Wait() after Parent ! {Ref, running} end.

%% The caller's receive enforces the time bound only while the caller lives.
%% Fabric kills a tool's task on cancellation or on its own tool timeout, so
%% the evaluator starts a watchdog that kills it when the caller goes down,
%% and ends when the evaluator does. The evaluator starts it before running
%% anything, so a caller that is already gone is noticed too (a monitor of a
%% dead process reports it down at once).
watch(Caller) ->
    Evaluator = self(),
    spawn(fun() ->
        CallerDown = erlang:monitor(process, Caller),
        EvaluatorDown = erlang:monitor(process, Evaluator),
        receive
            {'DOWN', CallerDown, process, _, _} -> exit(Evaluator, kill);
            {'DOWN', EvaluatorDown, process, _, _} -> ok
        end
    end).

run(Code, Workspace, Files, Prelude, {OutputCap, StringCap}, Clock) ->
    put(?WORKSPACE, Workspace),
    put(?OUTPUT, {[], 0, OutputCap}),
    try
        St0 = luerl_sandbox:init(),
        St1 = bind(St0, Files, StringCap, Clock),
        {ok, _, St2} = luerl:do(Prelude, St1),
        Error = case luerl:do(Code, St2) of
            {ok, Returned, St3} ->
                emit_values(Returned, St3),
                none;
            {lua_error, E, _} ->
                {some, lua_message(E)};
            {error, Errors, _} ->
                {some, compile_message(Errors)}
        end,
        {Chunks, Total, _} = get(?OUTPUT),
        {finished, get(?WORKSPACE), iolist_to_binary(lists:reverse(Chunks)), Total, Error}
    catch
        Class:Reason:Stack -> {failed, crash(Class, Reason, Stack)}
    end.

bind(St0, {files, Read, Write, Delete, List, Exists, Tree, TreeRead, TreeList, Names, Call0}, StringCap, Clock) ->
    Call = fun(Calls) -> paused(Clock, fun() -> Call0(Calls) end) end,
    Cached = fun(T) -> tree(Tree, T) end,
    St1 = bind_files(St0, {Read, Write, Delete, List, Exists,
                           fun(T, P) -> with_tree(Cached(T), fun(W) -> TreeRead(W, P) end) end,
                           fun(T, P) -> with_tree(Cached(T), fun(W) -> {ok, TreeList(W, P)} end) end}),
    {Null, St2} = bind_json(St1, StringCap),
    bind_tools(St2, Names, Call, Null).

%% Another tree, fetched once per evaluation.
tree(Tree, T) ->
    Trees = case get(?TREES) of undefined -> #{}; Found -> Found end,
    case Trees of
        #{T := W} -> {ok, W};
        _ ->
            case Tree(T) of
                {ok, W} -> put(?TREES, Trees#{T => W}), {ok, W};
                Error -> Error
            end
    end.

with_tree({ok, W}, Then) -> Then(W);
with_tree(Error, _) -> Error.

bind_files(St0, {Read, Write, Delete, List, Exists, TreeRead, TreeList}) ->
    Print = fun(Args, St) -> {Line, St1} = line(Args, St), emit([Line, $\n]), {[], St1} end,
    Functions = [
        {<<"read">>, fun([P | _], St) when is_binary(P) ->
                             case Read(get(?WORKSPACE), P) of
                                 {ok, Bytes} -> {[Bytes], St};
                                 {error, Message} -> raise(Message, St)
                             end;
                        (_, St) -> raise(<<"fs.read expects a path">>, St)
                     end},
        {<<"write">>, fun([P, C | _], St) when is_binary(P) ->
                              case text(C, St) of
                                  {ok, Bytes, St1} -> update(Write(get(?WORKSPACE), P, Bytes), St1);
                                  error -> raise(<<"fs.write expects a path and a string">>, St)
                              end;
                         (_, St) -> raise(<<"fs.write expects a path and a string">>, St)
                      end},
        {<<"delete">>, fun([P | _], St) when is_binary(P) -> update(Delete(get(?WORKSPACE), P), St);
                          (_, St) -> raise(<<"fs.delete expects a path">>, St)
                       end},
        {<<"list">>, fun([P | _], St) when is_binary(P) -> paths(List(get(?WORKSPACE), P), St);
                        ([nil | _], St) -> paths(List(get(?WORKSPACE), <<>>), St);
                        ([], St) -> paths(List(get(?WORKSPACE), <<>>), St);
                        (_, St) -> raise(<<"fs.list expects an optional prefix">>, St)
                     end},
        {<<"exists">>, fun([P | _], St) when is_binary(P) -> {[Exists(get(?WORKSPACE), P)], St};
                          (_, St) -> raise(<<"fs.exists expects a path">>, St)
                       end},
        {<<"read_tree">>, fun([T, P | _], St) when is_binary(T), is_binary(P) ->
                                  case TreeRead(T, P) of
                                      {ok, Bytes} -> {[Bytes], St};
                                      {error, Message} -> raise(Message, St)
                                  end;
                             (_, St) -> raise(<<"fs.read_tree expects a tree id and a path">>, St)
                          end},
        {<<"list_tree">>, fun([T, P | _], St) when is_binary(T), is_binary(P) -> tree_paths(TreeList(T, P), St);
                             ([T, nil | _], St) when is_binary(T) -> tree_paths(TreeList(T, <<>>), St);
                             ([T], St) when is_binary(T) -> tree_paths(TreeList(T, <<>>), St);
                             (_, St) -> raise(<<"fs.list_tree expects a tree id and an optional prefix">>, St)
                          end}
    ],
    {ok, St1} = luerl:set_table_keys_dec([<<"print">>], Print, St0),
    {ok, St2} = luerl:set_table_keys_dec([<<"eprint">>], Print, St1),
    {ok, St3} = luerl:set_table_keys_dec([<<"fs">>], [], St2),
    lists:foldl(fun({Name, Fun}, St) ->
                        {ok, Next} = luerl:set_table_keys_dec([<<"fs">>, Name], Fun, St),
                        Next
                end, St3, Functions).

%% The `json` table, bound in every evaluation: `json.decode(text)` reads
%% JSON text as Lua values and `json.encode(value)` writes a Lua value as
%% JSON text, by the rules of `to_lua` and `to_json`, and `json.null` is the
%% one value JSON null reads as, the same value as `tools.null`. A text that
%% is not JSON Lua can hold, a value that is not JSON, or an encoding longer
%% than StringCap bytes raises a Lua error naming the reason. Returns the null
%% value, for the `tools` table.
bind_json(St0, StringCap) ->
    {Null, St1} = luerl:encode({userdata, json_null}, St0),
    Decode = fun([Text | _], St) when is_binary(Text) ->
                     case from_json(Text) of
                         {ok, Term} ->
                             {Value, Next} = to_lua(Term, Null, St),
                             {[Value], Next};
                         error ->
                             raise(<<"json.decode: the text is not JSON that Lua can hold">>, St)
                     end;
                (_, St) -> raise(<<"json.decode expects a string">>, St)
             end,
    Encode = fun(Args, St) ->
                     Value = case Args of [] -> nil; [V | _] -> V end,
                     case decode_value(Value, St) of
                         {ok, Decoded} ->
                             case encode_json(Decoded) of
                                 {ok, Json} ->
                                     case iolist_size(Json) of
                                         Size when Size > StringCap ->
                                             raise(iolist_to_binary(
                                                     io_lib:format("json.encode would build a string of ~b bytes; one string holds at most ~b bytes",
                                                                   [Size, StringCap])), St);
                                         _ -> {[iolist_to_binary(Json)], St}
                                     end;
                                 {error, Why} ->
                                     raise(<<"json.encode: the value is not JSON: ", Why/binary>>, St)
                             end;
                         error ->
                             raise(<<"json.encode: the value is not JSON: a table that holds itself">>, St)
                     end
             end,
    {Json, St2} = luerl:encode([], St1),
    {ok, St3} = luerl:set_table_keys([<<"json">>], Json, St2),
    {ok, St4} = luerl:set_table_keys([<<"json">>, <<"null">>], Null, St3),
    St5 = lists:foldl(fun({Name, Fun}, St) ->
                              {F, StF} = luerl:encode(Fun, St),
                              {ok, Next} = luerl:set_table_keys([<<"json">>, Name], F, StF),
                              Next
                      end, St4, [{<<"decode">>, Decode}, {<<"encode">>, Encode}]),
    {Null, St5}.

%% The `tools` table: one function per read code may call, `tools.all` for
%% a batch, and `tools.null`, the one value JSON null reads as (`json.null`).
%% `Call` takes a list of {Name, ArgumentsJson} and returns, in order,
%% {ok, OutputJson} or {error, Message}. A value that cannot go to or come
%% from JSON raises a Lua error that names the read.
bind_tools(St0, Names, Call, Null) ->
    {Tools, St2} = luerl:encode([], St0),
    {ok, St3} = luerl:set_table_keys([<<"tools">>], Tools, St2),
    {ok, St4} = luerl:set_table_keys([<<"tools">>, <<"null">>], Null, St3),
    One = fun(Name) ->
                  fun(Args, St) ->
                          Arguments = case Args of [] -> nil; [A | _] -> A end,
                          case decode(Name, Arguments, St) of
                              {ok, Decoded} ->
                                  [Result] = calls_decoded([{Name, Decoded}], Call),
                                  answer(Result, Null, St);
                              {error, Message} -> raise(Message, St)
                          end
                  end
          end,
    All = fun([Batch | _], St) ->
                  case decode(<<"tools.all">>, Batch, St) of
                      {ok, Items} when is_list(Items) ->
                          case sequence(Items) of
                              {ok, Values} ->
                                  Results = calls_decoded([item(V) || V <- Values], Call),
                                  answers(Results, Null, St, []);
                              error ->
                                  raise(<<"tools.all expects a sequence {{name, args}, ...} with no gaps">>, St)
                          end;
                      {ok, _} -> raise(<<"tools.all expects a list of {name, arguments}">>, St);
                      {error, Message} -> raise(Message, St)
                  end;
             (_, St) -> raise(<<"tools.all expects a list of {name, arguments}">>, St)
          end,
    St5 = lists:foldl(fun(Name, St) ->
                              {Fun, StF} = luerl:encode(One(Name), St),
                              {ok, Next} = luerl:set_table_keys([<<"tools">>, Name], Fun, StF),
                              Next
                      end, St4, Names),
    {AllFun, St6} = luerl:encode(All, St5),
    {ok, St7} = luerl:set_table_keys([<<"tools">>, <<"all">>], AllFun, St6),
    St7.

%% A Lua value as an Erlang term; a table that holds itself has none.
decode(Name, Value, St) ->
    case decode_value(Value, St) of
        {ok, Term} -> {ok, Term};
        error -> {error, <<(label(Name))/binary, ": the arguments are not JSON: a table that holds itself">>}
    end.

decode_value(Value, St) ->
    try {ok, luerl:decode(Value, St)} catch error:_ -> error end.

label(Name) when is_binary(Name) -> Name;
label(_) -> <<"a tool call">>.

%% The values of a decoded table whose keys are exactly 1..n, in order.
sequence(Items) ->
    Keys = [index(K) || {K, _} <- Items],
    case lists:sort(Keys) == lists:seq(1, length(Items)) of
        true ->
            Sorted = lists:sort(fun({A, _}, {B, _}) -> index(A) =< index(B) end, Items),
            {ok, [V || {_, V} <- Sorted]};
        false -> error
    end.

%% One {name, arguments} item of a `tools.all` batch, decoded.
item(Item) when is_list(Item) ->
    Name = proplists:get_value(1, Item, proplists:get_value(1.0, Item)),
    Args = proplists:get_value(2, Item, proplists:get_value(2.0, Item, nil)),
    {Name, Args};
item(_) -> {invalid, nil}.

%% Each {Name, DecodedArguments} as JSON, then one call of the run for all
%% of them, with the code's clock stopped while it waits; an item whose
%% arguments are not JSON fails without a call. Each result is
%% {Name, Result}.
calls_decoded(Pairs, Call) ->
    Encoded = [encode_item(Name, Args) || {Name, Args} <- Pairs],
    Valid = [{N, J} || {ok, N, J} <- Encoded],
    Results = case Valid of [] -> []; _ -> Call(Valid) end,
    merge(Encoded, Results).

merge([], _) -> [];
merge([{ok, Name, _} | Rest], [Result | Results]) -> [{Name, Result} | merge(Rest, Results)];
merge([{error, Message} | Rest], Results) -> [{invalid, {error, Message}} | merge(Rest, Results)].

encode_item(Name, nil) when is_binary(Name) -> {ok, Name, <<"{}">>};
encode_item(Name, Args) when is_binary(Name) ->
    case encode_json(Args) of
        {ok, Json} -> {ok, Name, iolist_to_binary(Json)};
        {error, Why} -> {error, <<Name/binary, ": the arguments are not JSON: ", Why/binary>>}
    end;
encode_item(_, _) -> {error, <<"a tool call names no tool">>}.

%% A decoded Lua value as JSON iodata, object keys in sorted order, or why
%% it is not JSON.
encode_json(Value) ->
    try {ok, json:encode(to_json(Value), fun sorted/2)}
    catch
        throw:{not_json, Why} -> {error, Why};
        error:_ -> {error, <<"a string that is not UTF-8 text">>}
    end.

sorted(Map, Encode) when is_map(Map) ->
    json:encode_key_value_list(lists:keysort(1, maps:to_list(Map)), Encode);
sorted(Value, Encode) -> json:encode_value(Value, Encode).

answers([], _, St, Acc) ->
    {Table, St1} = alloc_list(lists:reverse(Acc), St),
    {[Table], St1};
answers([Result | Rest], Null, St, Acc) ->
    case answer(Result, Null, St) of
        {[Value], St1} -> answers(Rest, Null, St1, [Value | Acc])
    end.

answer({Name, {ok, Json}}, Null, St) ->
    case from_json(Json) of
        {ok, Term} ->
            {Value, St1} = to_lua(Term, Null, St),
            {[Value], St1};
        error ->
            raise(<<(label(Name))/binary, ": the result is not JSON that Lua can hold">>, St)
    end;
answer({_, {error, Message}}, _, St) -> raise(Message, St).

%% JSON text as a term. An integer beyond 64 bits reads as a float, as Lua
%% reads such a numeral; a number beyond any float has no term.
from_json(Json) ->
    Integer = fun(Digits) ->
                      I = binary_to_integer(Digits),
                      case I >= -16#8000000000000000 andalso I =< 16#7FFFFFFFFFFFFFFF of
                          true -> I;
                          false -> float(I)
                      end
              end,
    try
        {Term, ok, <<>>} = json:decode(Json, ok, #{integer => Integer}),
        {ok, Term}
    catch _:_ -> error
    end.

%% A decoded Lua value as a JSON term: a table with keys 1..n is an array,
%% an empty table an object `{}`, a table with string keys an object, nil
%% and tools.null are null. A table with only number keys that are not
%% 1..n (an array with gaps), or one key twice as a number and a string,
%% is refused.
to_json(nil) -> null;
to_json({userdata, json_null}) -> null;
to_json(true) -> true;
to_json(false) -> false;
to_json(B) when is_binary(B) -> B;
to_json(N) when is_integer(N) -> N;
to_json(F) when is_float(F) ->
    case F == F andalso abs(F) =< 1.7976931348623157e308 of
        true -> F;
        false -> throw({not_json, <<"a number that is not finite">>})
    end;
to_json([]) -> #{};
to_json(Table) when is_list(Table) ->
    case sequence(Table) of
        {ok, Values} -> [to_json(V) || V <- Values];
        error ->
            case lists:all(fun({K, _}) -> is_number(K) end, Table) of
                true -> throw({not_json, <<"a table with number keys that are not 1..n, an array with gaps">>});
                false -> object(Table)
            end
    end;
to_json(_) -> throw({not_json, <<"a function or other value JSON cannot hold">>}).

object(Table) ->
    Entries = [{key(K), to_json(V)} || {K, V} <- Table],
    Map = maps:from_list(Entries),
    case map_size(Map) == length(Entries) of
        true -> Map;
        false -> throw({not_json, <<"a table with one key both as a number and as a string">>})
    end.

index(K) when is_integer(K) -> K;
index(K) when is_float(K), K == trunc(K) -> trunc(K);
index(_) -> 0.

key(K) when is_binary(K) -> K;
key(K) when is_integer(K) -> integer_to_binary(K);
key(K) when is_float(K), K == trunc(K) -> integer_to_binary(trunc(K));
key(K) when is_float(K) -> float_to_binary(K, [short]);
key(_) -> throw({not_json, <<"a table key that is not a string or a number">>}).

%% A JSON term as a Lua value: an object a table, an array a sequence from
%% 1, null the one `json.null` (also `tools.null`).
to_lua(null, Null, St) -> {Null, St};
to_lua(B, _, St) when is_binary(B); is_number(B); is_boolean(B) -> {B, St};
to_lua(Map, Null, St) when is_map(Map) ->
    {Entries, St1} = lists:mapfoldl(fun({K, V}, S) ->
                                            {LV, S1} = to_lua(V, Null, S),
                                            {{K, LV}, S1}
                                    end, St, maps:to_list(Map)),
    luerl_heap:alloc_table(Entries, St1);
to_lua(List, Null, St) when is_list(List) ->
    {Values, St1} = lists:mapfoldl(fun(V, S) -> to_lua(V, Null, S) end, St, List),
    alloc_list(Values, St1).

alloc_list(Values, St) ->
    {Entries, _} = lists:mapfoldl(fun(V, I) -> {{I, V}, I + 1} end, 1, Values),
    luerl_heap:alloc_table(Entries, St).

update({ok, Workspace}, St) -> put(?WORKSPACE, Workspace), {[true], St};
update({error, Message}, St) -> raise(Message, St).

tree_paths({ok, Paths}, St) -> paths(Paths, St);
tree_paths({error, Message}, St) -> raise(Message, St).

paths(Paths, St) ->
    {Table, St1} = luerl:encode(Paths, St),
    {[Table], St1}.

%% A string, or a number written as Lua's tostring writes it.
text(B, St) when is_binary(B) -> {ok, B, St};
text(N, St) when is_number(N) -> {S, St1} = luerl_lib:tostring(N, St), {ok, S, St1};
text(_, _) -> error.

raise(Message, St) -> luerl_lib:lua_error({error_message, Message}, St).

line(Args, St0) ->
    {Texts, St1} = lists:mapfoldl(fun(A, St) -> luerl_lib:tostring(A, St) end, St0, Args),
    {lists:join(<<"\t">>, Texts), St1}.

emit_values([], _) -> ok;
emit_values(Values, St) -> {Line, _} = line(Values, St), emit([Line, $\n]).

%% Keeps at most OutputCap bytes and counts them all. A line can name one
%% large string many times (`print(s, s, s)`), so only the kept prefix is
%% ever built into a binary.
emit(IoData) ->
    Size = iolist_size(IoData),
    {Chunks, Total, Cap} = get(?OUTPUT),
    Kept = Cap - min(Cap, Total),
    {Prefix, _} = prefix(IoData, min(Kept, Size)),
    put(?OUTPUT, {[iolist_to_binary(Prefix) | Chunks], Total + Size, Cap}).

%% The first N bytes of IoData, as iodata, and how many are still wanted.
prefix(_, 0) -> {[], 0};
prefix(Byte, N) when is_integer(Byte) -> {Byte, N - 1};
prefix(Bin, N) when is_binary(Bin) ->
    Take = min(N, byte_size(Bin)),
    {binary:part(Bin, 0, Take), N - Take};
prefix([], N) -> {[], N};
prefix([Head | Tail], N) ->
    {First, Left} = prefix(Head, N),
    {Rest, Remaining} = prefix(Tail, Left),
    {[First | Rest], Remaining}.

lua_message(E) ->
    try luerl_lib:format_error(E) catch _:_ -> describe(E) end.

compile_message([{Line, Module, E} | _]) ->
    iolist_to_binary(io_lib:format("line ~w: ~ts", [Line, Module:format_error(E)]));
compile_message([{Module, E} | _]) ->
    iolist_to_binary(Module:format_error(E));
compile_message(Errors) ->
    describe(Errors).

%% A crash of the evaluator or of what the code reached, as its class and
%% kind and never its terms: the text goes into the tool result, which the
%% run records, and a term can hold a credential or another run's data. The
%% raw crash goes only to the logger, as a debug event in the domain
%% [fabric_sandbox, crash]. Fabric's own tasks follow the same rule.
crash(Class, Reason, Stack) ->
    logger:debug(#{fabric_sandbox => crash, class => Class, reason => Reason,
                   stacktrace => Stack},
                 #{domain => [fabric_sandbox, crash]}),
    iolist_to_binary([atom_to_binary(Class), <<": ">>, crash_kind(Reason)]).

crash_kind(#{gleam_error := Kind}) when is_atom(Kind) -> [<<"gleam ">>, known_kind(Kind)];
crash_kind(Reason) when is_atom(Reason) -> known_kind(Reason);
crash_kind(Reason) when is_tuple(Reason), is_atom(element(1, Reason)) -> known_kind(element(1, Reason));
crash_kind(_) -> <<"unrecognized reason">>.

%% An atom can be made from data, so only a known kind is named.
known_kind(Kind) ->
    Known = [badmatch, case_clause, function_clause, if_clause, try_clause,
             badarg, badarith, badarity, badfun, badkey, badmap, badrecord,
             undef, noproc, nocatch, system_limit, timeout, shutdown, killed,
             normal, noconnection, let_assert, assert, panic, todo],
    case lists:member(Kind, Known) of
        true -> atom_to_binary(Kind);
        false -> <<"exception">>
    end.

%% A term of the Lua code itself, an error value or a compile error.
describe(Term) -> iolist_to_binary(io_lib:format("~0tp", [Term])).

%% UTF-8 text from bytes: each invalid or truncated sequence becomes U+FFFD.
lossy_text(Bytes) -> lossy(Bytes, []).

lossy(<<>>, Acc) -> iolist_to_binary(lists:reverse(Acc));
lossy(Bytes, Acc) ->
    case unicode:characters_to_binary(Bytes) of
        Valid when is_binary(Valid) -> iolist_to_binary(lists:reverse([Valid | Acc]));
        {error, Valid, <<_, Rest/binary>>} -> lossy(Rest, [<<"\x{FFFD}"/utf8>>, Valid | Acc]);
        {incomplete, Valid, _} -> iolist_to_binary(lists:reverse([<<"\x{FFFD}"/utf8>>, Valid | Acc]))
    end.

%% tell(Name, Message) -> nil
%%
%% Sends Message as gleam_erlang sends to the named subject Name, when a
%% process is registered under Name; with none, it sends nothing. The lookup
%% and the send are one step, so a name that disappears in between is not a
%% crash, as it is for gleam_erlang's send to a named subject.
tell(Name, Message) ->
    case erlang:whereis(Name) of
        undefined -> nil;
        Pid ->
            Pid ! {Name, Message},
            nil
    end.
