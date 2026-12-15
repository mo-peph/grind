alter table public.shop_items
  add column if not exists item_type text;

update public.shop_items
set is_active = false,
    updated_at = clock_timestamp()
where item_type is null;

alter table public.shop_items
  drop constraint if exists shop_items_item_type_check;
alter table public.shop_items
  add constraint shop_items_item_type_check check (
    item_type is null or item_type in (
      'referred_common_gift_box',
      'egg_shell',
      'soft_leaf',
      'cotton_boll',
      'sweet_berry',
      'driftwood',
      'moon_crystal',
      'common_egg',
      'basic_incubator',
      'cozy_incubator',
      'advanced_incubator',
      'mochi_treat',
      'grooming_brush',
      'decor_soft_bed',
      'decor_plush_toy',
      'decor_star_lamp',
      'withdrawal_slip'
    )
  );

create unique index if not exists shop_items_item_type_unique_idx
  on public.shop_items (item_type)
  where item_type is not null;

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
  where id = p_shop_item_id and is_active and item_type is not null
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

  insert into public.inventory_items
    (profile_id, item_type, quantity, name, description)
  values
    (p_user_id, shop_item.item_type, 1, shop_item.name, shop_item.description)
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
    'itemType', shop_item.item_type,
    'name', shop_item.name
  );
end;
$$;

revoke all on function public.purchase_shop_item(uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.purchase_shop_item(uuid, uuid)
  to service_role;

create or replace function public.admin_grant_member_item(
  p_user_id uuid,
  p_item_type text,
  p_quantity integer,
  p_admin_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  admin_status text;
  target_status text;
  target_role text;
  item_name text;
  item_description text;
  new_quantity integer;
begin
  if p_quantity < 1 or p_quantity > 100 then
    raise exception 'Grant quantity must be between 1 and 100';
  end if;

  select status, role into admin_status, target_role
  from public.profiles
  where id = p_admin_id
  for update;
  if not found or admin_status <> 'approved' or target_role <> 'admin' then
    raise exception 'Approved administrator required';
  end if;

  select status, role into target_status, target_role
  from public.profiles
  where id = p_user_id
  for update;
  if not found or target_status <> 'approved' or target_role not in ('user', 'admin') then
    raise exception 'Approved account not found';
  end if;

  case p_item_type
    when 'referred_common_gift_box' then
      item_name := 'Referred Gift Box';
      item_description := 'Random common pet when open';
    when 'egg_shell' then
      item_name := 'Egg Shell';
      item_description := 'A sturdy shell fragment. Collect three to craft a Common Egg.';
    when 'soft_leaf' then
      item_name := 'Soft Leaf';
      item_description := 'Found on a Mochipet expedition.';
    when 'cotton_boll' then
      item_name := 'Cotton Boll';
      item_description := 'Found on a Mochipet expedition.';
    when 'sweet_berry' then
      item_name := 'Sweet Berry';
      item_description := 'Found on a Mochipet expedition.';
    when 'driftwood' then
      item_name := 'Driftwood';
      item_description := 'Found on a Mochipet expedition.';
    when 'moon_crystal' then
      item_name := 'Moon Crystal';
      item_description := 'A rare crystal used in advanced crafting.';
    when 'common_egg' then
      item_name := 'Common Egg';
      item_description := 'Incubate it to hatch a random Common pet.';
    when 'basic_incubator' then
      item_name := 'Basic Incubator';
      item_description := 'A simple incubator. Hatches an egg in 48 hours.';
    when 'cozy_incubator' then
      item_name := 'Cozy Incubator';
      item_description := 'A warm incubator. Hatches an egg in 24 hours.';
    when 'advanced_incubator' then
      item_name := 'Advanced Incubator';
      item_description := 'A crystal-powered incubator. Hatches an egg in 12 hours.';
    when 'mochi_treat' then
      item_name := 'Mochi Treat';
      item_description := 'Give a treat to one of your pets to increase its affection.';
    when 'grooming_brush' then
      item_name := 'Grooming Brush';
      item_description := 'Brush one of your pets to increase its affection.';
    when 'decor_soft_bed' then
      item_name := 'Soft Pet Bed';
      item_description := 'Equip this cozy bed in your Mochipets home.';
    when 'decor_plush_toy' then
      item_name := 'Plush Toy';
      item_description := 'Equip this playful toy in your Mochipets home.';
    when 'decor_star_lamp' then
      item_name := 'Star Lamp';
      item_description := 'Equip this twinkling lamp in your Mochipets home.';
    when 'withdrawal_slip' then
      item_name := 'Withdrawal Slip';
      item_description := 'Required for a GCash withdrawal request.';
    else
      raise exception 'Choose an existing item type';
  end case;

  insert into public.inventory_items
    (profile_id, item_type, quantity, name, description)
  values
    (p_user_id, p_item_type, p_quantity, item_name, item_description)
  on conflict (profile_id, item_type) do update
    set quantity = public.inventory_items.quantity + excluded.quantity,
        name = excluded.name,
        description = excluded.description,
        updated_at = clock_timestamp()
  returning quantity into new_quantity;

  return jsonb_build_object(
    'itemName', item_name,
    'quantity', new_quantity
  );
end;
$$;

revoke all on function public.admin_grant_member_item(uuid, text, integer, uuid)
  from public, anon, authenticated;
grant execute on function public.admin_grant_member_item(uuid, text, integer, uuid)
  to service_role;
