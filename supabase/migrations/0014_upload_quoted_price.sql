-- Functional test 16b (26 November 2026): a price quoted in the customer's uploaded sheet is checked.
--
-- Before: the upload parser ignored the price column and save_draft always used the list price, so a sheet quoting
-- an old price (cement at 9,000 instead of 9,500) was accepted at 9,500 and the customer was never told their sheet
-- was out of date. Now:
--   * order_items.quoted_price holds the price the customer's sheet gave (null when the line was not uploaded with a
--     price, for example every portal and simulation order);
--   * save_draft stores it (the only change to save_draft);
--   * rule 6 (pricing) in _validate fails when a quoted price differs from the list price by more than
--     price_tolerance. The customer can accept the current price, which clears the quote.
-- The line is still charged at the list price. Rule 9 and the info notes are as in 0013; nothing else changes.

alter table order_items add column if not exists quoted_price numeric;

create or replace function public.save_draft(p_order uuid, p jsonb)
 returns uuid
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_cust uuid := my_customer_id();
  v_status customer_status;
  v_id uuid := p_order;
  v_cur order_status;
  it record;
  v_bad jsonb := '[]';
begin
  if v_cust is null then perform _err('No customer account.'); end if;
  select status into v_status from customers where id = v_cust;
  if v_status <> 'active' then perform _err('Your account is not active, so you cannot place orders.'); end if;

  if v_id is null then
    insert into orders (customer_id, source, created_by)
    values (v_cust, coalesce(nullif(p->>'source',''), 'portal'), auth.uid())
    returning id into v_id;
    insert into order_events (order_id, from_status, to_status, user_id) values (v_id, null, 'draft', auth.uid());
  else
    select status into v_cur from orders where id = v_id and customer_id = v_cust for update;
    if v_cur is null then perform _err('Order not found.'); end if;
    if v_cur not in ('draft','validation_failed','rejected') then
      perform _err('This order can no longer be edited.');
    end if;
  end if;

  -- lines removed from the form keep their row with quantity 0 and are ignored everywhere
  update order_items set qty_ordered = 0 where order_id = v_id;

  for it in
    select (x->>'product_id')::uuid as product_id, sum(nullif(x->>'qty','')::numeric) as qty,
           max(nullif(x->>'quoted_price','')::numeric) as quoted_price
    from jsonb_array_elements(coalesce(p->'items','[]')) x group by 1
  loop
    if it.qty is null or it.qty <> trunc(it.qty) or it.qty <= 0 then
      v_bad := v_bad || jsonb_build_array(jsonb_build_object(
        'sku', (select sku from products where id = it.product_id), 'qty', it.qty,
        'problem', case when it.qty is null or it.qty <> trunc(it.qty) then 'Quantity must be a whole number'
                        else 'Quantity must be more than 0' end));
      continue;
    end if;
    insert into order_items (order_id, product_id, qty_ordered, unit_price, quoted_price)
    select v_id, pr.id, it.qty::int, pr.price, it.quoted_price from products pr where pr.id = it.product_id
    on conflict (order_id, product_id) do update set qty_ordered = excluded.qty_ordered, unit_price = excluded.unit_price,
                                                     quoted_price = excluded.quoted_price;
  end loop;

  update orders set
    address_id = nullif(p->>'address_id','')::uuid,
    requested_date = nullif(p->>'requested_date','')::date,
    notes = nullif(p->>'notes',''),
    unmatched_lines = coalesce(p->'unmatched', '[]') || v_bad,
    duplicate_confirmed = false,
    updated_at = now()
  where id = v_id;

  perform _recalc_order(v_id);
  return v_id;
end $function$;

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
    elsif i.quoted_price is not null and abs(i.quoted_price - i.price) > v_tol then
      -- the customer's own sheet quoted a price that is no longer the list price (0014)
      perform _vr(p_order, 'pricing', 'fail', i.product_id::text,
        format('%s: your sheet quotes %s but the current price is %s. Accept the current price or remove the line.', i.name, i.quoted_price, i.price));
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
end $function$;
