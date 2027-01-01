//// The benchmark's price table: what each model's tokens cost, in US
//// dollars per million tokens, as of a date. Fabric itself has no prices;
//// a run reports token classes and the benchmark prices them here.
////
//// Each entry names its date and where its figures come from. A model
//// without an entry has no cost: its rows report `null`. Check an entry
//// against the provider's own pricing page before relying on its cost, and
//// add an entry, with its date and the vendor page it was read from, when
//// the benchmark runs another model.
////
//// A model may price a long prompt higher (`long`): every token of a
//// request whose prompt is over the threshold is priced at the long rates.
//// So a cost is priced per request (`cost`) and a run's cost is the sum
//// over its replies (`run_cost`).

import fabric/model
import fabric/run
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

pub type Price {
  Price(
    model: String,
    /// The day the figures were read, as `YYYY-MM-DD`.
    as_of: String,
    /// Where the figures come from.
    source: String,
    /// Uncached input.
    input: Float,
    /// Input read from the provider's cache.
    cache_read: Float,
    /// Input written to the provider's cache for five minutes, Fabric's
    /// default cache setting and the benchmark's; `None` where the provider
    /// charges no separate rate, and such input costs as uncached input.
    cache_write: Option(Float),
    /// Input written to the cache for an hour (`model.OneHour`), where the
    /// provider prices it apart. The benchmark does not use it.
    cache_write_hour: Option(Float),
    /// Output, thoughts included.
    output: Float,
    /// The rates of a request whose prompt is longer, where the provider
    /// prices one apart; `None` prices every request alike.
    long: Option(LongPrompt),
  )
}

/// The rates of a request whose prompt, every input token counted, the
/// cached ones included, is over `above` tokens. They replace the
/// entry's rates for every token of that request.
pub type LongPrompt {
  LongPrompt(
    above: Int,
    input: Float,
    cache_read: Float,
    cache_write: Option(Float),
    output: Float,
  )
}

/// Every priced model, each checked against its vendor's own pricing page.
pub fn table() -> List(Price) {
  [
    Price(
      model: "gemini-4-neon",
      as_of: "2026-12-09",
      source: "https://ai.google.dev/gemini-api/docs/pricing, Standard paid tier: context caching is implicit only, and output includes thinking tokens",
      input: 3.0,
      cache_read: 0.15,
      cache_write: None,
      cache_write_hour: None,
      output: 15.0,
      long: None,
    ),
    Price(
      model: "claude-sonnet-5-5",
      as_of: "2026-12-10",
      source: "https://www.anthropic.com/pricing, as given for the recording: a cache write costs 1.25 times input for five minutes and twice input for an hour",
      input: 2.0,
      cache_read: 0.1,
      cache_write: Some(2.5),
      cache_write_hour: Some(4.0),
      output: 10.0,
      long: None,
    ),
    Price(
      model: "claude-haiku-5-5",
      as_of: "2026-12-11",
      source: "Anthropic's model reference, https://docs.claude.com/en/docs/about-claude/models/overview: input and output up to a 100k-token prompt, five times that above it; a cache read costs 0.1 times input and a five-minute cache write 1.25 times, at either tier. The hour-long write is not given",
      input: 0.1,
      cache_read: 0.01,
      cache_write: Some(0.125),
      cache_write_hour: None,
      output: 0.5,
      long: Some(LongPrompt(
        above: 100_000,
        input: 0.5,
        cache_read: 0.05,
        cache_write: Some(0.625),
        output: 2.5,
      )),
    ),
  ]
}

/// The entry for `model`.
pub fn of(model: String) -> Result(Price, Nil) {
  list.find(table(), fn(price) { price.model == model })
}

/// What one request's tokens cost at `price`, in US dollars. `input`
/// counts every input token, the cached ones included, as Fabric reports
/// it; it is the prompt's size, which picks the long rates (`long`).
pub fn cost(
  price: Price,
  input input: Int,
  cache_read cache_read: Int,
  cache_write cache_write: Int,
  output output: Int,
) -> Float {
  let #(rate, cache_rate, write_rate, output_rate) = case price.long {
    Some(long) if input > long.above -> #(
      long.input,
      long.cache_read,
      long.cache_write,
      long.output,
    )
    _ -> #(price.input, price.cache_read, price.cache_write, price.output)
  }
  let uncached = int.max(input - cache_read - cache_write, 0)
  let written = option.unwrap(write_rate, rate)
  {
    int.to_float(uncached)
    *. rate
    +. int.to_float(cache_read)
    *. cache_rate
    +. int.to_float(cache_write)
    *. written
    +. int.to_float(output)
    *. output_rate
  }
  /. 1_000_000.0
}

/// What one reply's tokens cost at `price`; `None` when its provider
/// reported no usage.
pub fn reply_cost(price: Price, usage: Option(model.Usage)) -> Option(Float) {
  use usage <- option.map(usage)
  cost(
    price,
    input: usage.input_tokens,
    cache_read: option.unwrap(usage.cache_read_tokens, 0),
    cache_write: option.unwrap(usage.cache_write_tokens, 0),
    output: usage.output_tokens,
  )
}

/// What a run's model calls cost at `price`, each priced by its own prompt,
/// failed calls that reported tokens included: `None` when a reply has no
/// usage or the record lost calls, since the cost is then unknown.
pub fn run_cost(price: Price, model_calls: run.ModelCalls) -> Option(Float) {
  case model_calls {
    run.SomeLost(_) -> None
    run.AllKept(calls) ->
      list.try_fold(calls, 0.0, fn(sum, call) {
        reply_cost(price, run.call_usage(call))
        |> option.map(fn(cost) { sum +. cost })
        |> option.to_result(Nil)
      })
      |> option.from_result
  }
}

/// Dollars with four decimals, to the cent's hundredth, for a summary
/// line: `0.0005`, `2.7900`.
pub fn dollars(amount: Float) -> String {
  let ten_thousandths = float.round(amount *. 10_000.0)
  let sign = case ten_thousandths < 0 {
    True -> "-"
    False -> ""
  }
  let magnitude = int.absolute_value(ten_thousandths)
  sign
  <> int.to_string(magnitude / 10_000)
  <> "."
  <> string.pad_start(int.to_string(magnitude % 10_000), to: 4, with: "0")
}
