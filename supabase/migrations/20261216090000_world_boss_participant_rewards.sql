create or replace function public.award_world_boss_participant_rewards()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  current_rank integer;
  participant_row record;
  current_balance integer;
begin
  if old.rewards_distributed_at is not null
     or new.rewards_distributed_at is null then
    return new;
  end if;

  for participant_row in
    select ranked.profile_id, ranked.rank
    from (
      select
        profile_id,
        row_number() over (
          order by total_damage desc, profile_id
        )::integer as rank
      from public.world_boss_participants
      where week_start = new.week_start
    ) as ranked
    where ranked.rank = 1 or ranked.rank >= 4
    order by ranked.rank
  loop
    if participant_row.rank = 1 then
      perform public.add_game_inventory_item(
        participant_row.profile_id,
        'syringe_sss',
        'Syringe (SSS)',
        'Instantly hatch a Common Egg into a random Godly pet.',
        1
      );
      continue;
    end if;

    update public.profiles
    set points_balance = points_balance + 50
    where id = participant_row.profile_id
      and points_balance <= 2147483597
    returning points_balance into current_balance;

    if not found then
      select points_balance
      into current_balance
      from public.profiles
      where id = participant_row.profile_id;

      if found then
        raise exception 'MochiPoint balance limit reached; World Boss rewards could not be distributed';
      end if;
      continue;
    end if;

    insert into public.point_transactions (profile_id, amount, note)
    values (
      participant_row.profile_id,
      50,
      'World Boss rank #' || participant_row.rank::text || ' reward'
    );

    update public.world_boss_participants
    set reward_points = 50
    where week_start = new.week_start
      and profile_id = participant_row.profile_id;
  end loop;

  return new;
end;
$$;

revoke all on function public.award_world_boss_participant_rewards()
  from public, anon, authenticated;

drop trigger if exists world_boss_participant_rewards
  on public.world_boss_events;
create trigger world_boss_participant_rewards
  after update of rewards_distributed_at
  on public.world_boss_events
  for each row
  when (
    old.rewards_distributed_at is null
    and new.rewards_distributed_at is not null
  )
  execute function public.award_world_boss_participant_rewards();

do $$
declare
  current_week_start date :=
    date_trunc('week', clock_timestamp() at time zone 'UTC')::date;
  participant_row record;
  current_balance integer;
begin
  for participant_row in
    select ranked.profile_id, ranked.rank
    from public.world_boss_events as boss
    join (
      select
        week_start,
        profile_id,
        row_number() over (
          partition by week_start
          order by total_damage desc, profile_id
        )::integer as rank
      from public.world_boss_participants
    ) as ranked on ranked.week_start = boss.week_start
    where boss.week_start = current_week_start
      and boss.rewards_distributed_at is not null
      and (ranked.rank = 1 or ranked.rank >= 4)
      and (
        ranked.rank = 1
        or exists (
          select 1
          from public.world_boss_participants as participant
          where participant.week_start = ranked.week_start
            and participant.profile_id = ranked.profile_id
            and participant.reward_points = 0
        )
      )
    order by ranked.rank
  loop
    if participant_row.rank = 1 then
      perform public.add_game_inventory_item(
        participant_row.profile_id,
        'syringe_sss',
        'Syringe (SSS)',
        'Instantly hatch a Common Egg into a random Godly pet.',
        1
      );
      continue;
    end if;

    update public.profiles
    set points_balance = points_balance + 50
    where id = participant_row.profile_id
      and points_balance <= 2147483597
    returning points_balance into current_balance;

    if not found then
      select points_balance
      into current_balance
      from public.profiles
      where id = participant_row.profile_id;

      if found then
        raise exception 'MochiPoint balance limit reached; World Boss rewards could not be distributed';
      end if;
      continue;
    end if;

    insert into public.point_transactions (profile_id, amount, note)
    values (
      participant_row.profile_id,
      50,
      'World Boss rank #' || participant_row.rank::text || ' reward'
    );

    update public.world_boss_participants
    set reward_points = 50
    where week_start = current_week_start
      and profile_id = participant_row.profile_id
      and reward_points = 0;
  end loop;
end;
$$;
