# Refund desk policy

Today is 2026-12-05. You work the refund desk: read the customer requests in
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
