-- Fix 2 of the 26 November 2026 accuracy work: the unusual-quantity rule (rule 9 of _validate) compares a line
-- with the MEDIAN of the customer's past quantities for that product instead of the MEAN.
--
-- Why: in runs 14 to 16 the rule raised 63 false alarms on clean orders, and missed 3 quantity typos (quantity x 10).
-- The mean is pulled up by a single earlier oversized order (an accepted typo, for example), which then hides the
-- next typo, and pulled about by the history, which raises false alarms on ordinary orders. The median of the
-- last 10 qualifying orders is not moved by one outlier.
--   * Qualifying orders are unchanged: submitted, not cancelled, rejected or validation_failed, product on a line.
--   * The minimum of 3 earlier orders is unchanged. With fewer, the rule stays silent.
--   * unusual_qty_factor stays a setting. Its value is chosen separately (see docs/simulation_report_2026-11-26.md).
--   * "Last 10" is ordered by submitted_at, newest first; ties (orders submitted in the same transaction) are broken
--     by order number so the result is deterministic.
-- Everything else in _validate is exactly as before.
create or replace function public._validate(p_order uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  o orders; c customers; a addresses;
  i record; u jsonb;
  v_tol numeric := setting_num('price_tolerance');
  v_factor numeric := setting_num('unusual_qty_factor');
  v_med numeric; v_n int; v_avail int;
  v_dup text;
  v_outcome severity;
  v_items int;
begin
  select * into o from orders where id = p_order;
  select * into c from customers where id = o.customer_id;
  update validation_results set current = false where order_id = p_order and current;

  -- 1 mandatory fields
  select count(*) into v_items from order_items where order_id = p_order and qty_ordered > 0;
  if v_items = 0 and jsonb_array_length(o.unmatched_lines) = 0 then
    perform _vr(p_order, 'mandatory', 'fail', 'items', 'Add at least one product.');
  end if;
  if o.address_id is null then perform _vr(p_order, 'mandatory', 'fail', 'address_id', 'Choose a delivery address.'); end if;
  if o.requested_date is null then perform _vr(p_order, 'mandatory', 'fail', 'requested_date', 'Choose a delivery date.'); end if;

  -- 2 SKU (including upload lines that did not match the catalogue)
  for u in select * from jsonb_array_elements(o.unmatched_lines) loop
    perform _vr(p_order,
      case when u->>'problem' ilike '%quantity%' then 'quantity' else 'sku' end, 'fail', 'unmatched',
      coalesce('Row ' || (u->>'row') || ': ', '') || coalesce(nullif(u->>'sku',''), u->>'name', 'line') || ' - ' || coalesce(u->>'problem', 'not in the catalogue'));
  end loop;
  for i in select oi.*, p.sku, p.name, p.active, p.price, p.min_qty, p.max_qty, p.on_hand, p.reserved
           from order_items oi join products p on p.id = oi.product_id
           where oi.order_id = p_order and oi.qty_ordered > 0 loop
    if not i.active then perform _vr(p_order, 'sku', 'fail', i.product_id::text, i.sku || ' is no longer sold. Remove it.'); end if;
    -- 3 quantity
    if i.qty_ordered < i.min_qty or i.qty_ordered > i.max_qty then
      perform _vr(p_order, 'quantity', 'fail', i.product_id::text, format('%s: quantity must be between %s and %s.', i.name, i.min_qty, i.max_qty));
    end if;
    -- 4 stock (exact count only shown when low)
    v_avail := greatest(i.on_hand - i.reserved, 0);
    if i.qty_ordered > v_avail then
      perform _vr(p_order, 'stock', 'fail', i.product_id::text,
        case when v_avail = 0 then i.name || ' is out of stock.'
             when v_avail <= setting_num('low_stock_warn_qty') then format('%s: only %s left. Reduce the quantity.', i.name, v_avail)
             else i.name || ': not enough stock for this quantity. Reduce it.' end);
    end if;
    -- 6 pricing
    if abs(i.unit_price - i.price) > v_tol then
      perform _vr(p_order, 'pricing', 'fail', i.product_id::text,
        format('%s: price changed from %s to %s. Save the order again to update it.', i.name, i.unit_price, i.price));
    end if;
    -- 9 unusual quantity: median of this customer's last 10 qualifying orders of the product (at least 3)
    select percentile_cont(0.5) within group (order by h.qty), count(*) into v_med, v_n
      from (select oi2.qty_ordered qty
              from order_items oi2 join orders o2 on o2.id = oi2.order_id
              where o2.customer_id = o.customer_id and oi2.product_id = i.product_id and o2.id <> p_order and oi2.qty_ordered > 0
                and o2.submitted_at is not null and o2.status not in ('cancelled','rejected','validation_failed')
              order by o2.submitted_at desc, length(o2.order_no) desc, o2.order_no desc
              limit 10) h;
    if v_n >= 3 and i.qty_ordered > v_med * v_factor then
      perform _vr(p_order, 'unusual_quantity', 'warn', i.product_id::text,
        format('%s: %s is far above this customer''s usual %s.', i.name, i.qty_ordered, round(v_med)));
    end if;
  end loop;

  -- 5 customer status
  if c.status <> 'active' then perform _vr(p_order, 'customer_status', 'fail', 'customer', 'The customer account is not active.'); end if;

  -- 8 delivery date and address
  if o.requested_date is not null and o.requested_date < current_date then
    perform _vr(p_order, 'delivery', 'fail', 'requested_date', 'The delivery date is in the past.');
  end if;
  if o.address_id is not null then
    select * into a from addresses where id = o.address_id;
    if a.customer_id is distinct from o.customer_id or not a.active then
      perform _vr(p_order, 'delivery', 'fail', 'address_id', 'Choose one of your saved addresses.');
    elsif cardinality(c.allowed_region_ids) > 0 and not (a.region_id = any(c.allowed_region_ids)) then
      perform _vr(p_order, 'delivery', 'fail', 'address_id', 'We do not deliver to this region for your account.');
    end if;
  end if;

  -- 7 duplicate
  select o2.order_no into v_dup from orders o2
  where o2.customer_id = o.customer_id and o2.id <> p_order
    and o2.submitted_at > now() - make_interval(hours => setting_num('duplicate_window_hours')::int)
    and o2.status not in ('cancelled','rejected','validation_failed','draft')
    and (select coalesce(jsonb_agg(jsonb_build_array(product_id, qty_ordered) order by product_id), '[]') from order_items where order_id = o2.id and qty_ordered > 0)
      = (select coalesce(jsonb_agg(jsonb_build_array(product_id, qty_ordered) order by product_id), '[]') from order_items where order_id = p_order and qty_ordered > 0)
  order by o2.submitted_at desc limit 1;
  if v_dup is not null and v_items > 0 then
    perform _vr(p_order, 'duplicate', 'warn', 'items',
      case when o.duplicate_confirmed then format('Same items as %s. Customer confirmed this is a new order.', v_dup)
           else format('This looks like a repeat of %s. Confirm it is a new order.', v_dup) end);
  end if;

  select case when bool_or(severity = 'fail') then 'fail'::severity
              when bool_or(severity = 'warn') then 'warn'::severity
              else 'pass'::severity end
    into v_outcome from validation_results where order_id = p_order and current;
  v_outcome := coalesce(v_outcome, 'pass');
  if not exists (select 1 from validation_results where order_id = p_order and current) then
    perform _vr(p_order, 'all', 'pass', null, 'Every rule passed.');
  end if;
  update orders set validation_outcome = v_outcome where id = p_order;

  return jsonb_build_object(
    'outcome', v_outcome,
    'duplicate_unconfirmed', v_dup is not null and v_items > 0 and not o.duplicate_confirmed,
    'results', (select jsonb_agg(jsonb_build_object('rule', rule, 'severity', severity, 'field', field, 'message', message) order by severity desc, id)
                from validation_results where order_id = p_order and current));
end $function$
;
