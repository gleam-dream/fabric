%% Runs one Lua chunk with Luerl in its own process. The only reach outside
%% the Lua state is the `fs` table, whose functions call the Gleam workspace
%% operations given in `Files`, and `print`, which this module captures.
%% Everything else (bounds, paths, limits, the result text) is Gleam's.
-module(fabric_sandbox_ffi).
-export([evaluate/6, lossy_text/1]).
%% Exported for its test only.
-export([watch/1]).

-define(WORKSPACE, fabric_sandbox_workspace).
-define(OUTPUT, fabric_sandbox_output).

%% evaluate(Code, Workspace, Files, Prelude, TimeoutMs, {HeapBytes, OutputCap})
%%   -> {finished, Workspace, Output, OutputBytes, none | {some, Message}}
%%    | timed_out | heap_exceeded | {failed, Reason}
evaluate(Code, Workspace, Files, Prelude, TimeoutMs, {HeapBytes, OutputCap}) ->
    Parent = self(),
    Ref = make_ref(),
    Words = max(1, HeapBytes div erlang:system_info(wordsize)),
    Heap = #{size => Words, kill => true, error_logger => false,
             include_shared_binaries => true},
    {Pid, Monitor} = spawn_opt(
        fun() ->
            watch(Parent),
            Parent ! {Ref, run(Code, Workspace, Files, Prelude, OutputCap)}
        end,
        [monitor, {max_heap_size, Heap}]),
    receive
        {Ref, Result} ->
            erlang:demonitor(Monitor, [flush]),
            Result;
        {'DOWN', Monitor, process, Pid, killed} ->
            heap_exceeded;
        {'DOWN', Monitor, process, Pid, Reason} ->
            {failed, describe(Reason)}
    after TimeoutMs ->
        exit(Pid, kill),
        erlang:demonitor(Monitor, [flush]),
        receive {Ref, _} -> ok after 0 -> ok end,
        timed_out
    end.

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

run(Code, Workspace, Files, Prelude, OutputCap) ->
    put(?WORKSPACE, Workspace),
    put(?OUTPUT, {[], 0, OutputCap}),
    try
        St0 = luerl_sandbox:init(),
        St1 = bind(St0, Files),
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
        Class:Reason -> {failed, describe({Class, Reason})}
    end.

bind(St0, {files, Read, Write, Delete, List, Exists, TreeRead, TreeList}) ->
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
