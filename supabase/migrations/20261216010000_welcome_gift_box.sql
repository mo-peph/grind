alter table public.profiles
  add column if not exists welcome_gift_awarded_at timestamptz;

update public.profiles
set welcome_gift_awarded_at = coalesce(welcome_gift_awarded_at, created_at)
where status in ('approved', 'banned');

create or replace function public.admin_award_welcome_gift(
  p_user_id uuid,
  p_admin_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  member_row record;
  admin_profile record;
  new_quantity integer;
begin
  select role, status
  into admin_profile
  from public.profiles
  where id = p_admin_id;

  if not found or admin_profile.role <> 'admin' or admin_profile.status <> 'approved' then
    raise exception 'Approved administrator required';
  end if;

  select role, status, welcome_gift_awarded_at
  into member_row
  from public.profiles
  where id = p_user_id
  for update;

  if not found or member_row.role <> 'user' or member_row.status <> 'approved' then
    raise exception 'Approved member account required';
  end if;

  if member_row.welcome_gift_awarded_at is not null then
    return jsonb_build_object('awarded', false);
  end if;

  update public.profiles
  set welcome_gift_awarded_at = clock_timestamp()
  where id = p_user_id;

  insert into public.inventory_items
    (profile_id, item_type, quantity, name, description)
  values (
    p_user_id,
    'welcome_gift_box',
    1,
    'Welcome Gift Box',
    'Contains a Common Egg, an A-rank Syringe, 10 Mochi Buns, 5 Moon Crystals, and 2 random Common pets.'
  )
  on conflict (profile_id, item_type) do update
    set quantity = public.inventory_items.quantity + 1,
        name = excluded.name,
        description = excluded.description,
        updated_at = clock_timestamp()
  returning quantity into new_quantity;

  return jsonb_build_object('awarded', true, 'quantity', new_quantity);
end;
$$;

revoke all on function public.admin_award_welcome_gift(uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.admin_award_welcome_gift(uuid, uuid)
  to service_role;

create or replace function public.open_welcome_gift_box(p_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  profile_status text;
  gift_quantity integer;
  random_pet record;
  pet_names text[] := array[]::text[];
  pet_index integer;
begin
  select status
  into profile_status
  from public.profiles
  where id = p_user_id
  for update;

  if not found or profile_status <> 'approved' then
    raise exception 'Approved account required';
  end if;

  select quantity
  into gift_quantity
  from public.inventory_items
  where profile_id = p_user_id
    and item_type = 'welcome_gift_box'
  for update;

  if not found or gift_quantity < 1 then
    raise exception 'No Welcome Gift Box in inventory';
  end if;

  perform 1
  from public.pet_catalog
  where rarity = 'common'
  limit 1;
  if not found then
    raise exception 'No common pets are available';
  end if;

  update public.inventory_items
  set quantity = quantity - 1,
      updated_at = clock_timestamp()
  where profile_id = p_user_id
    and item_type = 'welcome_gift_box';

  perform public.add_game_inventory_item(
    p_user_id,
    'common_egg',
    'Common Egg',
    'Use a Syringe to hatch a pet instantly, or incubate it normally.',
    1
  );
  perform public.add_game_inventory_item(
    p_user_id,
    'syringe_a',
    'Syringe (A)',
    'Instantly hatch a Common Egg into a random Epic pet.',
    1
  );
  perform public.add_game_inventory_item(
    p_user_id,
    'mochi_bun',
    'Mochi Bun',
    'Double one active pet''s earnings for 20 minutes.',
    10
  );
  perform public.add_game_inventory_item(
    p_user_id,
    'moon_crystal',
    'Moon Crystal',
    'A rare crystal used in advanced crafting.',
    5
  );

  for pet_index in 1..2 loop
    select id, name
    into random_pet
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
      (p_user_id, random_pet.id, 'common', 0.003);

    pet_names := array_append(pet_names, random_pet.name);
  end loop;

  return jsonb_build_object(
    'egg', 1,
    'syringe', 'syringe_a',
    'mochiBuns', 10,
    'moonCrystals', 5,
    'pets', to_jsonb(pet_names)
  );
end;
$$;

revoke all on function public.open_welcome_gift_box(uuid)
  from public, anon, authenticated;
grant execute on function public.open_welcome_gift_box(uuid)
  to service_role;
