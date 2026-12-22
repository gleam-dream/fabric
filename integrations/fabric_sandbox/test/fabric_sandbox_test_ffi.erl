%% Test helpers that look at processes the evaluator leaves behind.
-module(fabric_sandbox_test_ffi).
-export([evaluators/0, stall/1, watched_by_a_dead_caller/0]).

%% The processes running an evaluation: each keeps its workspace in its
%% process dictionary under this key.
evaluators() ->
    [P || P <- erlang:processes(),
          case erlang:process_info(P, dictionary) of
              {dictionary, D} -> lists:keymember(fabric_sandbox_workspace, 1, D);
              undefined -> false
          end].

%% Suspends the process registered under Name, then kills it after half a
%% second, so that a request sent meanwhile ends with its monitor.
stall(Name) ->
    Pid = whereis(Name),
    erlang:suspend_process(Pid),
    spawn(fun() -> timer:sleep(500), exit(Pid, kill) end),
    nil.

%% Starts an evaluator-like process that sets up the watchdog for a caller
%% already gone, and reports whether the watchdog killed it within a second.
watched_by_a_dead_caller() ->
    Caller = spawn(fun() -> ok end),
    Gone = erlang:monitor(process, Caller),
    receive {'DOWN', Gone, process, Caller, _} -> ok end,
    Evaluator = spawn(fun() ->
        fabric_sandbox_ffi:watch(Caller),
        receive after infinity -> ok end
    end),
    Down = erlang:monitor(process, Evaluator),
    receive
        {'DOWN', Down, process, Evaluator, killed} -> {ok, nil}
    after 1000 ->
        exit(Evaluator, kill),
        {error, nil}
    end.
