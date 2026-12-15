create or replace function public.open_referred_gift_box(p_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  profile_status text;
  gift_quantity integer;
  common_pet record;
  owned_pet_id uuid;
begin
  select status
  into profile_status
  from public.profiles
  where id = p_user_id;

  if not found or profile_status <> 'approved' then
    raise exception 'Approved account required';
  end if;

  select quantity
  into gift_quantity
  from public.inventory_items
  where profile_id = p_user_id
    and item_type = 'referred_common_gift_box'
  for update;

  if not found or gift_quantity < 1 then
    raise exception 'No referred gift box in inventory';
  end if;

  select id, name, image_key
  into common_pet
  from public.pet_catalog
  where rarity = 'common'
  order by random()
  limit 1
  for update;

  if not found then
    raise exception 'No common pets are available';
  end if;

  update public.inventory_items
  set quantity = quantity - 1,
      updated_at = clock_timestamp()
  where profile_id = p_user_id
    and item_type = 'referred_common_gift_box';

  insert into public.owned_pets
    (profile_id, pet_id, rarity, points_per_hour)
  values
    (p_user_id, common_pet.id, 'common', 0.003)
  returning id into owned_pet_id;

  return jsonb_build_object(
    'ownedPetId', owned_pet_id,
    'petName', common_pet.name,
    'imageKey', common_pet.image_key,
    'rarity', 'common'
  );
end;
$$;

revoke all on function public.open_referred_gift_box(uuid)
  from public, anon, authenticated;
grant execute on function public.open_referred_gift_box(uuid) to service_role;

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
  where rarity = 'common'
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
  where rarity = target_rarity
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
