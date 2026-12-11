//// A cap on what live runs may spend. Every reply's tokens are priced as
//// it arrives, and once the total reaches the cap a model call is refused
//// without being sent, so a run that would overspend ends early, at most
//// one reply past the cap.

import fabric/model
import fabric_bench/price
import gleam/erlang/process.{type Subject}
import gleam/float
import gleam/int
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/result

pub opaque type Spend {
  Spend(subject: Subject(Message), cap: Float)
}

type Message {
  Add(Float)
  Total(reply: Subject(Float))
}

/// A cap in US dollars as written on the command line, with or without a
/// fractional part: `3` and `0.25` both parse.
pub fn dollars(text: String) -> Result(Float, Nil) {
  case float.parse(text) {
    Ok(cap) -> Ok(cap)
    Error(Nil) -> int.parse(text) |> result.map(int.to_float)
  }
}

/// A spend of nothing so far, capped at `cap` US dollars.
pub fn start(cap: Float) -> Result(Spend, String) {
  actor.new(0.0)
  |> actor.on_message(fn(total, message) {
    case message {
      Add(amount) -> actor.continue(total +. amount)
      Total(reply) -> {
        process.send(reply, total)
        actor.continue(total)
      }
    }
  })
  |> actor.start
  |> fn(started) {
    case started {
      Ok(started) -> Ok(Spend(started.data, cap))
      Error(_) -> Error("the spend counter did not start")
    }
  }
}

/// What has been spent so far, in US dollars.
pub fn total(spend: Spend) -> Float {
  process.call(spend.subject, 5000, Total)
}

/// `inner`, refusing a call once `spend` reaches its cap and adding each
/// reply's cost at `price`. A reply without usage cannot be priced: it is
/// refused as if the cap were reached, since its cost is unknown.
pub fn capped(
  inner: model.Model,
  spend: Spend,
  at: price.Price,
) -> model.Model {
  model.new(fn(request) {
    case total(spend) >=. spend.cap {
      True ->
        Error(model.error(
          model.Rejected,
          "the benchmark's spend cap of "
            <> price.dollars(spend.cap)
            <> " USD is reached",
        ))
      False -> {
        let result = model.call(inner, request)
        case result {
          Ok(reply) ->
            case usage(reply) {
              Some(usage) ->
                process.send(
                  spend.subject,
                  Add(price.cost(
                    at,
                    input: usage.input_tokens,
                    cache_read: option.unwrap(usage.cache_read_tokens, 0),
                    cache_write: option.unwrap(usage.cache_write_tokens, 0),
                    output: usage.output_tokens,
                  )),
                )
              None -> process.send(spend.subject, Add(spend.cap))
            }
          Error(_) -> Nil
        }
        result
      }
    }
  })
}

fn usage(reply: model.Reply) -> option.Option(model.Usage) {
  case reply {
    model.FinalAnswer(usage:, ..)
    | model.ToolRequest(usage:, ..)
    | model.Refusal(usage:, ..)
    | model.Truncated(usage:, ..) -> usage
  }
}
