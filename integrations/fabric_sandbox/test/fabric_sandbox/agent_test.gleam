//// One agent run end to end: the model writes a file with `lua`, reads it
//// back and computes over it in a second call, then answers with what it
//// printed. The agent comes from the README's compiled example.

import fabric
import fabric/run
import fabric_sandbox
import fabric_sandbox/readme_example
import fabric_sandbox/support
import gleam/option.{None}
import gleam/string
import gleam/time/duration

pub fn an_agent_writes_reads_and_computes_test() {
  let sandbox = readme_example.start()
  let runs = support.store()
  let model =
    support.scripted([
      "fs.write('data/sales.csv', 'region,amount\\nnorth,120\\nsouth,80\\nnorth,45\\n')",
      "local totals = {}
       for region, amount in fs.read('data/sales.csv'):gmatch('(%a+),(%d+)') do
         totals[region] = (totals[region] or 0) + math.tointeger(tonumber(amount))
       end
       print('north', totals.north)
       print('south', totals.south)",
    ])
  let assert Ok(analyst) = readme_example.analyst(sandbox, model)
  let id = run.new_id()
  let assert Ok(handle) =
    fabric.start(
      runs,
      analyst,
      id:,
      context: Nil,
      prompt: "Total the sales by region.",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed(answer))) =
    fabric.await(handle, within: duration.seconds(30))
  let answer = support.text(answer)
  let assert [north, south, tree_line] = string.split(answer, "\n")
  assert north == "north\t165"
  assert south == "south\t80"
  // Reading changed nothing: the tree is the one the write produced, and
  // the application reads it back by its id.
  let assert Ok(tree) = fabric_sandbox.result_tree(tree_line)
  let assert Ok(files) = fabric_sandbox.tree(sandbox, tree)
  assert files
    == [
      #("data/sales.csv", <<"region,amount\nnorth,120\nsouth,80\nnorth,45\n">>),
    ]
}
