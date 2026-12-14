-- "Try first, check later" onboarding (14 December 2026), following the client's product review.
--
-- Before: after verifying their e-mail, a customer had to give full company details and wait for an administrator
-- to approve them before they could see the catalogue or build an order. The supervisor asked that users can try the
-- product and see its value before being asked for company details. Now:
--   * start_exploring() gives a verified customer a placeholder account with status 'exploring' (0017), after the
--     blocked e-mail and domain screening. No company details are needed to browse, add addresses or build drafts.
--   * save_draft accepts exploring, awaiting_review and more_info accounts, so drafts can be built and checked.
--   * submit_order refuses them with a clear message before anything is validated or changed: an order can only be
--     submitted once the account is active. on_hold and blocked accounts are unchanged (their orders still fail the
--     customer-status rule), so the simulation's inactive-customer case behaves as before.
--   * submit_registration accepts an exploring account and fills in its company details; the screening lists, the
--     duplicate registration-number check and the administrator's review all apply exactly as before.
-- The administrator still approves every new business before its first order is processed.

create or replace function public.submit_order(p_order uuid, p_confirm_duplicate boolean default false)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  o orders; c customers; v jsonb; v_auto boolean;
begin
  select * into o from orders where id = p_order and customer_id = my_customer_id() for update;
  if o.id is null then perform _err('Order not found.'); end if;
  if o.status not in ('draft','validation_failed','rejected') then perform _err('This order has already been submitted.'); end if;
  select * into c from customers where id = o.customer_id;
  -- try first, check later (0018): drafts are allowed before the account is approved, submitting is not
  if c.status = 'exploring' then
    perform _err('Add your company details before submitting your first order. Your draft is saved.');
  elsif c.status in ('awaiting_review', 'more_info') then
    perform _err('We are still checking your company details. Your draft is saved, and you can submit it once your account is approved.');
  end if;

  if p_confirm_duplicate then update orders set duplicate_confirmed = true where id = p_order; end if;
  perform _recalc_order(p_order);
  select * into o from orders where id = p_order;

  v := _validate(p_order);
  if (v->>'outcome') <> 'fail' and (v->>'duplicate_unconfirmed')::boolean then
    return v || jsonb_build_object('status', o.status, 'needs_confirmation', true);
  end if;

  update orders set submitted_at = now() where id = p_order;
  perform _transition(p_order, 'submitted');

  if (v->>'outcome') = 'fail' then
    perform _transition(p_order, 'validation_failed', 'Blocking rule failed');
    return v || jsonb_build_object('status', 'validation_failed');
  end if;

  v_auto := (setting('auto_approve_enabled') #>> '{}')::boolean
            and (v->>'outcome') = 'pass'
            and c.payment_terms = 'prepaid'
            and o.total <= setting_num('auto_approve_max_total');

  if v_auto then
    begin
      perform _approve(p_order, 'Auto-approved: passed every rule with no warnings');
      return v || jsonb_build_object('status', 'awaiting_payment', 'auto_approved', true);
    exception when sqlstate 'P0001' then
      v := _validate(p_order);
      perform _transition(p_order, 'validation_failed', 'Stock changed during approval');
      return v || jsonb_build_object('status', 'validation_failed');
    end;
  end if;

  perform _transition(p_order, 'pending_approval', case when (v->>'outcome') = 'warn' then 'Passed with warnings' end);
  perform _notify_role('ops', 'order_submitted', 'To approve: ' || o.order_no,
    format('%s, total %s%s', c.name, o.total, case when (v->>'outcome') = 'warn' then ' (has warnings)' else '' end),
    p_order, '/ops/approvals');
  perform _notify_customer(o.customer_id, 'submitted', 'Order submitted: ' || o.order_no,
    'Your order passed validation and is under review.', p_order, '/orders/' || p_order);
  return v || jsonb_build_object('status', 'pending_approval');
end $function$;

create or replace function public.submit_registration(p jsonb)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare
  v_uid uuid := auth.uid();
  v_email text; v_domain text; v_confirmed boolean;
  v_existing customers;
  v_cust uuid;
  v_results jsonb := '[]';
  v_outcome text := 'manual_review';
  v_status customer_status := 'awaiting_review';
  v_reason text;
  v_docs text[] := coalesce(array(select jsonb_array_elements_text(p->'documents')), '{}');
  v_reg text := trim(coalesce(p->>'reg_no', ''));
  f text;
begin
  if v_uid is null then perform _err('Sign in first.'); end if;
  if my_role() is distinct from 'customer' then perform _err('Staff accounts cannot register a company.'); end if;
  select email, email_confirmed_at is not null into v_email, v_confirmed from auth.users where id = v_uid;
  if not v_confirmed then perform _err('Verify your e-mail address before submitting.'); end if;
  v_domain := lower(split_part(v_email, '@', 2));

  select c.* into v_existing from customers c join customer_users cu on cu.customer_id = c.id where cu.user_id = v_uid;
  if v_existing.id is not null then
    if v_existing.status not in ('exploring','more_info','rejected') then
      perform _err('Your application has already been submitted.');
    end if;
    if v_existing.status = 'rejected' and v_existing.reapply_after > current_date then
      perform _err(format('You can reapply from %s.', to_char(v_existing.reapply_after, 'DD Mon YYYY')));
    end if;
  end if;

  foreach f in array array['name','reg_no','contact_name','phone','address'] loop
    if trim(coalesce(p->>f, '')) = '' then
      perform _err(format('%s is required.', initcap(replace(f, '_', ' '))));
    end if;
  end loop;
  if (setting('require_documents') #>> '{}')::boolean and coalesce(array_length(v_docs, 1), 0) = 0 then
    perform _err('Attach your business registration certificate.');
  end if;
  if exists (select 1 from unnest(v_docs) d where split_part(d, '/', 1) <> v_uid::text) then
    perform _err('Upload the documents again.');
  end if;
  v_results := v_results || jsonb_build_object('rule','required_fields','result','pass','message','All required fields and documents present');

  if exists (select 1 from customers where lower(reg_no) = lower(v_reg) and id is distinct from v_existing.id) then
    perform _err('A company with this registration number already has an account. Contact us if you need access.');
  end if;
  v_results := v_results || jsonb_build_object('rule','duplicate','result','pass','message','No existing customer with this registration number');

  if exists (select 1 from screening_list where (kind = 'blocked_reg_no' and lower(value) = lower(v_reg))
                                            or (kind = 'blocked_email' and lower(value) = lower(v_email))
                                            or (kind = 'blocked_domain' and lower(value) = v_domain)) then
    v_outcome := 'auto_rejected'; v_status := 'rejected';
    v_reason := 'The application did not pass our screening checks.';
    v_results := v_results || jsonb_build_object('rule','blocked_list','result','fail','message','Matches the blocked list');
  else
    v_results := v_results || jsonb_build_object('rule','blocked_list','result','pass','message','Not on the blocked list');
  end if;

  if v_outcome <> 'auto_rejected' and exists (select 1 from screening_list where kind = 'free_domain' and lower(value) = v_domain) then
    if (setting('reject_free_domains') #>> '{}')::boolean then
      v_outcome := 'auto_rejected'; v_status := 'rejected';
      v_reason := 'Register with your company e-mail address, not a free e-mail service.';
      v_results := v_results || jsonb_build_object('rule','free_domain','result','fail','message','Free e-mail domain ' || v_domain);
    else
      v_results := v_results || jsonb_build_object('rule','free_domain','result','warn','message','Free e-mail domain ' || v_domain);
    end if;
  end if;

  if v_outcome <> 'auto_rejected' then
    if coalesce(nullif(p->>'expected_volume','')::int, 0) > setting_num('manual_review_volume') then
      v_results := v_results || jsonb_build_object('rule','volume','result','warn','message','Expected volume above review threshold');
    elsif exists (select 1 from screening_list where kind = 'preapproved_reg_no' and lower(value) = lower(v_reg)) then
      v_outcome := 'auto_approved'; v_status := 'active';
      v_results := v_results || jsonb_build_object('rule','preapproved','result','pass','message','Registration number is pre-approved');
    end if;
  end if;

  if v_existing.id is null then
    insert into customers (name, reg_no, contact_name, email, phone, address, industry, expected_volume, status,
                           payment_terms, credit_limit, rejection_reason, reapply_after)
    values (trim(p->>'name'), v_reg, trim(p->>'contact_name'), v_email, trim(p->>'phone'), trim(p->>'address'),
            nullif(trim(coalesce(p->>'industry','')), ''), nullif(p->>'expected_volume','')::int, v_status,
            setting('default_payment_terms') #>> '{}', setting_num('default_credit_limit'), v_reason,
            case when v_status = 'rejected' then current_date + setting_num('reapply_wait_days')::int end)
    returning id into v_cust;
    insert into customer_users (user_id, customer_id) values (v_uid, v_cust);
  else
    v_cust := v_existing.id;
    update customers set name = trim(p->>'name'), reg_no = v_reg, contact_name = trim(p->>'contact_name'),
      phone = trim(p->>'phone'), address = trim(p->>'address'),
      industry = nullif(trim(coalesce(p->>'industry','')), ''), expected_volume = nullif(p->>'expected_volume','')::int,
      status = v_status, rejection_reason = v_reason, admin_note = null,
      reapply_after = case when v_status = 'rejected' then current_date + setting_num('reapply_wait_days')::int end
    where id = v_cust;
  end if;

  update profiles set full_name = coalesce(nullif(trim(p->>'contact_name'), ''), full_name), phone = trim(p->>'phone')
  where id = v_uid;

  insert into registration_applications (customer_id, rule_results, documents, outcome)
  values (v_cust, v_results, v_docs, case when v_existing.id is not null and v_existing.status <> 'exploring' and v_outcome = 'manual_review' then 'resubmitted' else v_outcome end);
  perform audit('customer', v_cust::text, 'registration_' || v_outcome, null, jsonb_build_object('results', v_results));

  if v_outcome = 'manual_review' then
    perform _notify_role('admin', 'registration_received', 'New registration: ' || trim(p->>'name'),
                         'An application is waiting for review.', null, '/admin/registrations');
    perform _notify_user(v_uid, 'registration_received', 'Application received',
                         'We are reviewing your application and will e-mail you with the decision.', null, '/', true);
  elsif v_outcome = 'auto_approved' then
    perform _notify_user(v_uid, 'registration_accepted', 'Your account is active',
                         'You can now place orders.', null, '/', true);
  else
    perform _notify_user(v_uid, 'registration_rejected', 'Application not accepted', v_reason, null, '/', true);
  end if;

  return jsonb_build_object('customer_id', v_cust, 'outcome', v_outcome, 'status', v_status);
end $function$;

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
  -- exploring, awaiting review and more-info customers may build drafts; submit_order still refuses them
  if v_status not in ('active','exploring','awaiting_review','more_info') then
    perform _err('Your account is not active, so you cannot place orders.');
  end if;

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

create or replace function public.start_exploring()
 returns uuid
 language plpgsql
 security definer
 set search_path to 'public'
as $function$
declare v_uid uuid := auth.uid(); v_email text; v_confirmed boolean; v_cust uuid; v_name text;
begin
  if v_uid is null then perform _err('Sign in first.'); end if;
  if my_role() is distinct from 'customer' then perform _err('Staff accounts cannot place orders.'); end if;
  select email, email_confirmed_at is not null into v_email, v_confirmed from auth.users where id = v_uid;
  if not v_confirmed then perform _err('Verify your e-mail address first.'); end if;
  v_cust := my_customer_id();
  if v_cust is not null then return v_cust; end if;
  -- the e-mail screening still applies before anything is created
  if exists (select 1 from screening_list where (kind = 'blocked_email' and lower(value) = lower(v_email))
                                            or (kind = 'blocked_domain' and lower(value) = lower(split_part(v_email, '@', 2)))) then
    perform _err('This e-mail address cannot be used to open an account. Contact us for help.');
  end if;
  select nullif(trim(full_name), '') into v_name from profiles where id = v_uid;
  insert into customers (name, reg_no, contact_name, email, phone, address, status, payment_terms, credit_limit)
  values (coalesce(v_name, v_email), 'PENDING-' || v_uid, coalesce(v_name, v_email), v_email, '', '', 'exploring',
          setting('default_payment_terms') #>> '{}', setting_num('default_credit_limit'))
  returning id into v_cust;
  insert into customer_users (user_id, customer_id) values (v_uid, v_cust);
  perform audit('customer', v_cust::text, 'exploring_started', null, null);
  return v_cust;
end $function$;
revoke all on function public.start_exploring() from public, anon;
grant execute on function public.start_exploring() to authenticated;
