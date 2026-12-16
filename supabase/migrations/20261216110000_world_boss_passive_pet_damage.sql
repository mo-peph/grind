alter table public.world_boss_fighters
  add column if not exists last_damage_at timestamptz;

update public.world_boss_fighters
set attack = attack * 2,
    last_damage_at = clock_timestamp()
where last_damage_at is null;

alter table public.world_boss_fighters
  alter column last_damage_at set default clock_timestamp(),
  alter column last_damage_at set not null;

create or replace function public.world_boss_pet_combat_stats(
  p_rarity text,
  p_points_per_hour numeric,
  p_level integer
)
returns table(attack integer, defense integer, max_hp integer)
language sql
immutable
set search_path = ''
as $$
  select
    greatest(
      1,
      floor(
        100 + coalesce(p_points_per_hour, 0) * 10000
          + greatest(coalesce(p_level, 1), 1) * 50
      )::integer
    ),
    case p_rarity
      when 'uncommon' then 8
      when 'rare' then 12
      when 'epic' then 18
      when 'legendary' then 25
      when 'mythical' then 35
      when 'godly' then 50
      else 5
    end,
    case p_rarity
      when 'uncommon' then 120
      when 'rare' then 145
      when 'epic' then 175
      when 'legendary' then 210
      when 'mythical' then 250
      when 'godly' then 300
      else 100
    end;
$$;

create or replace function public.accrue_world_boss_pet_damage(
  p_week_start date,
  p_until timestamptz
)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  remaining_hp bigint;
  fighter_row record;
  elapsed_hours numeric;
  damage_to_add bigint;
  actual_damage bigint;
begin
  select current_hp
  into remaining_hp
  from public.world_boss_events
  where week_start = p_week_start
  for update;

  if not found then
    raise exception 'Current World Boss could not be loaded';
  end if;

  if remaining_hp <= 0 then
    return 0;
  end if;

  for fighter_row in
    select id, profile_id, attack, last_damage_at
    from public.world_boss_fighters
    where week_start = p_week_start
      and current_hp > 0
      and last_damage_at < p_until
    order by profile_id, id
    for update
  loop
    elapsed_hours := greatest(
      extract(epoch from (p_until - fighter_row.last_damage_at)) / 3600,
      0
    );
    damage_to_add := floor(elapsed_hours * fighter_row.attack)::bigint;
    if damage_to_add <= 0 then
      continue;
    end if;

    actual_damage := least(remaining_hp, damage_to_add);
    remaining_hp := remaining_hp - actual_damage;

    update public.world_boss_fighters
    set total_damage = total_damage + actual_damage,
        last_damage_at = case
          when actual_damage < damage_to_add then p_until
          else fighter_row.last_damage_at + make_interval(
            secs => (
              damage_to_add::numeric * 3600 / fighter_row.attack
            )::double precision
          )
        end
    where id = fighter_row.id;

    update public.world_boss_participants
    set total_damage = total_damage + actual_damage
    where week_start = p_week_start
      and profile_id = fighter_row.profile_id;

    if remaining_hp = 0 then
      exit;
    end if;
  end loop;

  update public.world_boss_events
  set current_hp = remaining_hp,
      defeated_at = case
        when remaining_hp = 0 then p_until
        else defeated_at
      end
  where week_start = p_week_start;

  return remaining_hp;
end;
$$;

revoke all on function public.accrue_world_boss_pet_damage(date, timestamptz)
  from public, anon, authenticated;
grant execute on function public.accrue_world_boss_pet_damage(date, timestamptz)
  to service_role;

create or replace function public.trigger_world_boss_earthquake(
  p_week_start date,
  p_triggered_at timestamptz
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

  if not found
    or boss_row.earthquake_triggered_at is not null
    or boss_row.current_hp > boss_row.max_hp / 2 then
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
          * greatest(0.50, 1 - fighter_row.defense::numeric / 100)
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
  boss_damage integer;
  new_fighter_hp integer;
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

    select id, defense, max_hp, current_hp
    into target_fighter
    from public.world_boss_fighters
    where week_start = v_week_start
      and current_hp > 0
    order by random()
    limit 1
    for update;

    if found then
      boss_damage := greatest(
        1,
        ceil(
          target_fighter.max_hp
            * greatest(0.20, 0.50 - target_fighter.defense::numeric / 200)
        )::integer
      );
      new_fighter_hp := greatest(0, target_fighter.current_hp - boss_damage);
      update public.world_boss_fighters
      set current_hp = new_fighter_hp,
          fainted_at = case
            when new_fighter_hp = 0 then boss_row.next_attack_at
            else null
          end
      where id = target_fighter.id;
    end if;

    update public.world_boss_events
    set next_attack_at = boss_row.next_attack_at + interval '30 minutes'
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
  stats record;
  current_time_at timestamptz := clock_timestamp();
begin
  state_result := public.world_boss_state(p_user_id);
  v_week_start := (state_result ->> 'weekStartsAt')::date;

  select *
  into boss_row
  from public.world_boss_events
  where week_start = v_week_start
  for update;

  if boss_row.defeated_at is not null then
    raise exception 'The World Boss has already been defeated';
  end if;

  if exists (
    select 1
    from public.world_boss_fighters
    where week_start = v_week_start
      and profile_id = p_user_id
      and current_hp > 0
  ) then
    raise exception 'Your current World Boss pet must faint before another can join';
  end if;

  if exists (
    select 1
    from public.world_boss_fighters
    where week_start = v_week_start
      and profile_id = p_user_id
      and owned_pet_id = p_owned_pet_id
  ) then
    raise exception 'This pet already joined this week; use a Revive Pill if it fainted';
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

  select *
  into stats
  from public.world_boss_pet_combat_stats(
    pet_row.rarity,
    pet_row.points_per_hour,
    pet_row.level
  );

  insert into public.world_boss_participants (
    week_start,
    profile_id,
    owned_pet_id,
    pet_name,
    pet_rarity,
    damage_per_hour,
    last_damage_at
  )
  values (
    v_week_start,
    p_user_id,
    p_owned_pet_id,
    pet_row.name,
    pet_row.rarity,
    stats.attack,
    current_time_at
  )
  on conflict (week_start, profile_id) do nothing;

  insert into public.world_boss_fighters (
    week_start,
    profile_id,
    owned_pet_id,
    pet_name,
    pet_rarity,
    attack,
    defense,
    max_hp,
    current_hp,
    last_damage_at
  )
  values (
    v_week_start,
    p_user_id,
    p_owned_pet_id,
    pet_row.name,
    pet_row.rarity,
    stats.attack,
    stats.defense,
    stats.max_hp,
    stats.max_hp,
    current_time_at
  );

  return public.world_boss_state(p_user_id);
end;
$$;

revoke all on function public.join_world_boss(uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.join_world_boss(uuid, uuid) to service_role;

create or replace function public.use_world_boss_revive_pill(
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
  fighter_row public.world_boss_fighters%rowtype;
  revive_pill_quantity integer;
begin
  state_result := public.world_boss_state(p_user_id);
  v_week_start := (state_result ->> 'weekStartsAt')::date;

  select *
  into boss_row
  from public.world_boss_events
  where week_start = v_week_start
  for update;

  if boss_row.defeated_at is not null then
    raise exception 'The World Boss raid has ended';
  end if;

  select *
  into fighter_row
  from public.world_boss_fighters
  where week_start = v_week_start
    and profile_id = p_user_id
    and owned_pet_id = p_owned_pet_id
  for update;

  if not found then
    raise exception 'This pet has not joined the current World Boss raid';
  end if;
  if fighter_row.current_hp > 0 then
    raise exception 'This pet has not fainted';
  end if;
  if exists (
    select 1
    from public.world_boss_fighters
    where week_start = v_week_start
      and profile_id = p_user_id
      and current_hp > 0
  ) then
    raise exception 'Your other World Boss pet must faint before reviving this one';
  end if;
  select quantity
  into revive_pill_quantity
  from public.inventory_items
  where profile_id = p_user_id
    and item_type = 'revive_pill'
  for update;
  if not found or revive_pill_quantity < 1 then
    raise exception 'You need a Revive Pill to revive this pet';
  end if;

  perform public.consume_game_inventory_item(p_user_id, 'revive_pill', 1);

  update public.world_boss_fighters
  set current_hp = max_hp,
      fainted_at = null,
      last_damage_at = clock_timestamp()
  where id = fighter_row.id;

  return public.world_boss_state(p_user_id);
end;
$$;

revoke all on function public.use_world_boss_revive_pill(uuid, uuid)
  from public, anon, authenticated;
grant execute on function public.use_world_boss_revive_pill(uuid, uuid)
  to service_role;
