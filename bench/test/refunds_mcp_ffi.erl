%% Drives the refund desk's MCP server (fabric_bench/refunds/mcp) as a
%% child process over stdio, started the way dev/bench-claude-code starts it.
-module(refunds_mcp_ffi).
-export([start/1, send/2, receive_line/2, close/1]).

start(Arguments) ->
    Erl = os:find_executable("erl"),
    Ebin = filelib:wildcard("build/dev/erlang/*/ebin"),
    open_port(
        {spawn_executable, Erl},
        [
            {args,
                ["-pa" | Ebin] ++
                    ["-noinput", "-eval", "fabric_bench@refunds@mcp:main()", "-extra" | Arguments]},
            {line, 1048576},
            binary,
            use_stdio,
            exit_status
        ]
    ).

send(Port, Bytes) ->
    port_command(Port, Bytes),
    nil.

receive_line(Port, Timeout) ->
    receive
        {Port, {data, {eol, Line}}} -> {ok, Line}
    after Timeout -> {error, nil}
    end.

close(Port) ->
    try port_close(Port) of
        _ -> nil
    catch
        error:badarg -> nil
    end.
