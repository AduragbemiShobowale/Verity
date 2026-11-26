// Case 19: CSV export of orders. Runs the application's own ordersCsv() (src/lib/csv.js), which the
// "Download CSV" button on All orders uses, on the orders returned for ops@verity.example with row-level
// security applied (orders_rows_ops_2026-11-26.json). The browser download step is not exercised here.
import { readFileSync, writeFileSync } from 'node:fs'
import { ordersCsv } from '../../../src/lib/csv.js'
const rows = JSON.parse(readFileSync(new URL('./orders_rows_ops_2026-11-26.json', import.meta.url)))
const csv = ordersCsv(rows)
writeFileSync(new URL('./exported_orders_2026-11-26.csv', import.meta.url), csv)
const lines = csv.split('\r\n')
const cols = (l) => l.match(/"(?:[^"]|"")*"/g).length
const check = {
  rows_in: rows.length, data_lines: lines.length - 1, header_columns: cols(lines[0]),
  every_line_same_width: lines.every((l) => cols(l) === cols(lines[0])),
  first_order: lines[1].split(',')[0], status_label_used: lines[1].includes('"Delivered"'),
}
check.pass = check.data_lines === check.rows_in && check.every_line_same_width
console.log(JSON.stringify(check))
