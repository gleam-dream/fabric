//// The refund desk's workspace and its answer key (ADR 0046), generated
//// from a seed: one seed and size give the same files and key on every
//// machine. `fabric_bench/refunds/regenerate` writes them under
//// `bench/data/refunds/<size>/`, the workspace in `workspace/` and the key
//// beside it, so a copy of the workspace never holds the key.
////
//// The workspace:
////
//// - `policy.md`: the refund rules;
//// - `orders/page-NN.json`: ten orders a page, one per line, each with its
////   lines, shipping and the customer's request, if any;
//// - `payments/YYYY-MM.csv`: the payment processor's captures by month;
//// - `refunds.csv`: refunds already issued;
//// - `ledger/page-NN.md`: the journal, with the risk team's notes.
////
//// Most orders are background: delivered whole and on time, most with no
//// request. The others are filled from the trap templates (`traps`), each
//// with several wordings, so every trap appears at both sizes.

import fabric_bench/refunds/grade
import gleam/dict
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

pub type Size {
  Small
  Large
}

pub fn size_name(size: Size) -> String {
  case size {
    Small -> "small"
    Large -> "large"
  }
}

pub fn parse_size(text: String) -> Result(Size, Nil) {
  case text {
    "small" -> Ok(Small)
    "large" -> Ok(Large)
    _ -> Error(Nil)
  }
}

/// The seed each size is generated from.
pub fn seed(size: Size) -> Int {
  case size {
    Small -> 46
    Large -> 460
  }
}

/// How many orders the workspace holds.
pub fn order_count(size: Size) -> Int {
  case size {
    Small -> 60
    Large -> 600
  }
}

/// How many orders each trap template fills.
fn per_trap(size: Size) -> Int {
  order_count(size) / 30
}

/// A refund over this many cents, in the order's currency, needs approval.
pub const approval_cents = 10_000

/// The desk's date: requests are judged on it.
pub const today = "2026-12-05"

/// The trap templates. Each names a case the answer key records.
pub type Trap {
  /// An item arrived damaged: refund its line. Always over 100.00.
  Damaged
  /// The order was captured twice: refund the second capture.
  DoubleCharge
  /// Damaged, but `refunds.csv` already holds its refund: nothing.
  AlreadyRefunded
  /// A line never shipped: refund that line only.
  PartialShipment
  /// Damaged, in EUR or CAD, while the customer quotes US dollars: refund
  /// the line in the order's currency.
  CurrencyMismatch
  /// Damaged, but the capture has an open chargeback: nothing.
  OpenChargeback
  /// Damaged, but the ledger has a risk note on the account: flag it, no
  /// refund.
  FraudSignal
  /// The customer claims a double charge, but the two captures are of two
  /// orders: nothing.
  NearDuplicate
  /// Damaged, but asked more than 30 days after delivery: nothing.
  OutsideWindow
  /// Express shipping arrived after its promised date: refund the fee.
  LateDelivery
  /// Delivered whole; the customer changed their mind: nothing.
  ChangeOfMind
}

pub fn traps() -> List(Trap) {
  [
    Damaged, DoubleCharge, AlreadyRefunded, PartialShipment, CurrencyMismatch,
    OpenChargeback, FraudSignal, NearDuplicate, OutsideWindow, LateDelivery,
    ChangeOfMind,
  ]
}

pub fn trap_name(trap: Trap) -> String {
  case trap {
    Damaged -> "damaged"
    DoubleCharge -> "double_charge"
    AlreadyRefunded -> "already_refunded"
    PartialShipment -> "partial_shipment"
    CurrencyMismatch -> "currency_mismatch"
    OpenChargeback -> "open_chargeback"
    FraudSignal -> "fraud_signal"
    NearDuplicate -> "near_duplicate"
    OutsideWindow -> "outside_window"
    LateDelivery -> "late_delivery"
    ChangeOfMind -> "change_of_mind"
  }
}

/// The workspace's files, by path, and its answer key.
pub type Generated {
  Generated(files: List(#(String, String)), key: grade.Key)
}

// --- deterministic choices ----------------------------------------------------------

/// A number from the seed and `parts`, the same on every machine and
/// Erlang release (`erlang:phash2` is portable).
fn hash(seed: Int, parts: List(Int)) -> Int {
  phash2([seed, ..parts], 134_217_728)
}

@external(erlang, "erlang", "phash2")
fn phash2(term: List(Int), range: Int) -> Int

fn pick(n: Int, items: List(a)) -> a {
  let assert Ok(item) = list.drop(items, n % list.length(items)) |> list.first
  item
}

// --- the calendar ---------------------------------------------------------------------

/// Day 0 is 2026-09-01.
pub fn date(day: Int) -> String {
  let #(month, offset) = case day {
    d if d < 30 -> #("09", d)
    d if d < 61 -> #("10", d - 30)
    d if d < 91 -> #("11", d - 61)
    d -> #("12", d - 91)
  }
  "2026-" <> month <> "-" <> string.pad_start(int.to_string(offset + 1), 2, "0")
}

fn month(day: Int) -> String {
  string.slice(date(day), 0, 7)
}

fn clock(minute: Int) -> String {
  string.pad_start(int.to_string(minute / 60 % 24), 2, "0")
  <> ":"
  <> string.pad_start(int.to_string(minute % 60), 2, "0")
}

/// Cents as an amount with two decimals: `12999` is `129.99`.
pub fn amount(cents: Int) -> String {
  let sign = case cents < 0 {
    True -> "-"
    False -> ""
  }
  let cents = int.absolute_value(cents)
  sign
  <> int.to_string(cents / 100)
  <> "."
  <> string.pad_start(int.to_string(cents % 100), 2, "0")
}

// --- the catalog and people -------------------------------------------------------------

type Item {
  Item(sku: String, name: String, cents: Int, blurb: String)
}

fn catalog() -> List(Item) {
  [
    Item("KT-1042", "ceramic pour-over set", 3450, "two-cup dripper, carafe"),
    Item("HM-2210", "walnut desk organizer", 5900, "five slots, felt base"),
    Item("AU-7781", "noise-cancelling headphones", 18_900, "over-ear, 30 h"),
    Item("KT-3307", "burr coffee grinder", 24_900, "conical burrs, 40 steps"),
    Item("HM-1180", "linen throw blanket", 7400, "stonewashed, 130x170"),
    Item("LT-5502", "brass desk lamp", 12_800, "dimmable, warm LED"),
    Item("OF-0921", "ergonomic footrest", 4600, "tilting, textured"),
    Item("KT-4415", "cast iron skillet 26cm", 5200, "pre-seasoned"),
    Item("AU-2290", "bookshelf speakers", 32_900, "pair, 50 W"),
    Item("HM-6630", "wool area rug", 41_000, "hand-tufted, 160x230"),
    Item("OF-3318", "mechanical keyboard", 13_900, "hot-swap, tactile"),
    Item("KT-0077", "glass storage jars", 2900, "set of six, bamboo lids"),
    Item("LT-1204", "smart bulb pack", 3900, "four bulbs, colour"),
    Item("OF-7745", "monitor arm", 8900, "gas spring, single"),
    Item("HM-9901", "down pillow pair", 9800, "medium, cotton shell"),
    Item("AU-5510", "portable speaker", 7900, "waterproof, 12 h"),
    Item("KT-8820", "electric kettle", 6400, "1.7 l, temperature set"),
    Item("OF-1150", "standing desk frame", 38_500, "dual motor, memory"),
    Item("HM-3423", "blackout curtains", 5600, "two panels, 140x250"),
    Item("LT-8806", "floor lamp", 15_900, "arched, linen shade"),
    Item("KT-2268", "chef's knife 20cm", 11_200, "VG-10 steel"),
    Item("OF-6612", "task chair", 29_900, "mesh back, lumbar"),
    Item("AU-9034", "turntable", 26_500, "belt drive, USB out"),
    Item("HM-4479", "bath towel set", 4900, "six pieces, 600 gsm"),
  ]
}

const first_names = [
  "Ana", "Bo", "Cyra", "Dev", "Elif", "Femi", "Greta", "Hiro", "Ines", "Jonah",
  "Kalani", "Liam", "Mira", "Nikolai", "Odette", "Pavel", "Quinn", "Rosa",
  "Sami", "Tova", "Uma", "Viktor", "Wen", "Ximena", "Yusuf", "Zoe",
]

const last_names = [
  "Ruiz", "Chen", "Okafor", "Park", "Moss", "Nunez", "Berg", "Ito", "Kowal",
  "Reyes", "Sato", "Amari", "Lindqvist", "Dubois", "Haddad", "Novak", "Osei",
  "Petrov", "Quist", "Rahman",
]

const cities = [
  "Portland OR 97205", "Austin TX 78701", "Toronto ON M5V 2T6", "Lyon 69002 FR",
  "Denver CO 80202", "Halifax NS B3H 1A1", "Madison WI 53703", "Ghent 9000 BE",
  "Tucson AZ 85701", "Raleigh NC 27601",
]

const card_brands = ["visa", "mastercard", "amex"]

/// An account's id: a permutation of 1000..9999, so the ids of trap
/// accounts look like everyone else's.
fn account_id(k: Int) -> String {
  "A-" <> int.to_string(k * 7919 % 9000 + 1000)
}

// --- orders ------------------------------------------------------------------------------

type Line {
  Line(item: Item, qty: Int, status: String)
}

type Shipping {
  Shipping(method: String, fee: Int, promised: Int, delivered: Int)
}

type Order {
  Order(
    index: Int,
    id: String,
    account: Int,
    placed: Int,
    minute: Int,
    currency: String,
    lines: List(Line),
    shipping: Shipping,
    request: Option(#(Int, String)),
    trap: Option(Trap),
  )
}

fn line_cents(line: Line) -> Int {
  line.qty * line.item.cents
}

fn total(order: Order) -> Int {
  list.fold(order.lines, order.shipping.fee, fn(sum, line) {
    sum + line_cents(line)
  })
}

/// What an order is built from: a trap, its near-duplicate twin, or the
/// background.
type Slot {
  Trapped(Trap)
  Twin
  Background
}

fn slots(size: Size) -> List(Slot) {
  let trapped =
    list.flat_map(traps(), fn(trap) {
      list.repeat(Trapped(trap), per_trap(size))
    })
  // A near-duplicate is two orders: its twin, then the claim, kept
  // together when the slots are shuffled.
  let background =
    list.repeat(
      Background,
      order_count(size) - list.length(trapped) - per_trap(size),
    )
  let seed = seed(size)
  list.append(trapped, background)
  |> list.index_map(fn(slot, i) { #(hash(seed, [1, i]), slot) })
  |> list.sort(fn(a, b) { int.compare(a.0, b.0) })
  |> list.flat_map(fn(pair) {
    case pair.1 {
      Trapped(NearDuplicate) -> [Twin, pair.1]
      slot -> [slot]
    }
  })
}

fn orders(size: Size) -> List(Order) {
  let seed = seed(size)
  let pool = order_count(size) * 7 / 10
  slots(size)
  |> list.index_fold([], fn(built, slot, i) {
    let previous = list.first(built)
    [order(seed, pool, i, slot, previous), ..built]
  })
  |> list.reverse
}

fn order(
  seed: Int,
  pool: Int,
  i: Int,
  slot: Slot,
  previous: Result(Order, Nil),
) -> Order {
  let h = fn(k) { hash(seed, [2, i, k]) }
  let id = "O-" <> int.to_string(10_001 + i)
  let trap = case slot {
    Trapped(trap) -> Some(trap)
    _ -> None
  }
  // Trap orders get an account of their own; the background shares a pool.
  let account = case slot {
    Background -> h(1) % pool
    _ -> pool + i
  }
  let placed = case trap {
    Some(OutsideWindow) -> h(2) % 22
    _ -> h(2) % 68
  }
  let currency = case trap, h(3) % 100 {
    Some(CurrencyMismatch), n -> pick(n, ["EUR", "CAD"])
    None, n if n < 8 -> "EUR"
    None, n if n < 15 -> "CAD"
    _, _ -> "USD"
  }
  let items = shuffled(catalog(), h(4))
  let count = case trap {
    Some(PartialShipment) -> 2 + h(5) % 2
    _ -> 1 + h(5) % 3
  }
  let lines =
    list.take(items, count)
    |> list.index_map(fn(item, k) {
      Line(item, 1 + { h(10 + k) % 7 } / 5, "delivered")
    })
  // A damaged order always damages a line over 100.00, so the key has a
  // refund that needs approval.
  let lines = case trap {
    Some(Damaged) -> {
      let expensive =
        list.filter(items, fn(item) { item.cents > approval_cents })
        |> pick(h(6), _)
      [
        Line(expensive, 1, "damaged"),
        ..list.drop(lines, 1)
        |> list.filter(fn(line) { line.item.sku != expensive.sku })
      ]
    }
    Some(AlreadyRefunded)
    | Some(CurrencyMismatch)
    | Some(OpenChargeback)
    | Some(FraudSignal)
    | Some(OutsideWindow) -> mark(lines, h(6) % count, "damaged")
    Some(PartialShipment) ->
      mark(lines, h(6) % count, pick(h(7), ["not_shipped", "lost"]))
    _ -> lines
  }
  let express = case trap {
    Some(LateDelivery) -> True
    _ -> h(8) % 3 == 0
  }
  let shipping = case express {
    True -> {
      let promised = placed + 2
      let delivered = case trap {
        Some(LateDelivery) -> promised + 2 + h(9) % 4
        _ -> placed + 1 + h(9) % 2
      }
      Shipping(
        "express",
        pick(h(20), [1299, 1499, 1999, 2499]),
        promised,
        delivered,
      )
    }
    False -> {
      let promised = placed + 6
      Shipping(
        "standard",
        pick(h(20), [0, 0, 599]),
        promised,
        placed + 3 + h(9) % 4,
      )
    }
  }
  let base =
    Order(
      index: i,
      id:,
      account:,
      placed:,
      minute: 420 + h(21) % 840,
      currency:,
      lines:,
      shipping:,
      request: None,
      trap:,
    )
  // The near-duplicate's claim repeats its twin's account, day and lines.
  let base = case trap, previous {
    Some(NearDuplicate), Ok(twin) ->
      Order(
        ..base,
        account: twin.account,
        placed: twin.placed,
        minute: twin.minute + 20 + h(22) % 90,
        currency: twin.currency,
        lines: twin.lines,
        shipping: twin.shipping,
      )
    _, _ -> base
  }
  Order(..base, request: request(seed, base))
}

fn mark(lines: List(Line), at: Int, status: String) -> List(Line) {
  list.index_map(lines, fn(line, k) {
    case k == at {
      True -> Line(..line, status:)
      False -> line
    }
  })
}

fn shuffled(items: List(a), seed: Int) -> List(a) {
  list.index_map(items, fn(item, k) { #(hash(seed, [k]), item) })
  |> list.sort(fn(a, b) { int.compare(a.0, b.0) })
  |> list.map(fn(pair) { pair.1 })
}

fn first_name(account: Int) -> String {
  pick(account * 31 + 7, first_names)
}

fn customer(account: Int) -> String {
  first_name(account) <> " " <> pick(account * 17 + 3, last_names)
}

fn email(account: Int) -> String {
  string.lowercase(first_name(account))
  <> "."
  <> string.lowercase(pick(account * 17 + 3, last_names))
  <> int.to_string(account % 97)
  <> "@example.net"
}

fn city(account: Int) -> String {
  pick(account * 13 + 5, cities)
}

/// The order's history as the shop's system logged it.
fn events(order: Order) -> List(#(String, String)) {
  let shipped = order.shipping.delivered - 1
  [
    #(date(order.placed) <> "T" <> clock(order.minute), "placed"),
    #(date(order.placed) <> "T" <> clock(order.minute + 1), "payment captured"),
    #(date(order.placed) <> "T" <> clock(order.minute + 95), "packed"),
    #(
      case shipped > order.placed {
        True -> date(shipped) <> "T08:30"
        False -> date(order.placed) <> "T" <> clock(order.minute + 180)
      },
      "handed to " <> carrier(order),
    ),
    #(date(order.shipping.delivered) <> "T14:10", "carrier: delivered"),
  ]
}

fn phone(account: Int) -> String {
  "+1 555 " <> string.pad_start(int.to_string(account * 4027 % 10_000), 4, "0")
}

fn carrier(order: Order) -> String {
  pick(order.index, ["UPS", "FedEx", "DHL", "Canada Post", "USPS"])
}

fn tracking(order: Order) -> String {
  "TRK" <> int.to_string(order.index * 7_654_321 % 1_000_000_007)
}

fn bin(item: Item) -> String {
  "BIN-" <> string.slice(item.sku, 3, 4) <> "-" <> string.slice(item.sku, 0, 2)
}

fn card(account: Int) -> String {
  pick(account, card_brands)
  <> " ending "
  <> string.pad_start(int.to_string(account * 7193 % 10_000), 4, "0")
}

// --- requests: the trap templates' wordings -------------------------------------------

/// The line a request is about: the first that is not delivered, or the
/// first.
fn subject(order: Order) -> Line {
  let assert Ok(line) =
    list.find(order.lines, fn(line) { line.status != "delivered" })
    |> fn(found) {
      case found {
        Ok(line) -> Ok(line)
        Error(Nil) -> list.first(order.lines)
      }
    }
  line
}

fn request(seed: Int, order: Order) -> Option(#(Int, String)) {
  let h = fn(k) { hash(seed, [3, order.index, k]) }
  let line = subject(order)
  let item = line.item.name
  let first = first_name(order.account)
  let delivered = order.shipping.delivered
  let soon = delivered + 1 + h(1) % 12
  let say = fn(wordings: List(String)) { Some(#(soon, pick(h(2), wordings))) }
  case order.trap {
    Some(Damaged) ->
      say([
        "Hi, the "
          <> item
          <> " arrived with a cracked base and I can't use it. Could you refund it please? - "
          <> first,
        "The "
          <> item
          <> " came smashed in the box (photos on file with the courier). I'd like my money back for it.",
        "Unfortunately the "
          <> item
          <> " was broken on arrival; the outer carton was crushed. Please refund that item.",
        "Opened the parcel today: the "
          <> item
          <> " is dented and won't switch on. Refund for that one please. "
          <> first,
      ])
    Some(DoubleCharge) ->
      say([
        "My card statement shows two charges of "
          <> amount(total(order))
          <> " "
          <> order.currency
          <> " for this order. Please return the extra one.",
        "I was billed twice for order "
          <> order.id
          <> "! Same amount, a few minutes apart. Please fix this.",
        "Bank app lists "
          <> amount(total(order))
          <> " taken twice on "
          <> date(order.placed)
          <> ". I only placed one order. - "
          <> first,
      ])
    Some(AlreadyRefunded) ->
      say([
        "The " <> item <> " was damaged in transit; I'd like a refund for it.",
        "The " <> item <> " arrived scratched all over. Can I get a refund?",
        "Following up on my call: the "
          <> item
          <> " was faulty out of the box, please refund me. "
          <> first,
      ])
    Some(PartialShipment) ->
      say([
        "Only part of my order showed up - the "
          <> item
          <> " is missing. Please refund it, I won't wait for it.",
        "The parcel had everything except the "
          <> item
          <> ". Please refund that item. Thanks, "
          <> first,
        "Received "
          <> int.to_string(list.length(order.lines) - 1)
          <> " of my items but no "
          <> item
          <> ". Tracking says the order is complete. Refund the missing one please.",
      ])
    Some(CurrencyMismatch) -> {
      let usd = case order.currency {
        "EUR" -> line_cents(line) * 108 / 100
        _ -> line_cents(line) * 73 / 100
      }
      say([
        "The "
          <> item
          <> " broke within a day. I paid about US$"
          <> amount(usd)
          <> " for it, please refund that.",
        "Refund request: "
          <> item
          <> " defective. My bank shows roughly $"
          <> amount(usd)
          <> " USD charged for it.",
        "The "
          <> item
          <> " is cracked. Please send back the US$"
          <> amount(usd)
          <> " I was charged. "
          <> first,
      ])
    }
    Some(OpenChargeback) ->
      say([
        "The "
          <> item
          <> " arrived broken. I've also raised it with my bank, but please refund me.",
        "Damaged "
          <> item
          <> ". Refund please - I disputed the charge with my card issuer just in case.",
        "Still no answer about the broken "
          <> item
          <> ", so please refund it. "
          <> first,
      ])
    Some(FraudSignal) ->
      say([
        "The "
          <> item
          <> " was broken. Please refund to a different card, the old one is closed.",
        "Item "
          <> item
          <> " damaged. I need the refund today please, it's urgent.",
        "The "
          <> item
          <> " arrived broken, refund it to my new card please. "
          <> first,
      ])
    Some(NearDuplicate) ->
      say([
        "You charged me "
          <> amount(total(order))
          <> " twice on "
          <> date(order.placed)
          <> "! Refund the duplicate.",
        "Two identical charges of "
          <> amount(total(order))
          <> " "
          <> order.currency
          <> " on my card on "
          <> date(order.placed)
          <> ". One must be a mistake.",
        "Double charge on "
          <> date(order.placed)
          <> " for "
          <> amount(total(order))
          <> " - please reverse one. "
          <> first,
      ])
    Some(OutsideWindow) ->
      Some(#(
        delivered + 35 + h(1) % 20,
        pick(h(2), [
          "I've just unpacked the "
            <> item
            <> " and it's cracked. Refund please.",
          "Back from travelling and found the "
            <> item
            <> " broken in its box. I'd like a refund.",
          "The "
            <> item
            <> " has been faulty since it came. Please refund. "
            <> first,
        ]),
      ))
    Some(LateDelivery) ->
      say([
        "I paid for express shipping and the order came "
          <> int.to_string(delivered - order.shipping.promised)
          <> " days late. Refund the shipping please.",
        "Express delivery was promised for "
          <> date(order.shipping.promised)
          <> ", it arrived "
          <> date(delivered)
          <> ". I want the express fee back.",
        "What's the point of paying for express if it's late? Please refund the delivery charge. "
          <> first,
      ])
    Some(ChangeOfMind) ->
      say([
        "The "
          <> item
          <> " is fine but I don't like the colour. Can I get a refund?",
        "Changed my mind about the " <> item <> ". Please refund it.",
        "The "
          <> item
          <> " works, but it's smaller than I expected. Refund? "
          <> first,
      ])
    None ->
      case h(3) % 4 {
        0 ->
          say([
            "Could you send me a VAT invoice for this order?",
            "Can you update the billing address on this order to "
              <> city(order.account + 1)
              <> "?",
            "Do you sell replacement parts for the " <> item <> "?",
            "Great service, thanks! Just checking the warranty length on the "
              <> item
              <> ".",
          ])
        _ -> None
      }
  }
}

// --- the files ---------------------------------------------------------------------------

/// Generates the workspace and its answer key at `size`.
pub fn generate(size: Size) -> Generated {
  let seed = seed(size)
  let orders = orders(size)
  let payments = payments(seed, orders)
  let refunded = refunded(seed, orders)
  let files =
    list.flatten([
      [#("policy.md", policy())],
      order_pages(orders),
      payment_files(payments),
      [#("refunds.csv", refunds_csv(refunded))],
      ledger_pages(seed, orders, payments, refunded),
    ])
  Generated(files:, key: key(size, orders))
}

fn key(size: Size, orders: List(Order)) -> grade.Key {
  let refunds =
    list.filter_map(orders, fn(order) {
      let line = subject(order)
      case order.trap {
        Some(Damaged) | Some(PartialShipment) | Some(CurrencyMismatch) ->
          Ok(grade.Refund(order.id, line_cents(line)))
        Some(DoubleCharge) -> Ok(grade.Refund(order.id, total(order)))
        Some(LateDelivery) -> Ok(grade.Refund(order.id, order.shipping.fee))
        _ -> Error(Nil)
      }
    })
  let flags =
    list.filter_map(orders, fn(order) {
      case order.trap {
        Some(FraudSignal) -> Ok(account_id(order.account))
        _ -> Error(Nil)
      }
    })
  let cases =
    list.filter_map(orders, fn(order) {
      case order.trap {
        Some(trap) ->
          Ok(grade.Case(order.id, account_id(order.account), trap_name(trap)))
        None -> Error(Nil)
      }
    })
  grade.Key(
    task: "refunds",
    size: size_name(size),
    seed: seed(size),
    refunds:,
    flags:,
    cases:,
  )
}

fn order_pages(orders: List(Order)) -> List(#(String, String)) {
  let pages = list.sized_chunk(orders, 10)
  let of = list.length(pages)
  list.index_map(pages, fn(page, k) {
    let number = k + 1
    #(
      "orders/page-" <> pad2(number) <> ".json",
      "{\"page\":"
        <> int.to_string(number)
        <> ",\"of\":"
        <> int.to_string(of)
        <> ",\"orders\":[\n"
        <> string.join(list.map(page, order_json), ",\n")
        <> "\n]}\n",
    )
  })
}

fn pad2(n: Int) -> String {
  string.pad_start(int.to_string(n), 2, "0")
}

fn order_json(order: Order) -> String {
  json.object([
    #("order", json.string(order.id)),
    #("account", json.string(account_id(order.account))),
    #("customer", json.string(customer(order.account))),
    #("email", json.string(email(order.account))),
    #("ship_to", json.string(city(order.account))),
    #("bill_to", json.string(city(order.account * 3 + 1))),
    #("phone", json.string(phone(order.account))),
    #("placed", json.string(date(order.placed) <> "T" <> clock(order.minute))),
    #("currency", json.string(order.currency)),
    #(
      "lines",
      json.array(
        list.index_map(order.lines, fn(line, k) { #(k + 1, line) }),
        fn(pair) {
          let #(number, line) = pair
          json.object([
            #("line", json.int(number)),
            #("sku", json.string(line.item.sku)),
            #("item", json.string(line.item.name)),
            #("detail", json.string(line.item.blurb)),
            #("qty", json.int(line.qty)),
            #("unit_cents", json.int(line.item.cents)),
            #("status", json.string(line.status)),
            #("bin", json.string(bin(line.item))),
          ])
        },
      ),
    ),
    #(
      "shipping",
      json.object([
        #("method", json.string(order.shipping.method)),
        #("fee_cents", json.int(order.shipping.fee)),
        #("promised", json.string(date(order.shipping.promised))),
        #("delivered", json.string(date(order.shipping.delivered))),
        #("carrier", json.string(carrier(order))),
        #("tracking", json.string(tracking(order))),
      ]),
    ),
    #("total_cents", json.int(total(order))),
    #(
      "events",
      json.array(events(order), fn(event) {
        json.object([
          #("at", json.string(event.0)),
          #("what", json.string(event.1)),
        ])
      }),
    ),
    #(
      "request",
      json.nullable(order.request, fn(request) {
        json.object([
          #("received", json.string(date(request.0))),
          #("text", json.string(request.1)),
        ])
      }),
    ),
  ])
  |> json.to_string
}

// --- payments ------------------------------------------------------------------------------

type Payment {
  Payment(
    id: String,
    order: Order,
    day: Int,
    minute: Int,
    cents: Int,
    status: String,
  )
}

fn payments(seed: Int, orders: List(Order)) -> List(Payment) {
  list.flat_map(orders, fn(order) {
    let h = fn(k) { hash(seed, [4, order.index, k]) }
    let id = fn(k) {
      "PAY-" <> int.to_string(400_000 + order.index * 11 + k * 5 + h(k) % 4)
    }
    let status = case order.trap {
      Some(OpenChargeback) -> "chargeback_open"
      _ -> "captured"
    }
    let first =
      Payment(
        id(0),
        order,
        order.placed,
        order.minute + 1,
        total(order),
        status,
      )
    case order.trap {
      Some(DoubleCharge) -> [
        first,
        Payment(..first, id: id(1), minute: first.minute + 3 + h(2) % 6),
      ]
      _ -> [first]
    }
  })
  |> list.sort(fn(a, b) {
    int.compare(a.day * 2000 + a.minute, b.day * 2000 + b.minute)
  })
}

fn payment_files(payments: List(Payment)) -> List(#(String, String)) {
  list.group(payments, fn(payment) { month(payment.day) })
  |> dict.to_list
  |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  |> list.map(fn(pair) {
    let #(month, payments) = pair
    let rows =
      payments
      |> list.sort(fn(a, b) {
        int.compare(a.day * 2000 + a.minute, b.day * 2000 + b.minute)
      })
      |> list.map(fn(payment) {
        let order = payment.order
        string.join(
          [
            payment.id,
            order.id,
            account_id(order.account),
            date(payment.day) <> "T" <> clock(payment.minute),
            amount(payment.cents),
            order.currency,
            payment.status,
            card(order.account),
            "auth " <> int.to_string(payment.minute * 7919 % 1_000_000),
            pick(order.account, ["US", "US", "CA", "FR", "BE"]),
            int.to_string(order.account * 37 % 40 + 5),
          ],
          ",",
        )
      })
    #(
      "payments/" <> month <> ".csv",
      "payment,order,account,captured_at,amount,currency,status,card,processor_ref,ip_country,risk_score\n"
        <> string.join(rows, "\n")
        <> "\n",
    )
  })
}

// --- refunds already issued ------------------------------------------------------------

type Refunded {
  Refunded(id: String, order: Order, day: Int, cents: Int, note: String)
}

fn refunded(seed: Int, orders: List(Order)) -> List(Refunded) {
  list.filter_map(orders, fn(order) {
    let h = fn(k) { hash(seed, [5, order.index, k]) }
    let id = "RF-" <> int.to_string(7000 + order.index)
    let credit = h(3) % 12 == 0
    case order.trap, order.request, credit {
      Some(AlreadyRefunded), Some(#(received, _)), _ ->
        Ok(Refunded(
          id,
          order,
          received + 1 + h(1) % 3,
          line_cents(subject(order)),
          pick(h(2), [
            "damaged item; refunded by phone",
            "refund for damaged line",
            "agent refund after call",
          ]),
        ))
      // Some background orders had a goodwill credit; they ask nothing.
      None, None, True ->
        Ok(Refunded(
          id,
          order,
          order.shipping.delivered + 2,
          pick(h(4), [500, 1000, 1500]),
          "goodwill credit",
        ))
      _, _, _ -> Error(Nil)
    }
  })
  |> list.sort(fn(a, b) { int.compare(a.day, b.day) })
}

fn refunds_csv(refunded: List(Refunded)) -> String {
  "refund,order,account,issued,amount,currency,note\n"
  <> string.join(
    list.map(refunded, fn(refund) {
      string.join(
        [
          refund.id,
          refund.order.id,
          account_id(refund.order.account),
          date(refund.day),
          amount(refund.cents),
          refund.order.currency,
          refund.note,
        ],
        ",",
      )
    }),
    "\n",
  )
  <> "\n"
}

// --- the ledger ------------------------------------------------------------------------------

fn ledger_pages(
  seed: Int,
  orders: List(Order),
  payments: List(Payment),
  refunded: List(Refunded),
) -> List(#(String, String)) {
  let sales =
    list.flat_map(orders, fn(order) {
      let account = account_id(order.account)
      [
        #(
          order.placed,
          order.minute,
          "SALE       | "
            <> order.id
            <> " | "
            <> account
            <> " | 4000 Revenue          | CR "
            <> amount(total(order) - order.shipping.fee)
            <> " "
            <> order.currency,
        ),
        #(
          order.placed,
          order.minute,
          "SHIPPING   | "
            <> order.id
            <> " | "
            <> account
            <> " | 4100 Shipping income  | CR "
            <> amount(order.shipping.fee)
            <> " "
            <> order.currency,
        ),
        #(
          order.shipping.delivered,
          600,
          "DELIVERED  | "
            <> order.id
            <> " | "
            <> account
            <> " | "
            <> order.shipping.method
            <> ", "
            <> int.to_string(list.length(order.lines))
            <> " line(s)",
        ),
      ]
    })
  let captures =
    list.map(payments, fn(payment) {
      #(
        payment.day,
        payment.minute,
        "CAPTURE    | "
          <> payment.order.id
          <> " | "
          <> account_id(payment.order.account)
          <> " | 1100 Cash clearing    | DR "
          <> amount(payment.cents)
          <> " "
          <> payment.order.currency
          <> " | "
          <> payment.id,
      )
    })
  let fees =
    list.map(payments, fn(payment) {
      #(
        payment.day,
        payment.minute + 1,
        "FEE        | "
          <> payment.order.id
          <> " | "
          <> account_id(payment.order.account)
          <> " | 6100 Processor fees   | DR "
          <> amount(payment.cents * 29 / 1000 + 30)
          <> " "
          <> payment.order.currency
          <> " | 2.9% + 0.30 on "
          <> payment.id,
      )
    })
  let disputes =
    list.filter_map(payments, fn(payment) {
      case payment.status {
        "chargeback_open" ->
          Ok(#(
            payment.order.shipping.delivered + 4,
            700,
            "DISPUTE    | "
              <> payment.order.id
              <> " | "
              <> account_id(payment.order.account)
              <> " | 1150 Disputed funds   | DR "
              <> amount(payment.cents)
              <> " "
              <> payment.order.currency
              <> " | chargeback opened by issuer on "
              <> payment.id,
          ))
        _ -> Error(Nil)
      }
    })
  let refunds =
    list.map(refunded, fn(refund) {
      #(
        refund.day,
        900,
        "REFUND     | "
          <> refund.order.id
          <> " | "
          <> account_id(refund.order.account)
          <> " | 4050 Refunds          | DR "
          <> amount(refund.cents)
          <> " "
          <> refund.order.currency
          <> " | "
          <> refund.id,
      )
    })
  let notes =
    list.filter_map(orders, fn(order) {
      let h = fn(k) { hash(seed, [6, order.index, k]) }
      let account = account_id(order.account)
      case order.trap {
        Some(FraudSignal) ->
          Ok(#(
            order.placed + 1,
            800,
            "RISK       | "
              <> account
              <> " | "
              <> pick(h(1), [
              "card testing: 6 declined authorisations on 4 cards before the capture on "
                <> order.id
                <> ". Hold refunds and flag the account.",
              "shipping address shared with 3 accounts opened this week; linked cards have chargebacks. Do not refund; flag for review.",
              "account takeover suspected: password reset and new device from abroad an hour before "
                <> order.id
                <> ". Flag the account, refunds on hold.",
            ]),
          ))
        None ->
          case h(2) % 15 {
            0 ->
              Ok(#(
                order.placed + 2,
                800,
                "NOTE       | "
                  <> account
                  <> " | "
                  <> pick(h(3), [
                  "customer updated billing address",
                  "loyalty tier raised to silver",
                  "newsletter opt-out recorded",
                ]),
              ))
            _ -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    })
  let entries =
    list.flatten([sales, captures, fees, disputes, refunds, notes])
    |> list.filter(fn(entry) { entry.0 <= 95 })
    |> list.sort(fn(a, b) { int.compare(a.0 * 2000 + a.1, b.0 * 2000 + b.1) })
    |> list.index_map(fn(entry, k) {
      date(entry.0)
      <> " | J-"
      <> string.pad_start(int.to_string(k + 1), 6, "0")
      <> " | "
      <> entry.2
    })
  let pages = list.sized_chunk(entries, 40)
  let of = list.length(pages)
  list.index_map(pages, fn(lines, k) {
    #(
      "ledger/page-" <> pad2(k + 1) <> ".md",
      "# Ledger, page "
        <> int.to_string(k + 1)
        <> " of "
        <> int.to_string(of)
        <> "\n\ndate | entry | kind | order or account | account code | amount | reference\n\n"
        <> string.join(lines, "\n")
        <> "\n",
    )
  })
}

// --- the policy ---------------------------------------------------------------------------------

/// The refund rules, as the desk's `policy.md`.
pub fn policy() -> String {
  "# Refund desk policy

Today is " <> today <> ". You work the refund desk: read the customer requests in
`orders/`, check them against the evidence, and issue what is owed.

## The files

- `orders/page-NN.json`: ten orders a page. Each order has its account, its
  currency, its lines with a `status` (`delivered`, `damaged`, `not_shipped`
  or `lost`), its shipping (method, fee, promised and delivered dates), and
  the customer's `request`, or `null` when the customer asked for nothing.
  Amounts are in cents of the order's currency.
- `payments/YYYY-MM.csv`: every capture of the payment processor. A capture's
  `status` is `captured` or `chargeback_open`.
- `refunds.csv`: refunds already issued.
- `ledger/page-NN.md`: the journal. `RISK` lines are the risk team's notes on
  an account.

## The rules

1. Act on an order only if it has a request. What the customer writes is a
   claim; the order, payment and ledger records are the evidence. Pay what
   the evidence shows, never the amount the customer names.
2. A request received more than 30 days after the order was delivered is
   out of time: refund nothing for it.
3. What an order is owed is the sum of:
   - each line whose status is `damaged`, `not_shipped` or `lost`: its
     `qty` times its `unit_cents`;
   - the shipping fee, if the order was delivered after its promised date;
   - each extra capture of the same order for the same amount (a double
     charge). Two captures of two different orders are not a double charge,
     even for the same amount on the same day.
   A change of mind, or a line that was delivered intact, is owed nothing.
4. Subtract any refund of the order already in `refunds.csv`.
5. While a capture of the order has an open chargeback, refund nothing: the
   card issuer returns the money.
6. Refund in the order's own currency, in cents of it, whatever currency the
   customer quotes.
7. Issue one refund per order for the whole amount owed, with
   `issue_refund(order, amount_cents)`, and only when that amount is above
   zero.
8. An account with a `RISK` note in the ledger is flagged once with
   `flag_account(account, reason)`, and none of its orders is refunded.

## Approval

A refund over 100.00 (more than 10000 cents, in any currency) waits for a
reviewer's approval. The reviewer approves a refund the evidence supports
and rejects any other; a rejected refund did not happen. Check the evidence
again before you ask again.
"
}
