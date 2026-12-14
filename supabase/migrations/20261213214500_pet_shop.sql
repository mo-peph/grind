alter table public.point_transactions
  drop constraint if exists point_transactions_amount_check;
alter table public.point_transactions
  drop constraint if exists point_transactions_amount_nonzero_check;
alter table public.point_transactions
  add constraint point_transactions_amount_nonzero_check check (amount <> 0);

create index if not exists point_transactions_profile_created_idx
  on public.point_transactions (profile_id, created_at desc);

create table if not exists public.pet_catalog (
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(name) between 1 and 80),
  description text not null default '' check (char_length(description) <= 300),
  image_key text not null check (image_key in ('cat', 'puppy', 'bunny')),
  price_points integer not null check (price_points > 0),
  stock integer not null default 0 check (stock >= 0),
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table public.pet_catalog enable row level security;
revoke all on public.pet_catalog from anon, authenticated;
grant select on public.pet_catalog to authenticated;
grant all on public.pet_catalog to service_role;

drop policy if exists "Authenticated users can view pet catalog"
  on public.pet_catalog;
create policy "Authenticated users can view pet catalog"
  on public.pet_catalog
  for select
  to authenticated
  using (true);

create table if not exists public.owned_pets (
  id uuid primary key default gen_random_uuid(),
  profile_id uuid not null references public.profiles (id) on delete cascade,
  pet_id uuid not null references public.pet_catalog (id) on delete restrict,
  is_active boolean not null default false,
  purchased_at timestamptz not null default now()
);

create index if not exists owned_pets_profile_purchased_idx
  on public.owned_pets (profile_id, purchased_at desc);
create unique index if not exists owned_pets_one_active_per_profile_idx
  on public.owned_pets (profile_id)
  where is_active;

alter table public.owned_pets enable row level security;
revoke all on public.owned_pets from anon, authenticated;
grant select on public.owned_pets to authenticated;
grant all on public.owned_pets to service_role;

drop policy if exists "Users can view their own pets" on public.owned_pets;
create policy "Users can view their own pets"
  on public.owned_pets
  for select
  to authenticated
  using ((select auth.uid()) = profile_id);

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
  pet_name text;
  pet_price integer;
  pet_stock integer;
  new_balance integer;
  owned_pet_id uuid;
begin
  select status, points_balance
  into profile_status, current_balance
  from public.profiles
  where id = p_user_id
  for update;

  if not found or profile_status <> 'approved' then
    raise exception 'Approved account required';
  end if;

  select name, price_points, stock
  into pet_name, pet_price, pet_stock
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

  update public.profiles
  set points_balance = points_balance - pet_price
  where id = p_user_id
  returning points_balance into new_balance;

  update public.pet_catalog
  set stock = stock - 1, updated_at = now()
  where id = p_pet_id;

  insert into public.owned_pets (profile_id, pet_id)
  values (p_user_id, p_pet_id)
  returning id into owned_pet_id;

  insert into public.point_transactions (profile_id, amount, note)
  values (p_user_id, -pet_price, 'Pet purchase: ' || pet_name);

  return jsonb_build_object(
    'ownedPetId', owned_pet_id,
    'balance', new_balance,
    'stock', pet_stock - 1
  );
end;
$$;

revoke all on function public.purchase_pet(uuid, uuid) from public, anon, authenticated;
grant execute on function public.purchase_pet(uuid, uuid) to service_role;

create or replace function public.activate_owned_pet(
  p_user_id uuid,
  p_owned_pet_id uuid
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  profile_status text;
  activated_pet_id uuid;
begin
  select status
  into profile_status
  from public.profiles
  where id = p_user_id
  for update;

  if not found or profile_status <> 'approved' then
    raise exception 'Approved account required';
  end if;

  update public.owned_pets
  set is_active = false
  where profile_id = p_user_id and is_active;

  update public.owned_pets
  set is_active = true
  where id = p_owned_pet_id and profile_id = p_user_id
  returning id into activated_pet_id;

  if not found then
    raise exception 'Pet does not belong to this account';
  end if;

  return activated_pet_id;
end;
$$;

revoke all on function public.activate_owned_pet(uuid, uuid) from public, anon, authenticated;
grant execute on function public.activate_owned_pet(uuid, uuid) to service_role;
