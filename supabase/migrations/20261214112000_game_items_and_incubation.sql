alter table public.owned_pets
  add column if not exists affection integer not null default 0;

alter table public.owned_pets
  drop constraint if exists owned_pets_affection_check;
alter table public.owned_pets
  add constraint owned_pets_affection_check check (affection between 0 and 100);

create table if not exists public.pet_expeditions (
  id uuid primary key default gen_random_uuid(),
  profile_id uuid not null references public.profiles (id) on delete cascade,
  owned_pet_id uuid not null references public.owned_pets (id) on delete cascade,
  started_at timestamptz not null default now(),
  completes_at timestamptz not null,
  claimed_at timestamptz
);

create unique index if not exists pet_expeditions_one_unclaimed_per_profile_idx
  on public.pet_expeditions (profile_id)
  where claimed_at is null;
create index if not exists pet_expeditions_profile_started_idx
  on public.pet_expeditions (profile_id, started_at desc);

create table if not exists public.pet_incubations (
  id uuid primary key default gen_random_uuid(),
  profile_id uuid not null references public.profiles (id) on delete cascade,
  incubator_type text not null check (
    incubator_type in ('basic_incubator', 'cozy_incubator', 'advanced_incubator')
  ),
  started_at timestamptz not null default now(),
  completes_at timestamptz not null,
  hatched_at timestamptz
);

create unique index if not exists pet_incubations_one_unhatched_per_profile_idx
  on public.pet_incubations (profile_id)
  where hatched_at is null;
create index if not exists pet_incubations_profile_started_idx
  on public.pet_incubations (profile_id, started_at desc);

create table if not exists public.pet_home_decor (
  profile_id uuid not null references public.profiles (id) on delete cascade,
  slot text not null check (slot in ('bed', 'toy', 'room')),
  item_type text not null check (
    item_type in ('decor_soft_bed', 'decor_plush_toy', 'decor_star_lamp')
  ),
  equipped_at timestamptz not null default now(),
  primary key (profile_id, slot)
);

alter table public.pet_expeditions enable row level security;
alter table public.pet_incubations enable row level security;
alter table public.pet_home_decor enable row level security;

revoke all on public.pet_expeditions, public.pet_incubations, public.pet_home_decor
  from anon, authenticated;
grant select on public.pet_expeditions, public.pet_incubations, public.pet_home_decor
  to authenticated;
grant all on public.pet_expeditions, public.pet_incubations, public.pet_home_decor
  to service_role;

drop policy if exists "Users can view their expeditions" on public.pet_expeditions;
create policy "Users can view their expeditions"
  on public.pet_expeditions for select to authenticated
  using ((select auth.uid()) = profile_id);

drop policy if exists "Users can view their incubations" on public.pet_incubations;
create policy "Users can view their incubations"
  on public.pet_incubations for select to authenticated
  using ((select auth.uid()) = profile_id);

drop policy if exists "Users can view their home decor" on public.pet_home_decor;
create policy "Users can view their home decor"
  on public.pet_home_decor for select to authenticated
  using ((select auth.uid()) = profile_id);

create or replace function public.add_game_inventory_item(
  p_user_id uuid,
  p_item_type text,
  p_name text,
  p_description text,
  p_quantity integer default 1
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  new_quantity integer;
begin
  if p_quantity < 1 then
    raise exception 'Invalid item quantity';
  end if;

  insert into public.inventory_items
    (profile_id, item_type, quantity, name, description)
  values
    (p_user_id, p_item_type, p_quantity, p_name, p_description)
  on conflict (profile_id, item_type) do update
    set quantity = public.inventory_items.quantity + excluded.quantity,
        name = excluded.name,
        description = excluded.description,
        updated_at = clock_timestamp()
  returning quantity into new_quantity;

  return new_quantity;
end;
$$;

create or replace function public.consume_game_inventory_item(
  p_user_id uuid,
  p_item_type text,
  p_quantity integer default 1
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  current_quantity integer;
begin
  if p_quantity < 1 then
    raise exception 'Invalid item quantity';
  end if;

  select quantity into current_quantity
  from public.inventory_items
  where profile_id = p_user_id and item_type = p_item_type
  for update;

  if not found or current_quantity < p_quantity then
    raise exception 'Not enough crafting materials';
  end if;

  update public.inventory_items
  set quantity = quantity - p_quantity,
      updated_at = clock_timestamp()
  where profile_id = p_user_id and item_type = p_item_type
  returning quantity into current_quantity;

  return current_quantity;
end;
$$;

revoke all on function public.add_game_inventory_item(uuid, text, text, text, integer)
  from public, anon, authenticated;
revoke all on function public.consume_game_inventory_item(uuid, text, integer)
  from public, anon, authenticated;
grant execute on function public.add_game_inventory_item(uuid, text, text, text, integer)
  to service_role;
grant execute on function public.consume_game_inventory_item(uuid, text, integer)
  to service_role;

create or replace function public.craft_game_item(
  p_user_id uuid,
  p_recipe text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  ingredient_types text[];
  ingredient_quantities integer[];
  output_type text;
  output_name text;
  output_description text;
  ingredient_index integer;
  new_quantity integer;
begin
  perform 1 from public.profiles
  where id = p_user_id and status = 'approved'
  for update;
  if not found then
    raise exception 'Approved account required';
  end if;

  case p_recipe
    when 'common_egg' then
      ingredient_types := array['egg_shell'];
      ingredient_quantities := array[3];
      output_type := 'common_egg';
      output_name := 'Common Egg';
      output_description := 'Crafted from three egg shells. Incubate it to hatch a random Common pet.';
    when 'basic_incubator' then
      ingredient_types := array['cotton_boll', 'driftwood'];
      ingredient_quantities := array[2, 1];
      output_type := 'basic_incubator';
      output_name := 'Basic Incubator';
      output_description := 'A simple incubator. Hatches an egg in 48 hours.';
    when 'cozy_incubator' then
      ingredient_types := array['cotton_boll', 'soft_leaf'];
      ingredient_quantities := array[3, 2];
      output_type := 'cozy_incubator';
      output_name := 'Cozy Incubator';
      output_description := 'A warm incubator. Hatches an egg in 24 hours.';
    when 'advanced_incubator' then
      ingredient_types := array['moon_crystal', 'cotton_boll'];
      ingredient_quantities := array[3, 2];
      output_type := 'advanced_incubator';
      output_name := 'Advanced Incubator';
      output_description := 'A crystal-powered incubator. Hatches an egg in 12 hours.';
    when 'mochi_treat' then
      ingredient_types := array['sweet_berry', 'soft_leaf'];
      ingredient_quantities := array[1, 1];
      output_type := 'mochi_treat';
      output_name := 'Mochi Treat';
      output_description := 'Give a treat to one of your pets to increase its affection.';
    when 'grooming_brush' then
      ingredient_types := array['driftwood', 'cotton_boll'];
      ingredient_quantities := array[1, 2];
      output_type := 'grooming_brush';
      output_name := 'Grooming Brush';
      output_description := 'Brush one of your pets to increase its affection.';
    when 'decor_soft_bed' then
      ingredient_types := array['cotton_boll', 'soft_leaf'];
      ingredient_quantities := array[3, 2];
      output_type := 'decor_soft_bed';
      output_name := 'Soft Pet Bed';
      output_description := 'Equip this cozy bed in your Mochipets home.';
    when 'decor_plush_toy' then
      ingredient_types := array['cotton_boll', 'sweet_berry'];
      ingredient_quantities := array[2, 2];
      output_type := 'decor_plush_toy';
      output_name := 'Plush Toy';
      output_description := 'Equip this playful toy in your Mochipets home.';
    when 'decor_star_lamp' then
      ingredient_types := array['moon_crystal', 'driftwood'];
      ingredient_quantities := array[2, 1];
      output_type := 'decor_star_lamp';
      output_name := 'Star Lamp';
      output_description := 'Equip this twinkling lamp in your Mochipets home.';
    else
      raise exception 'Unknown crafting recipe';
  end case;

  for ingredient_index in 1..array_length(ingredient_types, 1) loop
    perform public.consume_game_inventory_item(
      p_user_id,
      ingredient_types[ingredient_index],
      ingredient_quantities[ingredient_index]
    );
  end loop;

  new_quantity := public.add_game_inventory_item(
    p_user_id,
    output_type,
    output_name,
    output_description,
    1
  );

  return jsonb_build_object(
    'itemType', output_type,
    'itemName', output_name,
    'quantity', new_quantity
  );
end;
$$;

revoke all on function public.craft_game_item(uuid, text) from public, anon, authenticated;
grant execute on function public.craft_game_item(uuid, text) to service_role;

create or replace function public.care_for_owned_pet(
  p_user_id uuid,
  p_owned_pet_id uuid,
  p_item_type text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  affection_gain integer;
  pet_affection integer;
begin
  perform 1 from public.profiles
  where id = p_user_id and status = 'approved'
  for update;
  if not found then
    raise exception 'Approved account required';
  end if;

  affection_gain := case p_item_type
    when 'mochi_treat' then 5
    when 'grooming_brush' then 10
    else null
  end;
  if affection_gain is null then
    raise exception 'This item cannot be used for pet care';
  end if;

  select affection into pet_affection
  from public.owned_pets
  where id = p_owned_pet_id and profile_id = p_user_id
  for update;

  if not found then
    raise exception 'Pet does not belong to this account';
  end if;
  if pet_affection >= 100 then
    raise exception 'This pet is already fully cared for';
  end if;

  perform public.consume_game_inventory_item(p_user_id, p_item_type, 1);
  update public.owned_pets
  set affection = least(100, affection + affection_gain)
  where id = p_owned_pet_id and profile_id = p_user_id
  returning affection into pet_affection;

  return jsonb_build_object('affection', pet_affection);
end;
$$;

revoke all on function public.care_for_owned_pet(uuid, uuid, text)
  from public, anon, authenticated;
grant execute on function public.care_for_owned_pet(uuid, uuid, text) to service_role;

create or replace function public.equip_home_decor(
  p_user_id uuid,
  p_item_type text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  decor_slot text;
  item_name text;
  previous_item_type text;
  previous_name text;
begin
  perform 1 from public.profiles
  where id = p_user_id and status = 'approved'
  for update;
  if not found then
    raise exception 'Approved account required';
  end if;

  case p_item_type
    when 'decor_soft_bed' then
      decor_slot := 'bed';
      item_name := 'Soft Pet Bed';
    when 'decor_plush_toy' then
      decor_slot := 'toy';
      item_name := 'Plush Toy';
    when 'decor_star_lamp' then
      decor_slot := 'room';
      item_name := 'Star Lamp';
    else
      raise exception 'This item cannot be equipped';
  end case;

  perform public.consume_game_inventory_item(p_user_id, p_item_type, 1);
  select item_type into previous_item_type
  from public.pet_home_decor
  where profile_id = p_user_id and slot = decor_slot
  for update;

  if previous_item_type is not null then
    previous_name := case previous_item_type
      when 'decor_soft_bed' then 'Soft Pet Bed'
      when 'decor_plush_toy' then 'Plush Toy'
      when 'decor_star_lamp' then 'Star Lamp'
    end;
    perform public.add_game_inventory_item(
      p_user_id,
      previous_item_type,
      previous_name,
      'Unequipped home decoration.',
      1
    );
  end if;

  insert into public.pet_home_decor (profile_id, slot, item_type)
  values (p_user_id, decor_slot, p_item_type)
  on conflict (profile_id, slot) do update
    set item_type = excluded.item_type,
        equipped_at = clock_timestamp();

  return jsonb_build_object('slot', decor_slot, 'itemName', item_name);
end;
$$;

revoke all on function public.equip_home_decor(uuid, text) from public, anon, authenticated;
grant execute on function public.equip_home_decor(uuid, text) to service_role;

create or replace function public.start_pet_expedition(
  p_user_id uuid,
  p_owned_pet_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  expedition_id uuid;
  started_time timestamptz;
  completes_time timestamptz;
begin
  perform 1 from public.profiles
  where id = p_user_id and status = 'approved'
  for update;
  if not found then
    raise exception 'Approved account required';
  end if;

  if exists (
    select 1 from public.pet_expeditions
    where profile_id = p_user_id and claimed_at is null
  ) then
    raise exception 'Claim your current expedition before starting another';
  end if;

  perform 1 from public.owned_pets
  where id = p_owned_pet_id and profile_id = p_user_id and not is_active
  for update;
  if not found then
    raise exception 'Choose an idle pet for an expedition';
  end if;

  started_time := clock_timestamp();
  completes_time := started_time + interval '4 hours';
  insert into public.pet_expeditions
    (profile_id, owned_pet_id, started_at, completes_at)
  values (p_user_id, p_owned_pet_id, started_time, completes_time)
  returning id into expedition_id;

  return jsonb_build_object(
    'expeditionId', expedition_id,
    'startedAt', started_time,
    'completesAt', completes_time
  );
end;
$$;

revoke all on function public.start_pet_expedition(uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.start_pet_expedition(uuid, uuid) to service_role;

create or replace function public.claim_pet_expedition(
  p_user_id uuid,
  p_expedition_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  expedition_row record;
  secondary_item text;
  secondary_name text;
  bonus_item text;
  bonus_name text;
  expedition_affection integer;
  reward_description text;
  moon_crystals integer := 0;
  bonus_quantity integer;
  rewards jsonb;
begin
  perform 1 from public.profiles
  where id = p_user_id and status = 'approved'
  for update;
  if not found then
    raise exception 'Approved account required';
  end if;

  select id, owned_pet_id, completes_at, claimed_at
  into expedition_row
  from public.pet_expeditions
  where id = p_expedition_id and profile_id = p_user_id
  for update;

  if not found then
    raise exception 'Expedition not found';
  end if;
  if expedition_row.claimed_at is not null then
    raise exception 'Expedition reward already claimed';
  end if;
  if expedition_row.completes_at > clock_timestamp() then
    raise exception 'Your pet is still exploring';
  end if;

  select affection into expedition_affection
  from public.owned_pets
  where id = expedition_row.owned_pet_id and profile_id = p_user_id
  for update;

  secondary_item := case floor(random() * 3)::integer
    when 0 then 'soft_leaf'
    when 1 then 'cotton_boll'
    else 'sweet_berry'
  end;
  secondary_name := case secondary_item
    when 'soft_leaf' then 'Soft Leaf'
    when 'cotton_boll' then 'Cotton Boll'
    else 'Sweet Berry'
  end;
  bonus_item := case floor(random() * 3)::integer
    when 0 then 'soft_leaf'
    when 1 then 'cotton_boll'
    else 'driftwood'
  end;
  bonus_name := case bonus_item
    when 'soft_leaf' then 'Soft Leaf'
    when 'cotton_boll' then 'Cotton Boll'
    else 'Driftwood'
  end;
  bonus_quantity := 1 + floor(random() * 2)::integer;
  reward_description := 'Found on a Mochipet expedition.';

  perform public.add_game_inventory_item(
    p_user_id,
    'egg_shell',
    'Egg Shell',
    'A sturdy shell fragment. Collect three to craft a Common Egg.',
    1
  );
  perform public.add_game_inventory_item(
    p_user_id,
    secondary_item,
    secondary_name,
    reward_description,
    2
  );
  perform public.add_game_inventory_item(
    p_user_id,
    bonus_item,
    bonus_name,
    reward_description,
    bonus_quantity
  );

  if random() < 0.10 + expedition_affection::numeric / 1000 then
    moon_crystals := 1;
    perform public.add_game_inventory_item(
      p_user_id,
      'moon_crystal',
      'Moon Crystal',
      'A rare crystal used in advanced crafting.',
      moon_crystals
    );
  end if;

  update public.pet_expeditions
  set claimed_at = clock_timestamp()
  where id = expedition_row.id;

  rewards := jsonb_build_array(
    jsonb_build_object('name', 'Egg Shell', 'quantity', 1),
    jsonb_build_object('name', secondary_name, 'quantity', 2),
    jsonb_build_object('name', bonus_name, 'quantity', bonus_quantity)
  );
  if moon_crystals > 0 then
    rewards := rewards || jsonb_build_array(
      jsonb_build_object('name', 'Moon Crystal', 'quantity', moon_crystals)
    );
  end if;

  return jsonb_build_object(
    'rewards', rewards,
    'moonCrystalFound', moon_crystals > 0
  );
end;
$$;

revoke all on function public.claim_pet_expedition(uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.claim_pet_expedition(uuid, uuid) to service_role;

create or replace function public.start_egg_incubation(
  p_user_id uuid,
  p_incubator_type text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  incubation_id uuid;
  incubation_duration interval;
  started_time timestamptz;
  completes_time timestamptz;
begin
  perform 1 from public.profiles
  where id = p_user_id and status = 'approved'
  for update;
  if not found then
    raise exception 'Approved account required';
  end if;

  incubation_duration := case p_incubator_type
    when 'basic_incubator' then interval '48 hours'
    when 'cozy_incubator' then interval '24 hours'
    when 'advanced_incubator' then interval '12 hours'
    else null
  end;
  if incubation_duration is null then
    raise exception 'Choose a valid incubator';
  end if;

  if exists (
    select 1 from public.pet_incubations
    where profile_id = p_user_id and hatched_at is null
  ) then
    raise exception 'Hatch or collect your current egg before starting another';
  end if;

  perform public.consume_game_inventory_item(p_user_id, 'common_egg', 1);
  perform public.consume_game_inventory_item(p_user_id, p_incubator_type, 1);
  started_time := clock_timestamp();
  completes_time := started_time + incubation_duration;

  insert into public.pet_incubations
    (profile_id, incubator_type, started_at, completes_at)
  values (p_user_id, p_incubator_type, started_time, completes_time)
  returning id into incubation_id;

  return jsonb_build_object(
    'incubationId', incubation_id,
    'incubatorType', p_incubator_type,
    'startedAt', started_time,
    'completesAt', completes_time
  );
end;
$$;

revoke all on function public.start_egg_incubation(uuid, text)
  from public, anon, authenticated;
grant execute on function public.start_egg_incubation(uuid, text) to service_role;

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
    (p_user_id, common_pet.id, 'common', 0.00003)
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

create or replace function public.prevent_expedition_pet_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if pg_trigger_depth() > 1
    or not exists (select 1 from public.profiles where id = old.profile_id) then
    if tg_op = 'DELETE' then
      return old;
    end if;
    return new;
  end if;

  if exists (
    select 1
    from public.pet_expeditions
    where owned_pet_id = old.id and claimed_at is null
  ) then
    if tg_op = 'DELETE' then
      raise exception 'Claim your pet expedition before changing this pet';
    end if;
    if new.is_active or new.rarity is distinct from old.rarity then
      raise exception 'Claim your pet expedition before changing this pet';
    end if;
  end if;

  if tg_op = 'DELETE' then
    return old;
  end if;
  return new;
end;
$$;

revoke all on function public.prevent_expedition_pet_change()
  from public, anon, authenticated;

drop trigger if exists owned_pets_expedition_guard on public.owned_pets;
create trigger owned_pets_expedition_guard
  before update of is_active, rarity or delete on public.owned_pets
  for each row execute function public.prevent_expedition_pet_change();
