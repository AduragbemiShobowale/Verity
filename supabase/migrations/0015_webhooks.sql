-- Functional test 21 (26 November 2026): webhooks on order status changes.
--
-- Before: no webhook support existed (no table, trigger, edge function or pg_net). Now:
--   * webhook_endpoints: HTTPS URLs the administrator registers, each with its own signing secret;
--   * every order status change (each row in order_events, except the creation of a draft) is POSTed as JSON to
--     every active endpoint through pg_net, signed with HMAC-SHA256 in the X-Verity-Signature header;
--   * webhook_deliveries logs every payload sent, with its pg_net request id; webhook_delivery_log() joins the HTTP
--     response (status code and body) that pg_net records, which it keeps for about 6 hours;
--   * webhook_ping() sends a test event to one endpoint.
-- pg_net sends requests only after the transaction commits, so status changes inside a rolled-back block (the
-- simulation, the functional tests) log nothing that survives and send nothing.
-- A failure to queue a webhook never blocks the status change: it is caught and logged with the error.

create extension if not exists pg_net with schema extensions;

create table if not exists webhook_endpoints (
  id bigserial primary key,
  url text not null check (url ~ '^https://'),
  description text,
  secret text not null default encode(extensions.gen_random_bytes(24), 'hex'),
  active boolean not null default true,
  created_by uuid default auth.uid() references profiles(id),
  created_at timestamptz not null default now()
);
alter table webhook_endpoints enable row level security;
create policy webhook_endpoints_admin on webhook_endpoints for all using (has_role('admin')) with check (has_role('admin'));

create table if not exists webhook_deliveries (
  id bigserial primary key,
  endpoint_id bigint not null references webhook_endpoints(id) on delete cascade,
  event text not null,
  order_id uuid references orders(id) on delete set null,
  payload jsonb not null,
  signature text,
  request_id bigint,
  error text,
  created_at timestamptz not null default now()
);
alter table webhook_deliveries enable row level security;
create policy webhook_deliveries_admin on webhook_deliveries for select using (has_role('admin'));
create index if not exists webhook_deliveries_endpoint_idx on webhook_deliveries (endpoint_id, id desc);

-- Signs and queues one payload for one endpoint, and logs it.
create or replace function _webhook_send(p_endpoint webhook_endpoints, p_event text, p_order uuid, p_payload jsonb)
returns bigint language plpgsql security definer set search_path = public as $$
declare v_id bigint; v_body jsonb; v_sig text; v_req bigint;
begin
  insert into webhook_deliveries (endpoint_id, event, order_id, payload) values (p_endpoint.id, p_event, p_order, '{}')
    returning id into v_id;
  v_body := p_payload || jsonb_build_object('delivery_id', v_id);
  -- pg_net sends the jsonb body as its text form, so the signature is computed over exactly that text
  v_sig := 'sha256=' || encode(extensions.hmac(v_body::text, p_endpoint.secret, 'sha256'), 'hex');
  begin
    v_req := net.http_post(url := p_endpoint.url, body := v_body,
      headers := jsonb_build_object('Content-Type', 'application/json', 'X-Verity-Event', p_event,
                                    'X-Verity-Delivery', v_id::text, 'X-Verity-Signature', v_sig),
      timeout_milliseconds := 5000);
    update webhook_deliveries set payload = v_body, signature = v_sig, request_id = v_req where id = v_id;
  exception when others then
    update webhook_deliveries set payload = v_body, signature = v_sig, error = sqlerrm where id = v_id;
  end;
  return v_id;
end $$;
revoke all on function _webhook_send(webhook_endpoints, text, uuid, jsonb) from public, anon, authenticated;

create or replace function _webhook_order_event() returns trigger
language plpgsql security definer set search_path = public as $$
declare e webhook_endpoints; v_payload jsonb;
begin
  if new.to_status = 'draft' or not exists (select 1 from webhook_endpoints where active) then return null; end if;
  select jsonb_build_object(
    'event', 'order.status_changed',
    'occurred_at', new.at,
    'order', jsonb_build_object('id', o.id, 'order_no', o.order_no, 'customer', c.name, 'total', o.total,
                                'requested_date', o.requested_date),
    'from_status', new.from_status, 'to_status', new.to_status, 'note', new.note)
    into v_payload
    from orders o join customers c on c.id = o.customer_id where o.id = new.order_id;
  for e in select * from webhook_endpoints where active order by id loop
    perform _webhook_send(e, 'order.status_changed', new.order_id, v_payload);
  end loop;
  return null;
exception when others then
  return null;  -- never block a status change because of a webhook
end $$;

drop trigger if exists webhook_order_event on order_events;
create trigger webhook_order_event after insert on order_events for each row execute function _webhook_order_event();

-- Sends a test event to one endpoint (administrator only).
create or replace function webhook_ping(p_endpoint bigint) returns bigint
language plpgsql security definer set search_path = public as $$
declare e webhook_endpoints;
begin
  perform _require('admin');
  select * into e from webhook_endpoints where id = p_endpoint;
  if e.id is null then perform _err('Webhook not found.'); end if;
  return _webhook_send(e, 'ping', null, jsonb_build_object('event', 'ping', 'occurred_at', now(),
                       'message', 'Test event from Verity'));
end $$;

-- Recent deliveries with the HTTP response pg_net recorded (administrator only).
create or replace function webhook_delivery_log(p_limit int default 50)
returns table (id bigint, endpoint_id bigint, url text, event text, order_no text, created_at timestamptz,
               status_code int, response text, error text, payload jsonb)
language plpgsql security definer set search_path = public as $$
begin
  perform _require('admin');
  return query
  select d.id, d.endpoint_id, e.url, d.event, o.order_no, d.created_at, r.status_code,
         left(r.content, 500), coalesce(d.error, r.error_msg), d.payload
  from webhook_deliveries d join webhook_endpoints e on e.id = d.endpoint_id
  left join orders o on o.id = d.order_id
  left join net._http_response r on r.id = d.request_id
  order by d.id desc limit least(greatest(p_limit, 1), 500);
end $$;
revoke all on function webhook_ping(bigint) from public, anon;
revoke all on function webhook_delivery_log(int) from public, anon;
