alter table public.pet_catalog
  add column if not exists price_referral_coins integer not null default 0,
  add column if not exists price_withdrawal_slips integer not null default 0;

alter table public.pet_catalog
  drop constraint if exists pet_catalog_price_points_check,
  drop constraint if exists pet_catalog_multi_currency_price_check;
alter table public.pet_catalog
  add constraint pet_catalog_multi_currency_price_check check (
    price_points >= 0
    and price_referral_coins >= 0
    and price_withdrawal_slips >= 0
    and (price_points > 0 or price_referral_coins > 0 or price_withdrawal_slips > 0)
  );

alter table public.shop_items
  add column if not exists price_referral_coins integer not null default 0,
  add column if not exists price_withdrawal_slips integer not null default 0;

alter table public.shop_items
  drop constraint if exists shop_items_price_points_check,
  drop constraint if exists shop_items_multi_currency_price_check;
alter table public.shop_items
  add constraint shop_items_multi_currency_price_check check (
    price_points >= 0
    and price_referral_coins >= 0
    and price_withdrawal_slips >= 0
    and (price_points > 0 or price_referral_coins > 0 or price_withdrawal_slips > 0)
  );

create or replace function public.purchase_pet(
  p_user_id uuid,
  p_pet_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  profile_status text;
  current_balance integer;
  current_coins integer;
  available_slips integer := 0;
  pet_name text;
  pet_rarity text;
  pet_rate numeric(12, 8);
  pet_price integer;
  pet_coin_price integer;
  pet_slip_price integer;
  pet_stock integer;
  new_balance integer;
  new_coins integer;
  owned_pet_id uuid;
begin
  select status, points_balance, referral_coins
  into profile_status, current_balance, current_coins
  from public.profiles
  where id = p_user_id
  for update;

  if not found or profile_status <> 'approved' then
    raise exception 'Approved account required';
  end if;

  select name, rarity, points_per_hour, price_points, price_referral_coins,
         price_withdrawal_slips, stock
  into pet_name, pet_rarity, pet_rate, pet_price, pet_coin_price,
       pet_slip_price, pet_stock
  from public.pet_catalog
  where id = p_pet_id and is_active
  for update;

  if not found then
    raise exception 'Pet is not available';
  end if;
  if pet_stock < 1 then
    raise exception 'This pet is out of stock';
  end if;
  if current_balance < pet_price then
    raise exception 'Not enough MochiPoints';
  end if;
  if current_coins < pet_coin_price then
    raise exception 'Not enough Referral Coins';
  end if;

  if pet_slip_price > 0 then
    select quantity
    into available_slips
    from public.inventory_items
    where profile_id = p_user_id and item_type = 'withdrawal_slip'
    for update;
    if not found then
      available_slips := 0;
    end if;
    if available_slips < pet_slip_price then
      raise exception 'Not enough Withdrawal Slips';
    end if;
  end if;

  update public.profiles
  set points_balance = points_balance - pet_price,
      referral_coins = referral_coins - pet_coin_price
  where id = p_user_id
  returning points_balance, referral_coins into new_balance, new_coins;

  if pet_slip_price > 0 then
    update public.inventory_items
    set quantity = quantity - pet_slip_price,
        updated_at = clock_timestamp()
    where profile_id = p_user_id and item_type = 'withdrawal_slip';
  end if;

  update public.pet_catalog
  set stock = stock - 1, updated_at = clock_timestamp()
  where id = p_pet_id;

  insert into public.owned_pets (profile_id, pet_id, rarity, points_per_hour)
  values (p_user_id, p_pet_id, pet_rarity, pet_rate)
  returning id into owned_pet_id;

  if pet_price > 0 then
    insert into public.point_transactions (profile_id, amount, note)
    values (p_user_id, -pet_price, 'Pet purchase: ' || pet_name);
  end if;

  return jsonb_build_object(
    'ownedPetId', owned_pet_id,
    'balance', new_balance,
    'referralCoins', new_coins,
    'withdrawalSlips', available_slips - pet_slip_price,
    'stock', pet_stock - 1
  );
end;
$$;

revoke all on function public.purchase_pet(uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.purchase_pet(uuid, uuid) to service_role;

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
  current_coins integer;
  available_slips integer := 0;
  shop_item public.shop_items%rowtype;
  new_balance integer;
  new_coins integer;
  new_stock integer;
begin
  select status, points_balance, referral_coins
  into profile_status, current_balance, current_coins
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
  if current_coins < shop_item.price_referral_coins then
    raise exception 'Not enough Referral Coins';
  end if;

  if shop_item.price_withdrawal_slips > 0 then
    select quantity
    into available_slips
    from public.inventory_items
    where profile_id = p_user_id and item_type = 'withdrawal_slip'
    for update;
    if not found then
      available_slips := 0;
    end if;
    if available_slips < shop_item.price_withdrawal_slips then
      raise exception 'Not enough Withdrawal Slips';
    end if;
  end if;

  update public.profiles
  set points_balance = points_balance - shop_item.price_points,
      referral_coins = referral_coins - shop_item.price_referral_coins
  where id = p_user_id
  returning points_balance, referral_coins into new_balance, new_coins;

  if shop_item.price_withdrawal_slips > 0 then
    update public.inventory_items
    set quantity = quantity - shop_item.price_withdrawal_slips,
        updated_at = clock_timestamp()
    where profile_id = p_user_id and item_type = 'withdrawal_slip';
  end if;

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

  if shop_item.price_points > 0 then
    insert into public.point_transactions (profile_id, amount, note)
    values (p_user_id, -shop_item.price_points, 'Shop item purchase: ' || shop_item.name);
  end if;

  return jsonb_build_object(
    'balance', new_balance,
    'referralCoins', new_coins,
    'withdrawalSlips', available_slips - shop_item.price_withdrawal_slips,
    'stock', new_stock,
    'itemType', shop_item.item_type,
    'name', shop_item.name
  );
end;
$$;

revoke all on function public.purchase_shop_item(uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.purchase_shop_item(uuid, uuid) to service_role;
