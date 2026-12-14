# Functional tests 16b, 19 and 21, built and re-tested on 26 November 2026

These three failed on 27 October because the features did not exist. They were built on 26 November 2026 and
tested then. The 27 October results are kept unchanged in `functional_tests.csv` (column `result`); the re-test is in
`result_2026_11_26`.

## 16b: an uploaded sheet quoting an old price
Built: migration `0014_upload_quoted_price.sql` (order_items.quoted_price, save_draft, pricing rule) and
`src/lib/upload.js` (reads the price column). The customer sees "Use current price" on the line.
- Parser on `sample_import_old_price.csv`: cement quoted_price 9000, rods 7200 (`import_parser_output_2026-11-26.json`).
- `_test_extended` case 16_18 with that output: status validation_failed, results sku (row 4) and pricing
  "Cement, 50 kg bag: your sheet quotes 9000 but the current price is 9500.00." Rods, quoted at the list price, pass.
- Rolled-back check: with the old quote the outcome is fail and the line is charged 9500.00; after saving without
  the quote (Use current price) the outcome is pass and quoted_price is null.
- Browser test (mocked data): the button appears only on the cement line; clicking it saves the cement line without
  the quote and keeps the rod quote.

## 19: CSV export of orders
Built: `src/lib/csv.js` (`ordersCsv`, `downloadCsv`) and a Download CSV button on All orders, which exports every
order matching the filters on screen.
- `test_orders_csv.mjs` runs `ordersCsv` on the 6 orders returned for ops@verity.example with row-level security
  (`orders_rows_ops_2026-11-26.json`): 6 data lines, 12 columns on every line (`exported_orders_2026-11-26.csv`).
- Browser test (mocked data): clicking the button downloads `orders-active-2026-11-26.csv` with a header and 6 orders,
  starting with a byte-order mark so Excel reads the naira sign.

## 21: webhook on an order status change, payload logged
Built: migration `0015_webhooks.sql` (pg_net, webhook_endpoints, webhook_deliveries, trigger on order_events,
webhook_ping, webhook_delivery_log), the Webhooks section of Rules & settings, and the test receiver
`supabase/functions/webhook-echo`.
- Rolled back: an endpoint was registered and an order taken through draft → submitted → pending_approval →
  awaiting_payment. Three deliveries were logged (the draft is not sent), each with the order number, the from and to
  status, a queued pg_net request and an HMAC-SHA256 signature that verifies against the endpoint secret.
- Committed: endpoint 2 (the echo receiver) was registered and `webhook_ping(2)` sent delivery 4. The receiver
  answered HTTP 200; the body it received equals the logged payload and the X-Verity-Signature header verifies on the
  received body. Endpoint 2 was then paused, and no live order sent anything in the meantime (1 delivery in total).
- Limit: pg_net sends only after a transaction commits, so an order-status webhook was not delivered for real; doing
  so would have meant changing a live order. Payload building and logging were tested on real status changes
  (rolled back), and real delivery was tested with the ping.

## Everything else
`_test_flow` and `_test_extended` were re-run after migrations 0014 and 0015: the same behaviour as on 27 October,
except that case 16_18 now also reports the pricing failure. With no active webhook endpoint the trigger sends and logs
nothing.
