alter table public.owned_pets
  add column if not exists earnings_boost_until timestamptz;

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
      'withdrawal_slip',
      'syringe_sss',
      'syringe_s',
      'syringe_a',
      'syringe_b',
      'syringe_c',
      'syringe_d',
      'mochi_bun'
    )
  );

create or replace function public.accrue_active_pet_points(p_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  profile_status text;
  current_balance integer;
  pet_row record;
  current_time_at timestamptz;
  elapsed_hours numeric;
  boosted_elapsed_hours numeric;
  accumulated numeric;
  earned_by_pet numeric;
  total_earned numeric := 0;
  fractional_balance numeric(20, 16);
  credited integer := 0;
  new_balance integer;
begin
  select status, points_balance
  into profile_status, current_balance
  from public.profiles
  where id = p_user_id
  for update;

  if not found or profile_status <> 'approved' then
    raise exception 'Approved account required';
  end if;

  current_time_at := clock_timestamp();

  for pet_row in
    select id, fractional_points, points_per_hour, last_points_accrual_at,
           earnings_boost_until
    from public.owned_pets
    where profile_id = p_user_id and is_active
    order by id
    for update
  loop
    elapsed_hours := greatest(
      extract(epoch from (current_time_at - pet_row.last_points_accrual_at)) / 3600,
      0
    );
    boosted_elapsed_hours := greatest(
      extract(
        epoch from (
          least(
            current_time_at,
            coalesce(pet_row.earnings_boost_until, pet_row.last_points_accrual_at)
          ) - pet_row.last_points_accrual_at
        )
      ) / 3600,
      0
    );
    accumulated := pet_row.fractional_points +
      elapsed_hours * pet_row.points_per_hour +
      boosted_elapsed_hours * pet_row.points_per_hour;
    earned_by_pet := floor(accumulated);
    total_earned := total_earned + earned_by_pet;

    update public.owned_pets
    set fractional_points = accumulated - earned_by_pet,
        last_points_accrual_at = current_time_at,
        earnings_boost_until = case
          when earnings_boost_until <= current_time_at then null
          else earnings_boost_until
        end
    where id = pet_row.id;
  end loop;

  credited := least(total_earned, 2147483647 - current_balance)::integer;
  if credited > 0 then
    update public.profiles
    set points_balance = points_balance + credited
    where id = p_user_id
    returning points_balance into new_balance;

    insert into public.point_transactions (profile_id, amount, note)
    values (p_user_id, credited, 'Passive Mochipet earnings');
  else
    new_balance := current_balance;
  end if;

  select coalesce(sum(fractional_points), 0)
  into fractional_balance
  from public.owned_pets
  where profile_id = p_user_id;

  return jsonb_build_object(
    'earned', credited,
    'balance', new_balance,
    'fractional', fractional_balance
  );
end;
$$;

revoke all on function public.accrue_active_pet_points(uuid)
  from public, anon, authenticated;
grant execute on function public.accrue_active_pet_points(uuid) to service_role;

create or replace function public.hatch_incubated_egg(
  p_user_id uuid,
  p_incubation_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  incubation_row record;
  common_pet record;
  owned_pet_id uuid;
begin
  perform 1 from public.profiles
  where id = p_user_id and status = 'approved'
  for update;
  if not found then
    raise exception 'Approved account required';
  end if;

  select id, completes_at, hatched_at
  into incubation_row
  from public.pet_incubations
  where id = p_incubation_id and profile_id = p_user_id
  for update;

  if not found then
    raise exception 'Incubation not found';
  end if;
  if incubation_row.hatched_at is not null then
    raise exception 'This egg has already hatched';
  end if;
  if incubation_row.completes_at > clock_timestamp() then
    raise exception 'The egg is still incubating';
  end if;

  select id, name, image_key
  into common_pet
  from public.pet_catalog
  where rarity = 'common' and is_active
  order by random()
  limit 1
  for update;

  if not found then
    raise exception 'No common pets are available';
  end if;

  insert into public.owned_pets
    (profile_id, pet_id, rarity, points_per_hour)
  values
    (p_user_id, common_pet.id, 'common', 0.003)
  returning id into owned_pet_id;

  update public.pet_incubations
  set hatched_at = clock_timestamp()
  where id = incubation_row.id;

  return jsonb_build_object(
    'ownedPetId', owned_pet_id,
    'petName', common_pet.name,
    'imageKey', common_pet.image_key,
    'rarity', 'common'
  );
end;
$$;

revoke all on function public.hatch_incubated_egg(uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.hatch_incubated_egg(uuid, uuid) to service_role;

create or replace function public.hatch_egg_with_syringe(
  p_user_id uuid,
  p_syringe_type text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  target_rarity text;
  target_rate numeric(12, 8);
  random_pet record;
  owned_pet_id uuid;
begin
  perform 1 from public.profiles
  where id = p_user_id and status = 'approved'
  for update;
  if not found then
    raise exception 'Approved account required';
  end if;

  case p_syringe_type
    when 'syringe_sss' then
      target_rarity := 'godly';
      target_rate := 0.06;
    when 'syringe_s' then
      target_rarity := 'mythical';
      target_rate := 0.045;
    when 'syringe_a' then
      target_rarity := 'epic';
      target_rate := 0.015;
    when 'syringe_b' then
      target_rarity := 'rare';
      target_rate := 0.009;
    when 'syringe_c' then
      target_rarity := 'uncommon';
      target_rate := 0.006;
    when 'syringe_d' then
      target_rarity := 'common';
      target_rate := 0.003;
    else
      raise exception 'Invalid syringe type';
  end case;

  perform public.consume_game_inventory_item(p_user_id, 'common_egg', 1);
  perform public.consume_game_inventory_item(p_user_id, p_syringe_type, 1);

  select id, name, image_key
  into random_pet
  from public.pet_catalog
  where rarity = target_rarity and is_active
  order by random()
  limit 1
  for update;

  if not found then
    raise exception 'No pets of that rarity are available';
  end if;

  insert into public.owned_pets
    (profile_id, pet_id, rarity, points_per_hour)
  values
    (p_user_id, random_pet.id, target_rarity, target_rate)
  returning id into owned_pet_id;

  return jsonb_build_object(
    'ownedPetId', owned_pet_id,
    'petName', random_pet.name,
    'imageKey', random_pet.image_key,
    'rarity', target_rarity
  );
end;
$$;

revoke all on function public.hatch_egg_with_syringe(uuid, text)
  from public, anon, authenticated;
grant execute on function public.hatch_egg_with_syringe(uuid, text)
  to service_role;

create or replace function public.use_mochi_bun(
  p_user_id uuid,
  p_owned_pet_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  pet_name text;
  current_boost_until timestamptz;
  new_boost_until timestamptz;
begin
  perform 1 from public.profiles
  where id = p_user_id and status = 'approved'
  for update;
  if not found then
    raise exception 'Approved account required';
  end if;

  perform public.accrue_active_pet_points(p_user_id);

  select catalog.name, owned.earnings_boost_until
  into pet_name, current_boost_until
  from public.owned_pets as owned
  join public.pet_catalog as catalog on catalog.id = owned.pet_id
  where owned.id = p_owned_pet_id
    and owned.profile_id = p_user_id
    and owned.is_active
  for update of owned;

  if not found then
    raise exception 'Choose an active pet';
  end if;

  perform public.consume_game_inventory_item(p_user_id, 'mochi_bun', 1);

  new_boost_until := greatest(
    coalesce(current_boost_until, clock_timestamp()),
    clock_timestamp()
  ) + interval '20 minutes';

  update public.owned_pets
  set earnings_boost_until = new_boost_until
  where id = p_owned_pet_id and profile_id = p_user_id;

  return jsonb_build_object(
    'petName', pet_name,
    'boostUntil', new_boost_until
  );
end;
$$;

revoke all on function public.use_mochi_bun(uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.use_mochi_bun(uuid, uuid) to service_role;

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
      item_description := 'Use a syringe to hatch a pet instantly, or incubate it normally.';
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
    when 'syringe_sss' then
      item_name := 'Syringe (SSS)';
      item_description := 'Instantly hatch a Common Egg into a random Godly pet.';
    when 'syringe_s' then
      item_name := 'Syringe (S)';
      item_description := 'Instantly hatch a Common Egg into a random Mythical pet.';
    when 'syringe_a' then
      item_name := 'Syringe (A)';
      item_description := 'Instantly hatch a Common Egg into a random Epic pet.';
    when 'syringe_b' then
      item_name := 'Syringe (B)';
      item_description := 'Instantly hatch a Common Egg into a random Rare pet.';
    when 'syringe_c' then
      item_name := 'Syringe (C)';
      item_description := 'Instantly hatch a Common Egg into a random Uncommon pet.';
    when 'syringe_d' then
      item_name := 'Syringe (D)';
      item_description := 'Instantly hatch a Common Egg into a random Common pet.';
    when 'mochi_bun' then
      item_name := 'Mochi Bun';
      item_description := 'Double one active pet''s earnings for 20 minutes.';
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
