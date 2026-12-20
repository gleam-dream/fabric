//// A computer-use tool that returns what the screen shows after it acts.
//// The tool keeps its typed input and output, and attaches the screenshot
//// beside the output with `tool.bind_with_media`: the model receives the
//// output's JSON and, inside the same tool result, the image.
////
//// The screen is the application's port. A VNC client such as waldo
//// supplies it: click, wait until the screen is still, take a screenshot,
//// shrink it, encode it as PNG. Fabric depends on none of that.
////
//// Screenshots are large. Shrink them before returning them, and size two
//// bounds together. The view counts each image as 1,600 tokens and elides
//// old results, media and all, once the window fills (`agent.with_view`).
//// LLM Wire refuses a request over its byte bound, and that ends the run. So
//// with a real model, give `fabric/llm.model` a configuration whose
//// request bound holds every screenshot the window can: a window of 32,000
//// tokens keeps at most 20 screenshots, about 4 MB of base64 at 200 KB a
//// PNG (`llm_wire.with_limit(config, limit.RequestBytes, 8_000_000)`).

import fabric
import fabric/agent
import fabric/media
import fabric/model
import fabric/policy
import fabric/run
import fabric/store
import fabric/tool
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/time/duration.{type Duration}
import json/blueprint/codec.{type Codec}

/// The screen the tools act on: the application's port to its VNC client.
pub type Screen {
  Screen(
    click: fn(Int, Int) -> Result(Nil, String),
    /// Returns once the screen has not changed for `quiet`.
    wait_until_still: fn(Duration) -> Result(Nil, String),
    /// The screen, shrunk to fit the model and encoded as PNG.
    screenshot_png: fn() -> Result(BitArray, String),
  )
}

pub type Click {
  Click(x: Int, y: Int)
}

/// What a click did. `screenshot` names why no screenshot came back: the
/// click happened, so a failed screenshot is reported, not an error, and
/// the model does not click again.
pub type Clicked {
  Clicked(x: Int, y: Int, screenshot: Option(String))
}

/// Clicks, waits until the screen is still, and returns the screenshot.
pub fn click() -> tool.Tool(Screen) {
  tool.define(
    "click",
    "Clicks at (x, y) and shows the screen once it is still.",
    click_codec(),
    clicked_codec(),
  )
  |> tool.bind_with_media(
    fn(screen: Screen, _call, input: Click) {
      use Nil <- result.try(screen.click(input.x, input.y))
      let shot = {
        use Nil <- result.try(
          screen.wait_until_still(duration.milliseconds(300)),
        )
        screen.screenshot_png()
      }
      case shot {
        Ok(png) -> Ok(#(Clicked(input.x, input.y, None), [media.png(png)]))
        Error(reason) -> Ok(#(Clicked(input.x, input.y, Some(reason)), []))
      }
    },
    tool.Explain,
  )
}

/// The view's window: room for 20 screenshots, so the request bound above
/// holds them.
const window_tokens = 32_000

/// What the run left: each action's result and the media kinds it kept.
pub type Seen {
  Seen(results: List(#(String, List(String))), answer: String)
}

/// Runs an agent that clicks once against `screen` and answers with what
/// came back to it.
pub fn click_and_look(screen: Screen) -> Seen {
  let assert Ok(operator) =
    agent.build(fn() {
      agent.new("operator", clicking(), [click()], policy.always_allow())
      // A view lets Fabric elide old screenshots, media and all, when the
      // window fills.
      |> agent.with_view(window_tokens)
    })
  let runs = store.in_memory(process.new_name("usage-screen"))
  let assert Ok(Nil) = store.start(runs)
  let assert Ok(handle) =
    fabric.start(
      runs,
      operator,
      id: run.new_id(),
      context: screen,
      prompt: "Press OK.",
      correlation: None,
    )
  let assert Ok(run.Finished(run.Completed(answer))) =
    fabric.await(handle, within: duration.seconds(5))
  let assert Ok(snapshot) = fabric.snapshot(handle)
  let assert Ok(Nil) = store.stop(runs)
  Seen(
    results: list.filter_map(snapshot.actions, fn(action) {
      case action.state {
        run.Succeeded(content, items) ->
          Ok(#(content, list.map(items, media.mime_type)))
        _ -> Error(Nil)
      }
    }),
    answer:,
  )
}

/// A screen whose screenshot works, and one whose screenshot fails.
pub fn working_screen() -> Screen {
  Screen(
    click: fn(_, _) { Ok(Nil) },
    wait_until_still: fn(_) { Ok(Nil) },
    screenshot_png: fn() { Ok(<<137, 80, 78, 71, 13, 10, 26, 10>>) },
  )
}

pub fn blank_screen() -> Screen {
  Screen(..working_screen(), screenshot_png: fn() { Error("no frame") })
}

/// Clicks OK, then answers with how many media items the result carried.
fn clicking() -> model.Model {
  model.new(fn(request: model.Request) {
    let results =
      list.filter_map(request.messages, fn(message) {
        case message {
          model.ToolResultMessage(_, _, items) -> Ok(list.length(items))
          _ -> Error(Nil)
        }
      })
    case results {
      [] ->
        Ok(model.ToolRequest(
          model.AssistantTurn(
            "",
            [
              model.tool_call(
                id: "c1",
                name: "click",
                arguments_json: "{\"x\":412,\"y\":230}",
              ),
            ],
            None,
          ),
          None,
        ))
      [1, ..] -> Ok(model.FinalAnswer("I see the screen", None))
      _ -> Ok(model.FinalAnswer("I clicked blind", None))
    }
  })
}

fn click_codec() -> Codec(Click) {
  use x <- codec.field("x", codec.int(), get: fn(c: Click) { c.x })
  use y <- codec.field("y", codec.int(), get: fn(c: Click) { c.y })
  codec.success(Click(x:, y:))
}

fn clicked_codec() -> Codec(Clicked) {
  use x <- codec.field("x", codec.int(), get: fn(c: Clicked) { c.x })
  use y <- codec.field("y", codec.int(), get: fn(c: Clicked) { c.y })
  use screenshot <- codec.field(
    "screenshot_error",
    codec.nullable(codec.string()),
    get: fn(c: Clicked) { c.screenshot },
  )
  codec.success(Clicked(x:, y:, screenshot:))
}
