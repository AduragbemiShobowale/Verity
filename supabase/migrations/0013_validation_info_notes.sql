-- Fix 3 of the 26 November 2026 accuracy work: info notes for a product never ordered before and for an address
-- that differs from the customer's last 3 orders.
--
-- In the simulation a wrong but valid product or address looks identical to a legitimate order (clean orders pick
-- either saved address and random products), so a warn or fail rule would flag about as many clean orders as
-- erroneous ones and lower accuracy. No such rule is added. Instead _validate records these as severity 'info'
-- (added in 0010). Info notes:
--   * never change validation_outcome, which is still fail if any fail, else warn if any warn, else pass;
--   * are shown on the customer's order summary before submitting (src/pages/customer/NewOrder.jsx);
--   * are skipped for a customer's very first order, where every product and address is new.
-- The "Every rule passed." line is now written when no warn or fail result exists, so it still appears when only
-- info notes are present. performance_stats counts only warn and fail results as errors caught.
-- Rule 9 is as in 0012. Everything else is unchanged.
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
  v_prior int;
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

  -- Info notes (fix 3). They never change the outcome: they help a customer notice a wrong but valid product or
  -- address, which no rule can tell apart from a genuine order.
  select count(*) into v_prior from orders o2
    where o2.customer_id = o.customer_id and o2.id <> p_order and o2.submitted_at is not null
      and o2.status not in ('cancelled','rejected','validation_failed');
  if v_prior > 0 then
    for i in select oi.product_id, p.name, p.sku from order_items oi join products p on p.id = oi.product_id
             where oi.order_id = p_order and oi.qty_ordered > 0
               and not exists (select 1 from order_items oi2 join orders o2 on o2.id = oi2.order_id
                               where o2.customer_id = o.customer_id and o2.id <> p_order and oi2.product_id = oi.product_id
                                 and oi2.qty_ordered > 0 and o2.submitted_at is not null
                                 and o2.status not in ('cancelled','rejected','validation_failed')) loop
      perform _vr(p_order, 'new_product', 'info', i.product_id::text,
        format('First time you order %s (%s). Check it is the product you meant.', i.name, i.sku));
    end loop;
    if o.address_id is not null and o.address_id not in (
         select o2.address_id from orders o2
         where o2.customer_id = o.customer_id and o2.id <> p_order and o2.submitted_at is not null and o2.address_id is not null
           and o2.status not in ('cancelled','rejected','validation_failed')
         order by o2.submitted_at desc, length(o2.order_no) desc, o2.order_no desc limit 3) then
      perform _vr(p_order, 'new_address', 'info', 'address_id',
        'This delivery address is different from your last 3 orders. Check it is where you want this order to go.');
    end if;
  end if;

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
  if not exists (select 1 from validation_results where order_id = p_order and current and severity in ('warn','fail')) then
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

-- Only warn and fail results count as errors caught; info notes are not errors. Otherwise unchanged.
create or replace function public.performance_stats()
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare v jsonb;
begin
  perform _require('admin','ops');
  select jsonb_build_object(
    'orders_total', (select count(*) from orders where submitted_at is not null),
    'orders_by_status', (select coalesce(jsonb_object_agg(status, n), '{}') from (select status, count(*) n from orders group by status) s),
    'first_pass_rate', (
      select round(100.0 * count(*) filter (where first_to <> 'validation_failed') / nullif(count(*), 0), 1)
      from (select distinct on (order_id) order_id, to_status as first_to from order_events
            where from_status = 'submitted' order by order_id, at, id) f),
    'errors_by_rule', (select coalesce(jsonb_object_agg(rule, n), '{}') from
      (select vr.rule, count(*) n from validation_results vr join orders o on o.id = vr.order_id
       where vr.severity in ('warn','fail') and o.submitted_at is not null and vr.run_at <= coalesce(o.submitted_at, now()) + interval '1 second'
       group by vr.rule) r),
    'mandatory_missing', (select count(*) from orders where status not in ('draft','validation_failed','cancelled','rejected')
                          and submitted_at is not null and (address_id is null or requested_date is null
                          or not exists (select 1 from order_items oi where oi.order_id = orders.id and oi.qty_ordered > 0))),
    'avg_hours_by_stage', (select coalesce(jsonb_object_agg(from_status, hrs), '{}') from (
      select e.from_status, round(avg(extract(epoch from e.at - prev.at)) / 3600, 3) hrs
      from order_events e
      join lateral (select p.at from order_events p where p.order_id = e.order_id and p.id < e.id
                    order by p.id desc limit 1) prev on true
      where e.from_status is not null
      group by e.from_status) s),
    'avg_hours_submit_to_delivered', (
      select round(avg(extract(epoch from d.at - o.submitted_at)) / 3600, 2)
      from orders o join order_events d on d.order_id = o.id and d.to_status = 'delivered'),
    'auto_approved', (select count(*) from approvals where approver_id is null and decision = 'approved'),
    'manually_approved', (select count(*) from approvals where approver_id is not null and decision = 'approved'),
    'by_source', (select coalesce(jsonb_object_agg(source, n), '{}') from (select source, count(*) n from orders where submitted_at is not null group by source) s)
  ) into v;
  return v;
end $function$;
