%% Test helpers that look at processes the evaluator leaves behind.
-module(fabric_sandbox_test_ffi).
-export([evaluators/0]).

%% The processes running an evaluation: each keeps its workspace in its
%% process dictionary under this key.
evaluators() ->
    [P || P <- erlang:processes(),
          case erlang:process_info(P, dictionary) of
              {dictionary, D} -> lists:keymember(fabric_sandbox_workspace, 1, D);
              undefined -> false
          end].
