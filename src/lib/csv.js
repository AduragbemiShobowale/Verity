// CSV export helpers. Pure functions (no browser APIs) so the export can be tested in node;
// downloadCsv is the only part that needs a browser.
import { STATUS } from './format.js'

const cell = (x) => `"${String(x ?? '').replace(/"/g, '""')}"`

export const toCsv = (head, rows) => [head.map(cell).join(','), ...rows.map((r) => r.map(cell).join(','))].join('\r\n')

export const ORDER_CSV_SELECT = 'order_no,status,submitted_at,requested_date,subtotal,delivery_fee,tax,total,updated_at,cancel_requested_reason,customers(name)'

// One row per order, as Ops and the administrator see them in All orders.
export function ordersCsv(orders) {
  const head = ['Order', 'Customer', 'Status', 'Status code', 'Submitted', 'Requested delivery', 'Subtotal', 'Delivery fee', 'Tax', 'Total', 'Last update', 'Cancellation requested']
  return toCsv(head, orders.map((o) => [
    o.order_no, o.customers?.name, STATUS[o.status]?.label || o.status, o.status, o.submitted_at, o.requested_date,
    o.subtotal, o.delivery_fee, o.tax, o.total, o.updated_at, o.cancel_requested_reason,
  ]))
}

export function downloadCsv(filename, text) {
  // the byte-order mark makes Excel read the naira sign and other non-ASCII text correctly
  const url = URL.createObjectURL(new Blob(['﻿' + text], { type: 'text/csv;charset=utf-8' }))
  Object.assign(document.createElement('a'), { href: url, download: filename }).click()
  URL.revokeObjectURL(url)
}
