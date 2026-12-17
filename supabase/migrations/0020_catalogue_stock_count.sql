-- Customers see how much stock is available (17 December 2026), so they know what they can order.
--
-- Before: get_catalogue returned only a status (in stock, low stock, out of stock) and an exact count only when
-- stock was at or below low_stock_warn_qty. Now it also returns
--   * available: on hand minus stock already reserved for other orders (never below 0), and
--   * can_order: the most this customer can order now, the smaller of available and the product's max_qty. When it is
--     below min_qty the product cannot be ordered at the moment.
-- stock_status and only_left are kept unchanged for compatibility. The return type changes, so the function is
-- dropped and created again with the same permissions (signed-in users only).

drop function if exists public.get_catalogue();

create function public.get_catalogue()
 returns table(id uuid, sku text, name text, unit text, price numeric, min_qty integer, max_qty integer,
               stock_status text, only_left integer, available integer, can_order integer)
 language sql
 stable security definer
 set search_path to 'public'
as $function$
  select p.id, p.sku, p.name, p.unit, p.price, p.min_qty, p.max_qty,
         case when p.on_hand - p.reserved <= 0 then 'out_of_stock'
              when p.on_hand - p.reserved <= setting_num('low_stock_warn_qty') then 'low_stock'
              else 'in_stock' end,
         (case when p.on_hand - p.reserved > 0 and p.on_hand - p.reserved <= setting_num('low_stock_warn_qty')
              then p.on_hand - p.reserved end)::int,
         greatest(p.on_hand - p.reserved, 0)::int,
         least(greatest(p.on_hand - p.reserved, 0), p.max_qty)::int
  from products p
  where p.active and has_role('customer','ops','finance','warehouse','admin')
  order by p.name
$function$;

revoke all on function public.get_catalogue() from public, anon;
grant execute on function public.get_catalogue() to authenticated, service_role;
