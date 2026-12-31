//// The model-managed view of a run's transcript and its status line.
////
//// An agent with a view (`agent.with_view`) sends its model a view of the
//// transcript instead of the whole of it. The record keeps everything; the
//// view is derived from it on every turn. The model shapes the view with
//// four built-in tools, offered beside the agent's own:
////
//// - `view_elide` empties exchanges (`x3`) or single results (`x3.1`); each
////   keeps its call and shows a stub that says how to recall it.
//// - `view_condense` removes a contiguous range of whole exchanges from the
////   view; the summary the model writes is the condense call's result.
//// - `view_recall` returns one result's exact recorded content as its own
////   result, at the end of the view, so nothing earlier changes.
//// - `view_note` keeps text of the model's own as a result.
////
//// An exchange is one assistant turn with calls and the results of those
//// calls. Every result in the view carries a handle and an approximate
//// size, fixed when it first appears; the first result of an exchange also
//// carries the exchange's. The system prompt, user messages (the run's
//// prompt among them) and the exchange an edit belongs to are never
//// edited, and an edit that names one is refused with the reason as its
//// result. The view tools pass the agent's policy like any tool, under
//// these names.
////
//// When the view would exceed the window, Fabric elides the newest results
//// with a stub that says so. Fabric's elisions are recorded with the turn
//// and stay, like the model's, until the model recalls the content.
//// When that is not enough, the run ends as a model call the provider
//// rejected (`model.Rejected`) would, before any call is made.
////
//// Every request of an agent with a view ends with a status line: facts
//// about the run's standing, formatted from a `Meter` by the agent's
//// formatter (`agent.with_status_line`, `default_status_line` otherwise).
//// The line is a message of its own after the view (`model.StatusLine`),
//// so no message before it changes for it. The reply records it as sent,
//// before its assistant message, and later views keep it with its
//// exchange: condensing the exchange drops it, eliding results keeps it
//// (ADR 0044). Final views and imported history leave the lines out.

import fabric/run
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import gleam/time/duration.{type Duration}

/// The tool that elides exchanges or results.
pub const elide_tool = "view_elide"

/// The tool that condenses a range of exchanges into a summary.
pub const condense_tool = "view_condense"

/// The tool that recalls one result's recorded content.
pub const recall_tool = "view_recall"

/// The tool that keeps a note of the model's own.
pub const note_tool = "view_note"

/// Whether `name` is one of the view tools.
pub fn is_view_tool(name: String) -> Bool {
  name == elide_tool
  || name == condense_tool
  || name == recall_tool
  || name == note_tool
}

/// A run's standing when its next request is sent, derived from the record
/// and the agent's window. Read it by label: Fabric may add fields.
pub type Meter {
  Meter(
    /// The model attempt the request is, counting every retry.
    turn: Int,
    /// The approximate size of the view the request carries, in tokens,
    /// system prompt, tool declarations and the status lines of earlier
    /// replies included, this request's status line excluded.
    view_tokens: Int,
    /// The agent's window (`agent.with_view`), in tokens.
    window: Int,
    /// The run's totals over every reply, and over the failed calls that
    /// reported tokens. Replies whose provider reported no usage are counted in
    /// `unreported_replies`, not as zero.
    usage: run.TokenUsage,
    /// Each reply's usage and how long its model call took, oldest first, and
    /// the same for each failed call that reported tokens.
    replies: run.Replies,
  )
}

/// The status line an agent with a view uses unless it sets its own: one
/// line of facts and no instructions, for example
/// `[status] turn 4 · view ≈2.1k of 8k tokens · total in 12k out 900 · last reply in 3.1k out 300, 2.4 s · model time 9.8 s`.
/// Usage a provider did not report shows as unknown, and a total that
/// misses some shows as at least its sum. Where the provider reported cache
/// reads, the share of the input read from its cache follows the input, as
/// in `in 12k (75% cached)`: a whole percent, rounded down, and left out
/// when it rounds down to 0. The share is over all input, so when some
/// replies report no cache count it is a lower bound.
pub fn default_status_line(meter: Meter) -> String {
  let Meter(turn:, view_tokens:, window:, usage:, replies:) = meter
  let kept = case replies {
    run.EveryReply(kept) -> kept
    run.RepliesMissing(kept) -> kept
  }
  let complete = case replies {
    run.EveryReply(_) -> True
    run.RepliesMissing(_) -> False
  }
  let parts = [
    "turn " <> int.to_string(turn),
    "view ≈" <> tokens(view_tokens) <> " of " <> tokens(window) <> " tokens",
    totals(usage, kept),
    ..case list.last(kept) {
      Ok(last) -> [
        case last.failed {
          True -> "last call failed, "
          False -> "last reply "
        }
          <> reply_usage(last)
          <> ", "
          <> seconds(last.duration),
        "model time "
          <> case complete {
          True -> ""
          False -> "≥"
        }
          <> seconds(model_time(kept)),
      ]
      Error(Nil) -> []
    }
  ]
  "[status] " <> string.join(parts, " · ")
}

fn totals(usage: run.TokenUsage, kept: List(run.ReplyRecord)) -> String {
  case kept, usage.unreported_replies {
    [], 0 -> "no replies yet"
    _, 0 ->
      "total in "
      <> tokens(usage.input_tokens)
      <> cached(usage.cache_read_tokens, usage.input_tokens)
      <> " out "
      <> tokens(usage.output_tokens)
    _, unreported ->
      case usage.input_tokens + usage.output_tokens {
        0 -> "total usage unknown"
        _ ->
          "total in ≥"
          <> tokens(usage.input_tokens)
          <> cached(usage.cache_read_tokens, usage.input_tokens)
          <> " out ≥"
          <> tokens(usage.output_tokens)
          <> " ("
          <> int.to_string(unreported)
          <> case unreported {
            1 -> " reply"
            _ -> " replies"
          }
          <> " without usage)"
      }
  }
}

fn reply_usage(reply: run.ReplyRecord) -> String {
  case reply.usage {
    Some(usage) ->
      "in "
      <> tokens(usage.input_tokens)
      <> cached(usage.cache_read_tokens, usage.input_tokens)
      <> " out "
      <> tokens(usage.output_tokens)
    None -> "usage unknown"
  }
}

/// The share of `input` read from the provider's cache, rounded down to a
/// whole percent, when it reported one that is at least 1%.
fn cached(read: Option(Int), input: Int) -> String {
  case read {
    Some(read) if input > 0 ->
      case read * 100 / input {
        0 -> ""
        share -> " (" <> int.to_string(share) <> "% cached)"
      }
    _ -> ""
  }
}

fn model_time(replies: List(run.ReplyRecord)) -> Duration {
  list.fold(replies, duration.milliseconds(0), fn(total, reply) {
    duration.add(total, reply.duration)
  })
}

fn seconds(span: Duration) -> String {
  let ms = duration.to_milliseconds(span)
  case ms < 1000 {
    True -> int.to_string(ms) <> " ms"
    False -> float.to_string(int.to_float(ms / 100) /. 10.0) <> " s"
  }
}

/// An approximate token count as the view shows it: `950`, `1.2k`, `48k`.
pub fn tokens(count: Int) -> String {
  case count < 1000, count < 10_000 {
    True, _ -> int.to_string(count)
    False, True -> float.to_string(int.to_float(count / 100) /. 10.0) <> "k"
    False, False -> int.to_string(count / 1000) <> "k"
  }
}
