create table if not exists public.shop_items (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(name) between 1 and 80),
  description text not null default '' check (char_length(description) <= 300),
  price_points integer not null check (price_points > 0),
  stock integer not null default 0 check (stock >= 0),
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table public.shop_items enable row level security;
revoke all on public.shop_items from anon, authenticated;
grant select on public.shop_items to authenticated;
grant all on public.shop_items to service_role;

drop policy if exists "Authenticated users can view active shop items"
  on public.shop_items;
create policy "Authenticated users can view active shop items"
  on public.shop_items
  for select
  to authenticated
  using (is_active);

create or replace function public.purchase_shop_item(
  p_user_id uuid,
  p_shop_item_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  profile_status text;
  current_balance integer;
  shop_item public.shop_items%rowtype;
  new_balance integer;
  new_stock integer;
  inventory_type text;
begin
  select status, points_balance
  into profile_status, current_balance
  from public.profiles
  where id = p_user_id
  for update;

  if not found or profile_status <> 'approved' then
    raise exception 'Approved account required';
  end if;

  select *
  into shop_item
  from public.shop_items
  where id = p_shop_item_id and is_active
  for update;

  if not found then
    raise exception 'Shop item is not available';
  end if;
  if shop_item.stock < 1 then
    raise exception 'This item is out of stock';
  end if;
  if current_balance < shop_item.price_points then
    raise exception 'Not enough MochiPoints';
  end if;

  update public.profiles
  set points_balance = points_balance - shop_item.price_points
  where id = p_user_id
  returning points_balance into new_balance;

  update public.shop_items
  set stock = stock - 1,
      updated_at = clock_timestamp()
  where id = shop_item.id
  returning stock into new_stock;

  inventory_type := 'shop_item_' || shop_item.id::text;
  insert into public.inventory_items
    (profile_id, item_type, quantity, name, description)
  values
    (p_user_id, inventory_type, 1, shop_item.name, shop_item.description)
  on conflict (profile_id, item_type) do update
    set quantity = public.inventory_items.quantity + 1,
        name = excluded.name,
        description = excluded.description,
        updated_at = clock_timestamp();

  insert into public.point_transactions (profile_id, amount, note)
  values (p_user_id, -shop_item.price_points, 'Shop item purchase: ' || shop_item.name);

  return jsonb_build_object(
    'balance', new_balance,
    'stock', new_stock,
    'itemType', inventory_type,
    'name', shop_item.name
  );
end;
$$;

revoke all on function public.purchase_shop_item(uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.purchase_shop_item(uuid, uuid)
  to service_role;
