alter table public.world_boss_events
  add column if not exists normal_attack_enabled boolean not null default true,
  add column if not exists normal_attack_interval_minutes integer not null default 30,
  add column if not exists normal_attack_base_damage_percent integer not null default 50,
  add column if not exists normal_attack_min_damage_percent integer not null default 20,
  add column if not exists earthquake_enabled boolean not null default true,
  add column if not exists earthquake_trigger_percent integer not null default 50,
  add column if not exists earthquake_base_damage_percent integer not null default 100,
  add column if not exists earthquake_min_damage_percent integer not null default 50;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'world_boss_attack_interval_check'
      and conrelid = 'public.world_boss_events'::regclass
  ) then
    alter table public.world_boss_events
      add constraint world_boss_attack_interval_check
      check (normal_attack_interval_minutes between 1 and 1440);
  end if;
  if not exists (
    select 1 from pg_constraint
    where conname = 'world_boss_attack_damage_percent_check'
      and conrelid = 'public.world_boss_events'::regclass
  ) then
    alter table public.world_boss_events
      add constraint world_boss_attack_damage_percent_check
      check (
        normal_attack_min_damage_percent between 1 and 100
        and normal_attack_base_damage_percent between normal_attack_min_damage_percent and 100
      );
  end if;
  if not exists (
    select 1 from pg_constraint
    where conname = 'world_boss_earthquake_percent_check'
      and conrelid = 'public.world_boss_events'::regclass
  ) then
    alter table public.world_boss_events
      add constraint world_boss_earthquake_percent_check
      check (
        earthquake_trigger_percent between 1 and 100
        and earthquake_min_damage_percent between 1 and 100
        and earthquake_base_damage_percent between earthquake_min_damage_percent and 100
      );
  end if;
end;
$$;

create or replace function public.apply_world_boss_normal_attack(
  p_week_start date,
  p_attacked_at timestamptz,
  p_force boolean
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  boss_row public.world_boss_events%rowtype;
  target_fighter record;
  boss_damage integer;
  new_fighter_hp integer;
begin
  select *
  into boss_row
  from public.world_boss_events
  where week_start = p_week_start
  for update;

  if not found then
    raise exception 'Current World Boss could not be loaded';
  end if;
  if boss_row.defeated_at is not null then
    if p_force then
      raise exception 'Cannot attack with a defeated World Boss';
    end if;
    return;
  end if;
  if not p_force and not boss_row.normal_attack_enabled then
    return;
  end if;

  select id, defense, max_hp, current_hp
  into target_fighter
  from public.world_boss_fighters
  where week_start = p_week_start
    and current_hp > 0
  order by random()
  limit 1
  for update;

  if not found then
    if p_force then
      raise exception 'No living raid pet is available for the boss attack';
    end if;
    return;
  end if;

  boss_damage := greatest(
    1,
    ceil(
      target_fighter.max_hp
        * greatest(
          boss_row.normal_attack_min_damage_percent::numeric / 100,
          boss_row.normal_attack_base_damage_percent::numeric / 100
            - target_fighter.defense::numeric / 200
        )
    )::integer
  );
  new_fighter_hp := greatest(0, target_fighter.current_hp - boss_damage);

  update public.world_boss_fighters
  set current_hp = new_fighter_hp,
      fainted_at = case
        when new_fighter_hp = 0 then p_attacked_at
        else null
      end
  where id = target_fighter.id;
end;
$$;

revoke all on function public.apply_world_boss_normal_attack(date, timestamptz, boolean)
  from public, anon, authenticated;
grant execute on function public.apply_world_boss_normal_attack(date, timestamptz, boolean)
  to service_role;

create or replace function public.apply_world_boss_earthquake(
  p_week_start date,
  p_triggered_at timestamptz,
  p_force boolean
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  boss_row public.world_boss_events%rowtype;
  fighter_row record;
  boss_damage integer;
  new_fighter_hp integer;
begin
  select *
  into boss_row
  from public.world_boss_events
  where week_start = p_week_start
  for update;

  if not found then
    raise exception 'Current World Boss could not be loaded';
  end if;
  if boss_row.earthquake_triggered_at is not null then
    if p_force then
      raise exception 'Earthquake has already been used this week';
    end if;
    return;
  end if;
  if p_force and boss_row.defeated_at is not null then
    raise exception 'Cannot use Earthquake after the World Boss is defeated';
  end if;
  if p_force and not exists (
    select 1
    from public.world_boss_fighters
    where week_start = p_week_start
      and current_hp > 0
  ) then
    raise exception 'No living raid pet is available for Earthquake';
  end if;
  if not p_force and (
    not boss_row.earthquake_enabled
    or boss_row.current_hp::numeric
      > boss_row.max_hp::numeric * boss_row.earthquake_trigger_percent / 100
  ) then
    return;
  end if;

  update public.world_boss_events
  set earthquake_triggered_at = p_triggered_at
  where week_start = p_week_start;

  for fighter_row in
    select id, defense, max_hp, current_hp
    from public.world_boss_fighters
    where week_start = p_week_start
      and current_hp > 0
    order by id
    for update
  loop
    boss_damage := greatest(
      1,
      ceil(
        fighter_row.max_hp
          * greatest(
            boss_row.earthquake_min_damage_percent::numeric / 100,
            boss_row.earthquake_base_damage_percent::numeric / 100
              - fighter_row.defense::numeric / 100
          )
      )::integer
    );
    new_fighter_hp := greatest(0, fighter_row.current_hp - boss_damage);
    update public.world_boss_fighters
    set current_hp = new_fighter_hp,
        fainted_at = case
          when new_fighter_hp = 0 then p_triggered_at
          else null
        end
    where id = fighter_row.id;
  end loop;
end;
$$;

revoke all on function public.apply_world_boss_earthquake(date, timestamptz, boolean)
  from public, anon, authenticated;
grant execute on function public.apply_world_boss_earthquake(date, timestamptz, boolean)
  to service_role;

create or replace function public.trigger_world_boss_earthquake(
  p_week_start date,
  p_triggered_at timestamptz
)
returns void
language sql
security definer
set search_path = ''
as $$
  select public.apply_world_boss_earthquake(p_week_start, p_triggered_at, false);
$$;

revoke all on function public.trigger_world_boss_earthquake(date, timestamptz)
  from public, anon, authenticated;
grant execute on function public.trigger_world_boss_earthquake(date, timestamptz)
  to service_role;

create or replace function public.world_boss_state(p_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  current_time_at timestamptz := clock_timestamp();
  simulation_until timestamptz;
  profile_status text;
  v_week_start date;
  boss_row public.world_boss_events%rowtype;
  target_fighter record;
  current_rank integer := 0;
  reward_amount integer;
  v_points_balance integer;
  v_boss_coin_awarded boolean;
  participant_rank integer;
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
  insert into public.world_boss_events (
    week_start,
    max_hp,
    current_hp,
    ends_at,
    next_attack_at
  )
  values (
    v_week_start,
    100000,
    100000,
    (v_week_start::timestamp at time zone 'UTC') + interval '7 days',
    current_time_at + interval '30 minutes'
  )
  on conflict (week_start) do nothing;

  select *
  into boss_row
  from public.world_boss_events
  where world_boss_events.week_start = v_week_start
  for update;

  simulation_until := least(current_time_at, boss_row.ends_at);
  while boss_row.defeated_at is null
    and boss_row.next_attack_at <= simulation_until
  loop
    perform public.accrue_world_boss_pet_damage(
      v_week_start,
      boss_row.next_attack_at
    );

    select *
    into boss_row
    from public.world_boss_events
    where week_start = v_week_start;

    perform public.trigger_world_boss_earthquake(
      v_week_start,
      boss_row.next_attack_at
    );

    select *
    into boss_row
    from public.world_boss_events
    where week_start = v_week_start;

    if boss_row.defeated_at is not null then
      exit;
    end if;

    perform public.apply_world_boss_normal_attack(
      v_week_start,
      boss_row.next_attack_at,
      false
    );

    update public.world_boss_events
    set next_attack_at = boss_row.next_attack_at
      + make_interval(mins => boss_row.normal_attack_interval_minutes)
    where week_start = v_week_start
    returning * into boss_row;
  end loop;

  if boss_row.defeated_at is null then
    perform public.accrue_world_boss_pet_damage(v_week_start, simulation_until);

    select *
    into boss_row
    from public.world_boss_events
    where week_start = v_week_start;

    perform public.trigger_world_boss_earthquake(v_week_start, simulation_until);

    select *
    into boss_row
    from public.world_boss_events
    where week_start = v_week_start;
  end if;

  if boss_row.defeated_at is not null and boss_row.rewards_distributed_at is null then
    for target_fighter in
      select profile_id
      from public.world_boss_participants
      where week_start = v_week_start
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
      where profiles.id = target_fighter.profile_id
      for update;

      if not found then
        continue;
      end if;
      if v_points_balance > 2147483647 - reward_amount then
        raise exception 'MochiPoint balance limit reached; World Boss rewards could not be distributed';
      end if;

      update public.profiles
      set points_balance = points_balance + reward_amount
      where id = target_fighter.profile_id;

      insert into public.point_transactions (profile_id, amount, note)
      values (
        target_fighter.profile_id,
        reward_amount,
        'World Boss rank #' || current_rank::text || ' reward'
      );

      v_boss_coin_awarded := random() < 0.10;
      if v_boss_coin_awarded then
        perform public.add_game_inventory_item(
          target_fighter.profile_id,
          'mochi_boss_coin',
          'Mochi Boss Coin',
          'A rare coin awarded for defeating the weekly World Boss. More uses coming soon!',
          1
        );
      end if;

      update public.world_boss_participants
      set reward_points = reward_amount,
          boss_coin_awarded = v_boss_coin_awarded
      where week_start = v_week_start
        and profile_id = target_fighter.profile_id;
    end loop;

    update public.world_boss_events
    set rewards_distributed_at = current_time_at
    where week_start = v_week_start;
  end if;

  select
    participant.total_damage,
    participant.reward_points,
    participant.boss_coin_awarded
  into user_damage, user_reward_points, user_boss_coin_awarded
  from public.world_boss_participants as participant
  where participant.week_start = v_week_start
    and participant.profile_id = p_user_id;

  select ranked.rank
  into participant_rank
  from (
    select profile_id, row_number() over (
      order by total_damage desc, profile_id
    )::integer as rank
    from public.world_boss_participants
    where week_start = v_week_start
  ) as ranked
  where ranked.profile_id = p_user_id;

  return jsonb_build_object(
    'weekStartsAt', v_week_start,
    'resetsAt', boss_row.ends_at,
    'nextAttackAt', boss_row.next_attack_at,
    'maxHp', boss_row.max_hp,
    'currentHp', boss_row.current_hp,
    'earthquakeTriggered', boss_row.earthquake_triggered_at is not null,
    'defeated', boss_row.defeated_at is not null,
    'joined', exists (
      select 1
      from public.world_boss_fighters as fighter
      where fighter.week_start = v_week_start
        and fighter.profile_id = p_user_id
        and fighter.current_hp > 0
    ),
    'userDamage', coalesce(user_damage, 0),
    'rank', participant_rank,
    'rewardPoints', coalesce(user_reward_points, 0),
    'bossCoinAwarded', coalesce(user_boss_coin_awarded, false),
    'userPets', coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'ownedPetId', fighter.owned_pet_id,
          'petName', fighter.pet_name,
          'rarity', fighter.pet_rarity,
          'attack', fighter.attack,
          'defense', fighter.defense,
          'maxHp', fighter.max_hp,
          'currentHp', fighter.current_hp,
          'damage', fighter.total_damage,
          'fainted', fighter.current_hp = 0
        )
        order by fighter.total_damage desc, fighter.id
      )
      from public.world_boss_fighters as fighter
      where fighter.week_start = v_week_start
        and fighter.profile_id = p_user_id
    ), '[]'::jsonb),
    'availablePets', coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'ownedPetId', owned.id,
          'petName', catalog.name,
          'rarity', owned.rarity,
          'attack', stats.attack,
          'defense', stats.defense,
          'maxHp', stats.max_hp
        )
        order by catalog.name, owned.id
      )
      from public.owned_pets as owned
      join public.pet_catalog as catalog on catalog.id = owned.pet_id
      cross join lateral public.world_boss_pet_combat_stats(
        owned.rarity,
        owned.points_per_hour,
        owned.level
      ) as stats
      where owned.profile_id = p_user_id
        and owned.is_active
        and boss_row.defeated_at is null
        and not exists (
          select 1
          from public.world_boss_fighters as used_fighter
          where used_fighter.week_start = v_week_start
            and used_fighter.profile_id = p_user_id
            and used_fighter.owned_pet_id = owned.id
        )
        and not exists (
          select 1
          from public.world_boss_fighters as living_fighter
          where living_fighter.week_start = v_week_start
            and living_fighter.profile_id = p_user_id
            and living_fighter.current_hp > 0
        )
    ), '[]'::jsonb),
    'leaderboard', coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'profileId', leaders.profile_id,
          'damage', leaders.total_damage,
          'petCount', leaders.pet_count
        )
        order by leaders.total_damage desc, leaders.profile_id
      )
      from (
        select
          participant.profile_id,
          participant.total_damage,
          count(fighter.id)::integer as pet_count
        from public.world_boss_participants as participant
        left join public.world_boss_fighters as fighter
          on fighter.week_start = participant.week_start
          and fighter.profile_id = participant.profile_id
        where participant.week_start = v_week_start
        group by participant.profile_id, participant.total_damage
        order by participant.total_damage desc, participant.profile_id
        limit 3
      ) as leaders
    ), '[]'::jsonb)
  );
end;
$$;

revoke all on function public.world_boss_state(uuid)
  from public, anon, authenticated;
grant execute on function public.world_boss_state(uuid) to service_role;

create or replace function public.admin_control_world_boss(
  p_admin_id uuid,
  p_action text,
  p_amount bigint,
  p_settings jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  current_time_at timestamptz := clock_timestamp();
  v_week_start date;
  boss_row public.world_boss_events%rowtype;
  profile_role text;
  profile_status text;
  adjusted_hp bigint;
  attack_enabled boolean;
  attack_interval integer;
  attack_base_percent integer;
  attack_min_percent integer;
  earthquake_enabled_value boolean;
  earthquake_trigger integer;
  earthquake_base_percent integer;
  earthquake_min_percent integer;
begin
  select role, status
  into profile_role, profile_status
  from public.profiles
  where id = p_admin_id;

  if not found or profile_role <> 'admin' or profile_status <> 'approved' then
    raise exception 'Approved administrator required';
  end if;

  if p_action is null or p_action not in (
    'state', 'adjust', 'reopen', 'settings', 'attack_now', 'earthquake_now'
  ) then
    raise exception 'Invalid World Boss admin action';
  end if;
  if p_action = 'adjust'
    and (p_amount = 0 or p_amount < -100000 or p_amount > 100000) then
    raise exception 'World Boss HP adjustment must be between 1 and 100000';
  end if;
  if p_action = 'settings'
    and (p_settings is null or jsonb_typeof(p_settings) is distinct from 'object') then
    raise exception 'World Boss settings must be an object';
  end if;

  perform public.world_boss_state(p_admin_id);
  current_time_at := clock_timestamp();
  v_week_start := date_trunc('week', current_time_at at time zone 'UTC')::date;

  select *
  into boss_row
  from public.world_boss_events
  where week_start = v_week_start
  for update;

  if not found then
    raise exception 'Current World Boss could not be loaded';
  end if;

  if p_action = 'adjust' then
    if boss_row.defeated_at is not null then
      raise exception 'Cannot adjust a defeated World Boss; reopen the raid first';
    end if;

    adjusted_hp := greatest(0, least(boss_row.max_hp, boss_row.current_hp + p_amount));
    update public.world_boss_events
    set current_hp = adjusted_hp,
        defeated_at = case when adjusted_hp = 0 then current_time_at else null end,
        rewards_distributed_at = case
          when adjusted_hp = 0 then null
          else rewards_distributed_at
        end
    where week_start = v_week_start
    returning * into boss_row;
  elsif p_action = 'reopen' then
    if boss_row.defeated_at is null then
      raise exception 'Only a defeated World Boss can be reopened';
    end if;

    delete from public.world_boss_participants
    where week_start = v_week_start;

    update public.world_boss_events
    set current_hp = max_hp,
        defeated_at = null,
        rewards_distributed_at = null,
        earthquake_triggered_at = null,
        next_attack_at = current_time_at
          + make_interval(mins => boss_row.normal_attack_interval_minutes)
    where week_start = v_week_start
    returning * into boss_row;
  elsif p_action = 'settings' then
    if jsonb_typeof(p_settings -> 'normalAttackEnabled') is distinct from 'boolean'
      or jsonb_typeof(p_settings -> 'earthquakeEnabled') is distinct from 'boolean'
      or jsonb_typeof(p_settings -> 'normalAttackIntervalMinutes') is distinct from 'number'
      or jsonb_typeof(p_settings -> 'normalAttackBaseDamagePercent') is distinct from 'number'
      or jsonb_typeof(p_settings -> 'normalAttackMinDamagePercent') is distinct from 'number'
      or jsonb_typeof(p_settings -> 'earthquakeTriggerPercent') is distinct from 'number'
      or jsonb_typeof(p_settings -> 'earthquakeBaseDamagePercent') is distinct from 'number'
      or jsonb_typeof(p_settings -> 'earthquakeMinDamagePercent') is distinct from 'number' then
      raise exception 'All World Boss attack and skill settings are required';
    end if;

    attack_enabled := (p_settings ->> 'normalAttackEnabled')::boolean;
    attack_interval := (p_settings ->> 'normalAttackIntervalMinutes')::integer;
    attack_base_percent := (p_settings ->> 'normalAttackBaseDamagePercent')::integer;
    attack_min_percent := (p_settings ->> 'normalAttackMinDamagePercent')::integer;
    earthquake_enabled_value := (p_settings ->> 'earthquakeEnabled')::boolean;
    earthquake_trigger := (p_settings ->> 'earthquakeTriggerPercent')::integer;
    earthquake_base_percent := (p_settings ->> 'earthquakeBaseDamagePercent')::integer;
    earthquake_min_percent := (p_settings ->> 'earthquakeMinDamagePercent')::integer;

    if attack_interval < 1 or attack_interval > 1440
      or attack_min_percent < 1 or attack_base_percent < 1 or attack_base_percent > 100
      or attack_min_percent > attack_base_percent
      or earthquake_trigger < 1 or earthquake_trigger > 100
      or earthquake_min_percent < 1
      or earthquake_base_percent < 1 or earthquake_base_percent > 100
      or earthquake_min_percent > earthquake_base_percent then
      raise exception 'World Boss settings are outside allowed ranges';
    end if;

    update public.world_boss_events
    set normal_attack_enabled = attack_enabled,
        normal_attack_interval_minutes = attack_interval,
        normal_attack_base_damage_percent = attack_base_percent,
        normal_attack_min_damage_percent = attack_min_percent,
        earthquake_enabled = earthquake_enabled_value,
        earthquake_trigger_percent = earthquake_trigger,
        earthquake_base_damage_percent = earthquake_base_percent,
        earthquake_min_damage_percent = earthquake_min_percent,
        next_attack_at = current_time_at + make_interval(mins => attack_interval)
    where week_start = v_week_start
    returning * into boss_row;
  elsif p_action = 'attack_now' then
    perform public.apply_world_boss_normal_attack(
      v_week_start,
      current_time_at,
      true
    );
    update public.world_boss_events
    set next_attack_at = current_time_at
      + make_interval(mins => boss_row.normal_attack_interval_minutes)
    where week_start = v_week_start
    returning * into boss_row;
  elsif p_action = 'earthquake_now' then
    perform public.apply_world_boss_earthquake(
      v_week_start,
      current_time_at,
      true
    );
    select *
    into boss_row
    from public.world_boss_events
    where week_start = v_week_start;
  end if;

  return jsonb_build_object(
    'weekStartsAt', boss_row.week_start,
    'resetsAt', boss_row.ends_at,
    'maxHp', boss_row.max_hp,
    'currentHp', boss_row.current_hp,
    'nextAttackAt', boss_row.next_attack_at,
    'defeated', boss_row.defeated_at is not null,
    'reopened', p_action = 'reopen',
    'earthquakeTriggered', boss_row.earthquake_triggered_at is not null,
    'normalAttackEnabled', boss_row.normal_attack_enabled,
    'normalAttackIntervalMinutes', boss_row.normal_attack_interval_minutes,
    'normalAttackBaseDamagePercent', boss_row.normal_attack_base_damage_percent,
    'normalAttackMinDamagePercent', boss_row.normal_attack_min_damage_percent,
    'earthquakeEnabled', boss_row.earthquake_enabled,
    'earthquakeTriggerPercent', boss_row.earthquake_trigger_percent,
    'earthquakeBaseDamagePercent', boss_row.earthquake_base_damage_percent,
    'earthquakeMinDamagePercent', boss_row.earthquake_min_damage_percent
  );
end;
$$;

revoke all on function public.admin_control_world_boss(uuid, text, bigint, jsonb)
  from public, anon, authenticated;
grant execute on function public.admin_control_world_boss(uuid, text, bigint, jsonb)
  to service_role;
