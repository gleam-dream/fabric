//// The benchmark's price table: what each model's tokens cost, in US
//// dollars per million tokens, as of a date. Fabric itself has no prices;
//// a run reports token classes and the benchmark prices them here.
////
//// Each entry names its date and where its figures come from. A model
//// without an entry has no cost: its rows report `null`. Check an entry
//// against the provider's own pricing page before relying on its cost, and
//// add an entry, with its date and the vendor page it was read from, when
//// the benchmark runs another model.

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
    ),
  ]
}

/// The entry for `model`.
pub fn of(model: String) -> Result(Price, Nil) {
  list.find(table(), fn(price) { price.model == model })
}

/// What a run's tokens cost at `price`, in US dollars. `input` counts every
/// input token, the cached ones included, as Fabric reports it.
pub fn cost(
  price: Price,
  input input: Int,
  cache_read cache_read: Int,
  cache_write cache_write: Int,
  output output: Int,
) -> Float {
  let uncached = int.max(input - cache_read - cache_write, 0)
  let written = case price.cache_write {
    Some(rate) -> rate
    None -> price.input
  }
  {
    int.to_float(uncached)
    *. price.input
    +. int.to_float(cache_read)
    *. price.cache_read
    +. int.to_float(cache_write)
    *. written
    +. int.to_float(output)
    *. price.output
  }
  /. 1_000_000.0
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
