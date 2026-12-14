create table if not exists public.withdrawal_requests (
  id uuid primary key default gen_random_uuid(),
  profile_id uuid not null references public.profiles (id) on delete cascade,
  amount_pesos integer not null check (amount_pesos in (500, 1000)),
  gcash_name text not null check (char_length(gcash_name) between 2 and 80),
  gcash_number text not null check (gcash_number ~ '^09[0-9]{9}$'),
  status text not null default 'pending'
    check (status in ('pending', 'approved', 'paid', 'rejected')),
  created_at timestamptz not null default now(),
  reviewed_at timestamptz,
  paid_at timestamptz,
  reviewed_by uuid references auth.users (id) on delete set null
);

create index if not exists withdrawal_requests_profile_created_idx
  on public.withdrawal_requests (profile_id, created_at desc);
create index if not exists withdrawal_requests_status_created_idx
  on public.withdrawal_requests (status, created_at asc);
create unique index if not exists withdrawal_requests_one_pending_per_profile_idx
  on public.withdrawal_requests (profile_id)
  where status = 'pending';

alter table public.withdrawal_requests enable row level security;
revoke all on public.withdrawal_requests from anon, authenticated;
grant all on public.withdrawal_requests to service_role;

create or replace function public.buy_withdrawal_slips(
  p_user_id uuid,
  p_bundle integer
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  profile_status text;
  current_coins integer;
  coin_cost integer;
  slip_count integer;
  new_coin_balance integer;
begin
  if p_bundle = 1 then
    coin_cost := 3;
    slip_count := 1;
  elsif p_bundle = 2 then
    coin_cost := 5;
    slip_count := 2;
  else
    raise exception 'Choose a one- or two-slip bundle';
  end if;

  select status, referral_coins
  into profile_status, current_coins
  from public.profiles
  where id = p_user_id
  for update;

  if not found or profile_status <> 'approved' then
    raise exception 'Approved account required';
  end if;
  if current_coins < coin_cost then
    raise exception 'Not enough Referral Coins';
  end if;

  update public.profiles
  set referral_coins = referral_coins - coin_cost
  where id = p_user_id
  returning referral_coins into new_coin_balance;

  insert into public.inventory_items
    (profile_id, item_type, quantity, name, description)
  values (
    p_user_id,
    'withdrawal_slip',
    slip_count,
    'Withdrawal Slip',
    'Required for a GCash withdrawal request.'
  )
  on conflict (profile_id, item_type) do update
    set quantity = public.inventory_items.quantity + excluded.quantity,
        updated_at = clock_timestamp();

  return jsonb_build_object(
    'slips', slip_count,
    'referralCoins', new_coin_balance
  );
end;
$$;

revoke all on function public.buy_withdrawal_slips(uuid, integer)
  from public, anon, authenticated;
grant execute on function public.buy_withdrawal_slips(uuid, integer)
  to service_role;

create or replace function public.create_withdrawal_request(
  p_user_id uuid,
  p_amount_pesos integer,
  p_gcash_name text,
  p_gcash_number text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  profile_status text;
  points_balance integer;
  available_slips integer;
  normalized_name text := btrim(coalesce(p_gcash_name, ''));
  normalized_number text := regexp_replace(btrim(coalesce(p_gcash_number, '')), '[ -]', '', 'g');
  request_id uuid;
begin
  if p_amount_pesos not in (500, 1000) then
    raise exception 'Choose a ₱500 or ₱1,000 withdrawal';
  end if;
  if char_length(normalized_name) < 2 or char_length(normalized_name) > 80 then
    raise exception 'Enter the GCash account name';
  end if;
  if normalized_number ~ '^\+639[0-9]{9}$' then
    normalized_number := '0' || substring(normalized_number from 4);
  end if;
  if normalized_number !~ '^09[0-9]{9}$' then
    raise exception 'Enter a valid 11-digit GCash mobile number';
  end if;

  select status, public.profiles.points_balance
  into profile_status, points_balance
  from public.profiles
  where id = p_user_id
  for update;
  if not found or profile_status <> 'approved' then
    raise exception 'Approved account required';
  end if;
  if exists (
    select 1
    from public.withdrawal_requests
    where profile_id = p_user_id
      and status = 'pending'
  ) then
    raise exception 'You already have a pending withdrawal request';
  end if;
  if points_balance < p_amount_pesos then
    raise exception 'Not enough MochiPoints for this withdrawal';
  end if;

  select quantity
  into available_slips
  from public.inventory_items
  where profile_id = p_user_id
    and item_type = 'withdrawal_slip';
  if not found or available_slips < p_amount_pesos / 500 then
    raise exception 'Not enough withdrawal slips for this request';
  end if;

  insert into public.withdrawal_requests
    (profile_id, amount_pesos, gcash_name, gcash_number)
  values
    (p_user_id, p_amount_pesos, normalized_name, normalized_number)
  returning id into request_id;

  return jsonb_build_object(
    'id', request_id,
    'amountPesos', p_amount_pesos,
    'status', 'pending'
  );
end;
$$;

revoke all on function public.create_withdrawal_request(uuid, integer, text, text)
  from public, anon, authenticated;
grant execute on function public.create_withdrawal_request(uuid, integer, text, text)
  to service_role;

create or replace function public.review_withdrawal_request(
  p_request_id uuid,
  p_admin_id uuid,
  p_action text
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  admin_profile record;
  request_row record;
  member_row record;
  slip_count integer;
  new_balance integer;
  required_slips integer;
begin
  if p_action not in ('approve', 'reject', 'paid') then
    raise exception 'Unknown withdrawal action';
  end if;

  select role, status
  into admin_profile
  from public.profiles
  where id = p_admin_id;
  if not found or admin_profile.role <> 'admin' or admin_profile.status <> 'approved' then
    raise exception 'Approved administrator required';
  end if;

  select *
  into request_row
  from public.withdrawal_requests
  where id = p_request_id
  for update;
  if not found then
    raise exception 'Withdrawal request not found';
  end if;

  if p_action = 'reject' then
    if request_row.status <> 'pending' then
      raise exception 'Only pending withdrawal requests can be rejected';
    end if;
    update public.withdrawal_requests
    set status = 'rejected',
        reviewed_at = clock_timestamp(),
        reviewed_by = p_admin_id
    where id = p_request_id;
    return jsonb_build_object('status', 'rejected', 'deducted', false);
  end if;

  if p_action = 'paid' then
    if request_row.status <> 'approved' then
      raise exception 'Approve the withdrawal before marking it paid';
    end if;
    update public.withdrawal_requests
    set status = 'paid',
        paid_at = clock_timestamp()
    where id = p_request_id;
    return jsonb_build_object('status', 'paid', 'deducted', false);
  end if;

  if request_row.status <> 'pending' then
    raise exception 'Only pending withdrawal requests can be approved';
  end if;

  required_slips := request_row.amount_pesos / 500;
  select points_balance, status, role
  into member_row
  from public.profiles
  where id = request_row.profile_id
  for update;
  if not found or member_row.status <> 'approved' or member_row.role <> 'user' then
    raise exception 'Approved member account required';
  end if;
  if member_row.points_balance < request_row.amount_pesos then
    raise exception 'Member does not have enough MochiPoints to approve this withdrawal';
  end if;

  select quantity
  into slip_count
  from public.inventory_items
  where profile_id = request_row.profile_id
    and item_type = 'withdrawal_slip'
  for update;
  if not found or slip_count < required_slips then
    raise exception 'Member does not have enough withdrawal slips to approve this request';
  end if;

  update public.profiles
  set points_balance = points_balance - request_row.amount_pesos
  where id = request_row.profile_id
  returning points_balance into new_balance;

  update public.inventory_items
  set quantity = quantity - required_slips,
      updated_at = clock_timestamp()
  where profile_id = request_row.profile_id
    and item_type = 'withdrawal_slip';

  insert into public.point_transactions (profile_id, amount, note, added_by)
  values (
    request_row.profile_id,
    -request_row.amount_pesos,
    'GCash withdrawal approved',
    p_admin_id
  );

  update public.withdrawal_requests
  set status = 'approved',
      reviewed_at = clock_timestamp(),
      reviewed_by = p_admin_id
  where id = p_request_id;

  return jsonb_build_object(
    'status', 'approved',
    'deducted', true,
    'points', request_row.amount_pesos,
    'slips', required_slips,
    'balance', new_balance
  );
end;
$$;

revoke all on function public.review_withdrawal_request(uuid, uuid, text)
  from public, anon, authenticated;
grant execute on function public.review_withdrawal_request(uuid, uuid, text)
  to service_role;
