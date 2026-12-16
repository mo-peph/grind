create table if not exists public.world_boss_events (
  week_start date primary key,
  max_hp bigint not null check (max_hp > 0),
  current_hp bigint not null check (current_hp between 0 and max_hp),
  ends_at timestamptz not null,
  defeated_at timestamptz,
  rewards_distributed_at timestamptz
);

create table if not exists public.world_boss_participants (
  week_start date not null references public.world_boss_events (week_start) on delete cascade,
  profile_id uuid not null references public.profiles (id) on delete cascade,
  owned_pet_id uuid references public.owned_pets (id) on delete set null,
  pet_name text not null,
  pet_rarity text not null,
  damage_per_hour bigint not null check (damage_per_hour > 0),
  last_damage_at timestamptz not null,
  total_damage bigint not null default 0 check (total_damage >= 0),
  reward_points integer not null default 0 check (reward_points >= 0),
  boss_coin_awarded boolean not null default false,
  primary key (week_start, profile_id)
);

create index if not exists world_boss_participants_leaderboard_idx
  on public.world_boss_participants (week_start, total_damage desc);

alter table public.world_boss_events enable row level security;
alter table public.world_boss_participants enable row level security;
revoke all on public.world_boss_events, public.world_boss_participants
  from public, anon, authenticated;
grant all on public.world_boss_events, public.world_boss_participants
  to service_role;

create or replace function public.world_boss_state(p_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  current_time_at timestamptz := clock_timestamp();
  profile_status text;
  v_week_start date;
  boss_row public.world_boss_events%rowtype;
  participant_row record;
  remaining_hp bigint;
  damage_to_add bigint;
  elapsed_hours numeric;
  current_rank integer := 0;
  reward_amount integer;
  v_points_balance integer;
  v_boss_coin_awarded boolean;
  leaderboard jsonb;
  participant_rank integer;
  user_pet_name text;
  user_damage bigint;
  user_reward_points integer;
  user_boss_coin_awarded boolean;
begin
  select status
  into profile_status
  from public.profiles
  where id = p_user_id;
  if not found or profile_status <> 'approved' then
    raise exception 'Approved account required';
  end if;

  v_week_start := date_trunc('week', current_time_at at time zone 'UTC')::date;
  insert into public.world_boss_events (week_start, max_hp, current_hp, ends_at)
  values (
    v_week_start,
    100000,
    100000,
    (v_week_start::timestamp at time zone 'UTC') + interval '7 days'
  )
  on conflict (week_start) do nothing;

  select *
  into boss_row
  from public.world_boss_events
  where world_boss_events.week_start = v_week_start
  for update;

  remaining_hp := boss_row.current_hp;
  if boss_row.defeated_at is null then
    for participant_row in
      select profile_id, damage_per_hour, last_damage_at
      from public.world_boss_participants
      where world_boss_participants.week_start = v_week_start
        and last_damage_at < least(current_time_at, boss_row.ends_at)
      order by profile_id
      for update
    loop
      elapsed_hours := greatest(
        extract(
          epoch from (
            least(current_time_at, boss_row.ends_at) - participant_row.last_damage_at
          )
        ) / 3600,
        0
      );
      damage_to_add := floor(elapsed_hours * participant_row.damage_per_hour)::bigint;
      if damage_to_add > 0 then
        remaining_hp := greatest(remaining_hp - damage_to_add, 0);
        update public.world_boss_participants
        set total_damage = total_damage + damage_to_add,
            last_damage_at = least(current_time_at, boss_row.ends_at)
        where world_boss_participants.week_start = v_week_start
          and profile_id = participant_row.profile_id;
      end if;
    end loop;

    update public.world_boss_events
    set current_hp = remaining_hp,
        defeated_at = case
          when remaining_hp = 0 then current_time_at
          else null
        end
    where world_boss_events.week_start = v_week_start
    returning * into boss_row;
  end if;

  if boss_row.defeated_at is not null and boss_row.rewards_distributed_at is null then
    for participant_row in
      select profile_id
      from public.world_boss_participants
      where world_boss_participants.week_start = v_week_start
      order by total_damage desc, profile_id
      limit 3
      for update
    loop
      current_rank := current_rank + 1;
      reward_amount := case current_rank
        when 1 then 500
        when 2 then 250
        else 100
      end;

      select profiles.points_balance
      into v_points_balance
      from public.profiles
      where profiles.id = participant_row.profile_id
      for update;

      if not found then
        continue;
      end if;
      if v_points_balance > 2147483647 - reward_amount then
        raise exception 'MochiPoint balance limit reached; World Boss rewards could not be distributed';
      end if;

      update public.profiles
      set points_balance = points_balance + reward_amount
      where id = participant_row.profile_id;

      insert into public.point_transactions (profile_id, amount, note)
      values (
        participant_row.profile_id,
        reward_amount,
        'World Boss rank #' || current_rank::text || ' reward'
      );

      v_boss_coin_awarded := random() < 0.10;
      if v_boss_coin_awarded then
        perform public.add_game_inventory_item(
          participant_row.profile_id,
          'mochi_boss_coin',
          'Mochi Boss Coin',
          'A rare coin awarded for defeating the weekly World Boss. More uses coming soon!',
          1
        );
      end if;

      update public.world_boss_participants
      set reward_points = reward_amount,
          boss_coin_awarded = v_boss_coin_awarded
      where world_boss_participants.week_start = v_week_start
        and profile_id = participant_row.profile_id;
    end loop;

    update public.world_boss_events
    set rewards_distributed_at = current_time_at
    where world_boss_events.week_start = v_week_start;
  end if;

  select
    user_participant.pet_name,
    user_participant.total_damage,
    user_participant.reward_points,
    user_participant.boss_coin_awarded
  into user_pet_name, user_damage, user_reward_points, user_boss_coin_awarded
  from public.world_boss_participants as user_participant
  where user_participant.week_start = v_week_start
    and user_participant.profile_id = p_user_id;

  select ranked.rank
  into participant_rank
  from (
    select profile_id, row_number() over (
      order by total_damage desc, profile_id
    )::integer as rank
    from public.world_boss_participants
    where world_boss_participants.week_start = v_week_start
  ) as ranked
  where ranked.profile_id = p_user_id;

  select coalesce(
    jsonb_agg(
      jsonb_build_object(
        'petName', leaders.pet_name,
        'rarity', leaders.pet_rarity,
        'damage', leaders.total_damage
      )
      order by leaders.total_damage desc, leaders.profile_id
    ),
    '[]'::jsonb
  )
  into leaderboard
  from (
    select profile_id, pet_name, pet_rarity, total_damage
    from public.world_boss_participants
    where world_boss_participants.week_start = v_week_start
    order by total_damage desc, profile_id
    limit 3
  ) as leaders;

  return jsonb_build_object(
    'weekStartsAt', v_week_start,
    'resetsAt', boss_row.ends_at,
    'maxHp', boss_row.max_hp,
    'currentHp', boss_row.current_hp,
    'defeated', boss_row.defeated_at is not null,
    'joined', user_pet_name is not null,
    'petName', user_pet_name,
    'userDamage', coalesce(user_damage, 0),
    'rank', participant_rank,
    'rewardPoints', coalesce(user_reward_points, 0),
    'bossCoinAwarded', coalesce(user_boss_coin_awarded, false),
    'leaderboard', leaderboard
  );
end;
$$;

revoke all on function public.world_boss_state(uuid)
  from public, anon, authenticated;
grant execute on function public.world_boss_state(uuid) to service_role;

create or replace function public.join_world_boss(
  p_user_id uuid,
  p_owned_pet_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  state_result jsonb;
  v_week_start date;
  boss_row public.world_boss_events%rowtype;
  pet_row record;
  current_time_at timestamptz := clock_timestamp();
  damage_rate bigint;
begin
  state_result := public.world_boss_state(p_user_id);
  v_week_start := (state_result ->> 'weekStartsAt')::date;

  select *
  into boss_row
  from public.world_boss_events
  where world_boss_events.week_start = v_week_start
  for update;

  if boss_row.defeated_at is not null then
    raise exception 'The World Boss has already been defeated';
  end if;

  if exists (
    select 1
    from public.world_boss_participants
    where world_boss_participants.week_start = v_week_start
      and profile_id = p_user_id
  ) then
    raise exception 'You already joined this week''s World Boss';
  end if;

  select owned.id, catalog.name, owned.rarity, owned.level, owned.points_per_hour
  into pet_row
  from public.owned_pets as owned
  join public.pet_catalog as catalog on catalog.id = owned.pet_id
  where owned.id = p_owned_pet_id
    and owned.profile_id = p_user_id
    and owned.is_active
  for update of owned;

  if not found then
    raise exception 'Choose an active pet for the World Boss';
  end if;

  damage_rate := floor(100 + pet_row.points_per_hour * 10000 + pet_row.level * 50)::bigint;

  insert into public.world_boss_participants
    (week_start, profile_id, owned_pet_id, pet_name, pet_rarity,
     damage_per_hour, last_damage_at)
  values
    (v_week_start, p_user_id, p_owned_pet_id, pet_row.name, pet_row.rarity,
     damage_rate, current_time_at);

  return public.world_boss_state(p_user_id);
end;
$$;

revoke all on function public.join_world_boss(uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.join_world_boss(uuid, uuid) to service_role;
