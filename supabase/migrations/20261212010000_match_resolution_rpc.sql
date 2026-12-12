-- ==============================================================================
-- Migration 6: Step 7 Match Resolution & Confirmation (resolve_match RPC)
-- ==============================================================================

-- ------------------------------------------------------------------------------
-- 1. Resolution audit columns & single-confirmed-match constraints on matches
-- ------------------------------------------------------------------------------
alter table public.matches
  add column if not exists resolved_by uuid references public.profiles(id) on delete set null,
  add column if not exists resolved_at timestamptz;

create unique index if not exists idx_matches_one_confirmed_lost_item
  on public.matches (lost_item_id)
  where status = 'confirmed';

create unique index if not exists idx_matches_one_confirmed_found_item
  on public.matches (found_item_id)
  where status = 'confirmed';

-- ------------------------------------------------------------------------------
-- 2. Notification kind support (allows distinct creation vs resolution alerts)
-- ------------------------------------------------------------------------------
alter table public.notifications
  add column if not exists kind text not null default 'match_created'
    check (kind in ('match_created', 'match_confirmed', 'match_rejected'));

drop index if exists public.idx_notifications_user_match_unique;

create unique index if not exists idx_notifications_user_match_kind_unique
  on public.notifications (user_id, match_id, kind)
  where match_id is not null;

-- Keep match-creation notifications idempotent under (user_id, match_id, kind)
create or replace function public.create_match_notifications()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_lost_owner_id uuid;
  v_lost_title text;
  v_found_owner_id uuid;
  v_found_title text;
  v_score_pct int;
  v_title text;
  v_lost_body text;
  v_found_body text;
begin
  select owner_id, pg_catalog.btrim(pg_catalog.regexp_replace(coalesce(title, 'Lost item'), '•+\d*', '', 'g'))
  into v_lost_owner_id, v_lost_title
  from public.items
  where id = new.lost_item_id;

  select owner_id, pg_catalog.btrim(pg_catalog.regexp_replace(coalesce(title, 'Found item'), '•+\d*', '', 'g'))
  into v_found_owner_id, v_found_title
  from public.items
  where id = new.found_item_id;

  if v_lost_owner_id is null or v_found_owner_id is null then
    return new;
  end if;

  -- Safety guard: never create match notifications for same-owner items
  if v_lost_owner_id = v_found_owner_id then
    return new;
  end if;

  if pg_catalog.char_length(v_lost_title) = 0 then
    v_lost_title := 'Lost item';
  end if;
  if pg_catalog.char_length(v_found_title) = 0 then
    v_found_title := 'Found item';
  end if;

  v_score_pct := least(greatest(pg_catalog.round((new.score * 100.0)::numeric)::int, 0), 100);
  v_title := pg_catalog.left('Possible Match (' || v_score_pct || '%)', 120);

  v_lost_body := pg_catalog.left(
    'Your lost item "' || v_lost_title || '" may match "' || v_found_title || '". Tap to review.',
    300
  );
  v_found_body := pg_catalog.left(
    'Your found item "' || v_found_title || '" may match "' || v_lost_title || '". Tap to review.',
    300
  );

  insert into public.notifications (user_id, match_id, kind, title, body)
  values
    (v_lost_owner_id, new.id, 'match_created', v_title, v_lost_body),
    (v_found_owner_id, new.id, 'match_created', v_title, v_found_body)
  on conflict (user_id, match_id, kind) where match_id is not null do nothing;

  return new;
end;
$$;

revoke all on function public.create_match_notifications() from public, anon, authenticated;

-- ------------------------------------------------------------------------------
-- 3. Atomic In-App Notification Trigger on Match Resolution (confirmed/rejected)
--    No FCM; delivers to existing public.notifications + Supabase Realtime.
-- ------------------------------------------------------------------------------
create or replace function public.create_match_resolution_notifications()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_lost_owner_id uuid;
  v_lost_title text;
  v_lost_status text;
  v_found_owner_id uuid;
  v_found_title text;
  v_found_status text;
  v_title text;
  v_lost_body text;
  v_found_body text;
begin
  select
    owner_id,
    pg_catalog.btrim(pg_catalog.regexp_replace(coalesce(title, 'Lost item'), '•+\d*', '', 'g')),
    status
  into v_lost_owner_id, v_lost_title, v_lost_status
  from public.items
  where id = new.lost_item_id;

  select
    owner_id,
    pg_catalog.btrim(pg_catalog.regexp_replace(coalesce(title, 'Found item'), '•+\d*', '', 'g')),
    status
  into v_found_owner_id, v_found_title, v_found_status
  from public.items
  where id = new.found_item_id;

  if v_lost_owner_id is null or v_found_owner_id is null then
    return new;
  end if;

  if v_lost_owner_id = v_found_owner_id then
    return new;
  end if;

  if pg_catalog.char_length(v_lost_title) = 0 then
    v_lost_title := 'Lost item';
  end if;
  if pg_catalog.char_length(v_found_title) = 0 then
    v_found_title := 'Found item';
  end if;

  if new.status = 'confirmed' then
    v_title := 'Match Confirmed';
    v_lost_body := pg_catalog.left(
      'Your lost item "' || v_lost_title || '" was confirmed as a match with "' || v_found_title || '".',
      300
    );
    v_found_body := pg_catalog.left(
      'Your found item "' || v_found_title || '" was confirmed as a match with "' || v_lost_title || '".',
      300
    );

    if new.resolved_by is distinct from v_lost_owner_id then
      insert into public.notifications (user_id, match_id, kind, title, body)
      values (v_lost_owner_id, new.id, 'match_confirmed', v_title, v_lost_body)
      on conflict (user_id, match_id, kind) where match_id is not null do nothing;
    end if;

    if new.resolved_by is distinct from v_found_owner_id then
      insert into public.notifications (user_id, match_id, kind, title, body)
      values (v_found_owner_id, new.id, 'match_confirmed', v_title, v_found_body)
      on conflict (user_id, match_id, kind) where match_id is not null do nothing;
    end if;

    return new;
  end if;

  if new.status = 'rejected' then
    -- Superseded match: one item was resolved in a different confirmed match;
    -- notify only the owner whose item remains active.
    if v_lost_status = 'resolved' and v_found_status <> 'resolved' then
      if new.resolved_by is distinct from v_found_owner_id then
        v_title := 'Match Closed';
        v_found_body := pg_catalog.left(
          'The lost item "' || v_lost_title || '" was matched with another post. Your found item "' || v_found_title || '" remains active.',
          300
        );
        insert into public.notifications (user_id, match_id, kind, title, body)
        values (v_found_owner_id, new.id, 'match_rejected', v_title, v_found_body)
        on conflict (user_id, match_id, kind) where match_id is not null do nothing;
      end if;
      return new;
    end if;

    if v_found_status = 'resolved' and v_lost_status <> 'resolved' then
      if new.resolved_by is distinct from v_lost_owner_id then
        v_title := 'Match Closed';
        v_lost_body := pg_catalog.left(
          'The found item "' || v_found_title || '" was matched with another post. Your lost item "' || v_lost_title || '" remains active.',
          300
        );
        insert into public.notifications (user_id, match_id, kind, title, body)
        values (v_lost_owner_id, new.id, 'match_rejected', v_title, v_lost_body)
        on conflict (user_id, match_id, kind) where match_id is not null do nothing;
      end if;
      return new;
    end if;

    -- Explicit manual dismissal: notify the counterparty.
    v_title := 'Match Dismissed';
    v_lost_body := pg_catalog.left(
      'The suggested match between your lost item "' || v_lost_title || '" and "' || v_found_title || '" was marked as not a match.',
      300
    );
    v_found_body := pg_catalog.left(
      'The suggested match between your found item "' || v_found_title || '" and "' || v_lost_title || '" was marked as not a match.',
      300
    );

    if new.resolved_by is distinct from v_lost_owner_id then
      insert into public.notifications (user_id, match_id, kind, title, body)
      values (v_lost_owner_id, new.id, 'match_rejected', v_title, v_lost_body)
      on conflict (user_id, match_id, kind) where match_id is not null do nothing;
    end if;

    if new.resolved_by is distinct from v_found_owner_id then
      insert into public.notifications (user_id, match_id, kind, title, body)
      values (v_found_owner_id, new.id, 'match_rejected', v_title, v_found_body)
      on conflict (user_id, match_id, kind) where match_id is not null do nothing;
    end if;
  end if;

  return new;
end;
$$;

revoke all on function public.create_match_resolution_notifications() from public, anon, authenticated;

drop trigger if exists trg_matches_create_resolution_notifications on public.matches;
create trigger trg_matches_create_resolution_notifications
  after update of status on public.matches
  for each row
  when (old.status = 'pending' and new.status in ('confirmed', 'rejected'))
  execute function public.create_match_resolution_notifications();

-- ------------------------------------------------------------------------------
-- 4. TOCTOU-Safe Match Insertion Boundary (Trigger + Batch RPC)
-- Locks referenced items in deterministic ascending UUID order and validates
-- that both items are still eligible ('analyzed' or 'active', never 'resolved',
-- 'expired', 'rejected', or 'failed') before inserting pending matches.
-- ------------------------------------------------------------------------------
create or replace function public.validate_match_pair_orientation()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_lost_type text;
  v_lost_owner_id uuid;
  v_lost_status text;
  v_found_type text;
  v_found_owner_id uuid;
  v_found_status text;
begin
  perform 1
  from public.items i
  where i.id in (new.lost_item_id, new.found_item_id)
  order by i.id asc
  for update;

  select type, owner_id, status
  into v_lost_type, v_lost_owner_id, v_lost_status
  from public.items
  where id = new.lost_item_id;

  select type, owner_id, status
  into v_found_type, v_found_owner_id, v_found_status
  from public.items
  where id = new.found_item_id;

  if v_lost_type is distinct from 'lost' or v_found_type is distinct from 'found' then
    raise exception 'matches must reference a lost item in lost_item_id and a found item in found_item_id'
      using errcode = '23514';
  end if;

  if v_lost_owner_id is null
     or v_found_owner_id is null
     or v_lost_owner_id = v_found_owner_id then
    raise exception 'matches must reference lost and found items owned by different users'
      using errcode = '23514';
  end if;

  if tg_op = 'INSERT' and new.status in ('pending', 'confirmed') then
    if v_lost_status not in ('analyzed', 'active')
       or v_found_status not in ('analyzed', 'active') then
      raise exception 'matches cannot be inserted for resolved, expired, rejected, or inactive items'
        using errcode = '23514';
    end if;

    if exists (
      select 1
      from public.matches cm
      where cm.status = 'confirmed'
        and (
          cm.lost_item_id = new.lost_item_id
          or cm.found_item_id = new.found_item_id
        )
    ) then
      raise exception 'cannot insert match for an item that already has a confirmed match'
        using errcode = '23514';
    end if;
  end if;

  return new;
end;
$$;

revoke all on function public.validate_match_pair_orientation() from public, anon, authenticated;

create or replace function public.insert_qualifying_matches(
  p_matches jsonb
)
returns table (id uuid)
language plpgsql
security definer
set search_path = ''
as $$
begin
  if p_matches is null
     or pg_catalog.jsonb_typeof(p_matches) <> 'array'
     or pg_catalog.jsonb_array_length(p_matches) = 0 then
    return;
  end if;

  -- Lock all referenced items in ascending UUID order before filtering/inserting
  -- to eliminate TOCTOU races and prevent deadlocks with resolve_match.
  perform 1
  from public.items i
  where i.id in (
    select (elem ->> 'lost_item_id')::uuid
    from pg_catalog.jsonb_array_elements(p_matches) as elem
    where elem ->> 'lost_item_id' is not null
    union
    select (elem ->> 'found_item_id')::uuid
    from pg_catalog.jsonb_array_elements(p_matches) as elem
    where elem ->> 'found_item_id' is not null
  )
  order by i.id asc
  for update;

  return query
  with raw_candidates as (
    select distinct on (
      (elem ->> 'lost_item_id')::uuid,
      (elem ->> 'found_item_id')::uuid
    )
      (elem ->> 'lost_item_id')::uuid as lost_item_id,
      (elem ->> 'found_item_id')::uuid as found_item_id,
      (elem ->> 'score')::double precision as score,
      pg_catalog.left(coalesce(elem ->> 'reason', ''), 500) as reason
    from pg_catalog.jsonb_array_elements(p_matches) as elem
    where elem ->> 'lost_item_id' is not null
      and elem ->> 'found_item_id' is not null
    order by
      (elem ->> 'lost_item_id')::uuid asc,
      (elem ->> 'found_item_id')::uuid asc,
      (elem ->> 'score')::double precision desc
  ),
  eligible as (
    select
      rc.lost_item_id,
      rc.found_item_id,
      rc.score,
      rc.reason,
      array[l.owner_id, f.owner_id] as participants
    from raw_candidates rc
    join public.items l on l.id = rc.lost_item_id
    join public.items f on f.id = rc.found_item_id
    where l.id <> f.id
      and l.type = 'lost'
      and f.type = 'found'
      and l.owner_id <> f.owner_id
      and l.status in ('analyzed', 'active')
      and f.status in ('analyzed', 'active')
      and not exists (
        select 1
        from public.matches cm
        where cm.status = 'confirmed'
          and (cm.lost_item_id = l.id or cm.found_item_id = f.id)
      )
    order by rc.lost_item_id asc, rc.found_item_id asc
  ),
  inserted as (
    insert into public.matches (lost_item_id, found_item_id, score, reason, status, participants)
    select
      e.lost_item_id,
      e.found_item_id,
      e.score,
      e.reason,
      'pending',
      e.participants
    from eligible e
    on conflict (lost_item_id, found_item_id) do nothing
    returning public.matches.id
  )
  select inserted.id from inserted;
end;
$$;

revoke all on function public.insert_qualifying_matches(jsonb) from public, anon, authenticated;
grant execute on function public.insert_qualifying_matches(jsonb) to service_role;

-- ------------------------------------------------------------------------------
-- 5. Atomic, Idempotent, Authorization-Checked Match Resolution RPC
-- ------------------------------------------------------------------------------
create or replace function public.resolve_match(
  p_match_id uuid,
  p_decision text default 'confirmed'
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_claims_raw text := pg_catalog.current_setting('request.jwt.claims', true);
  v_claims jsonb := '{}'::jsonb;
  v_role text;
  v_is_anonymous boolean := false;
  v_decision text;
  v_lost_item_id uuid;
  v_found_item_id uuid;
  v_match record;
  v_lost_item record;
  v_found_item record;
  v_now timestamptz := pg_catalog.clock_timestamp();
  v_superseded_ids uuid[] := array[]::uuid[];
begin
  -- 1. Fail-closed authenticated user check
  if v_claims_raw is not null and pg_catalog.btrim(v_claims_raw) <> '' then
    begin
      v_claims := v_claims_raw::jsonb;
    exception when others then
      v_claims := '{}'::jsonb;
    end;
  end if;

  v_role := coalesce(
    nullif(pg_catalog.btrim(coalesce(v_claims ->> 'role', '')), ''),
    nullif(pg_catalog.btrim(coalesce(pg_catalog.current_setting('request.jwt.claim.role', true), '')), '')
  );
  v_is_anonymous := coalesce(pg_catalog.lower(v_claims ->> 'is_anonymous') = 'true', false);

  if v_uid is null
     or v_is_anonymous
     or v_role is distinct from 'authenticated' then
    raise exception 'MATCH_UNAUTHORIZED: Authenticated non-anonymous user required.'
      using errcode = '42501';
  end if;

  -- 2. Parameter validation
  if p_match_id is null then
    raise exception 'MATCH_INVALID_INPUT: match_id is required.'
      using errcode = '22023';
  end if;

  v_decision := case pg_catalog.lower(pg_catalog.btrim(coalesce(p_decision, '')))
    when 'confirm' then 'confirmed'
    when 'confirmed' then 'confirmed'
    when 'reject' then 'rejected'
    when 'rejected' then 'rejected'
    else null
  end;

  if v_decision is null then
    raise exception 'MATCH_INVALID_INPUT: Decision must be confirmed or rejected.'
      using errcode = '22023';
  end if;

  -- 3. Lookup referenced items before locking
  select m.lost_item_id, m.found_item_id
  into v_lost_item_id, v_found_item_id
  from public.matches m
  where m.id = p_match_id;

  if not found then
    raise exception 'MATCH_NOT_FOUND: This match no longer exists.'
      using errcode = 'P0002';
  end if;

  -- 4. Lock both items in deterministic ascending UUID order BEFORE locking matches
  --    to prevent deadlocks under concurrent conflicting confirmations.
  perform 1
  from public.items i
  where i.id in (v_lost_item_id, v_found_item_id)
  order by i.id asc
  for update;

  select i.id, i.owner_id, i.type, i.status
  into v_lost_item
  from public.items i
  where i.id = v_lost_item_id;

  select i.id, i.owner_id, i.type, i.status
  into v_found_item
  from public.items i
  where i.id = v_found_item_id;

  select m.*
  into v_match
  from public.matches m
  where m.id = p_match_id
  for update;

  if not found then
    raise exception 'MATCH_NOT_FOUND: This match no longer exists.'
      using errcode = 'P0002';
  end if;

  -- 5. Server-side authorization: caller must be participant & owner of one item
  if not (v_uid = any(v_match.participants))
     or (v_uid <> v_lost_item.owner_id and v_uid <> v_found_item.owner_id) then
    raise exception 'MATCH_FORBIDDEN: You are not authorized to resolve this match.'
      using errcode = '42501';
  end if;

  -- 6. Idempotent & already-resolved state handling
  if v_match.status = 'confirmed' then
    if v_decision = 'confirmed' then
      return pg_catalog.jsonb_build_object(
        'match_id', v_match.id,
        'status', v_match.status,
        'already_resolved', true,
        'lost_item_id', v_lost_item.id,
        'found_item_id', v_found_item.id,
        'lost_item_status', v_lost_item.status,
        'found_item_status', v_found_item.status,
        'superseded_match_ids', '[]'::jsonb
      );
    end if;

    raise exception 'MATCH_ALREADY_CONFIRMED: This match has already been confirmed.'
      using errcode = 'P0001';
  end if;

  if v_match.status = 'rejected' then
    if v_decision = 'rejected' then
      return pg_catalog.jsonb_build_object(
        'match_id', v_match.id,
        'status', v_match.status,
        'already_resolved', true,
        'lost_item_id', v_lost_item.id,
        'found_item_id', v_found_item.id,
        'lost_item_status', v_lost_item.status,
        'found_item_status', v_found_item.status,
        'superseded_match_ids', '[]'::jsonb
      );
    end if;

    raise exception 'MATCH_ALREADY_REJECTED: This match has already been rejected.'
      using errcode = 'P0001';
  end if;

  -- 7. Reject pending match (leaves both items untouched)
  if v_decision = 'rejected' then
    update public.matches
    set status = 'rejected',
        resolved_by = v_uid,
        resolved_at = v_now
    where id = v_match.id
      and status = 'pending';

    return pg_catalog.jsonb_build_object(
      'match_id', v_match.id,
      'status', 'rejected',
      'already_resolved', false,
      'lost_item_id', v_lost_item.id,
      'found_item_id', v_found_item.id,
      'lost_item_status', v_lost_item.status,
      'found_item_status', v_found_item.status,
      'superseded_match_ids', '[]'::jsonb
    );
  end if;

  -- 8. Confirm pending match: enforce item lifecycle & exclusivity
  if v_lost_item.type <> 'lost'
     or v_found_item.type <> 'found'
     or v_lost_item.owner_id = v_found_item.owner_id then
    raise exception 'MATCH_STALE: Match items are no longer valid.'
      using errcode = 'P0001';
  end if;

  if v_lost_item.status = 'resolved' or v_found_item.status = 'resolved' then
    raise exception 'MATCH_ITEM_ALREADY_RESOLVED: One of the items in this match has already been resolved.'
      using errcode = 'P0001';
  end if;

  if v_lost_item.status <> 'active' or v_found_item.status <> 'active' then
    raise exception 'MATCH_STALE: This match is stale because one of the items is no longer active.'
      using errcode = 'P0001';
  end if;

  if exists (
    select 1
    from public.matches other_m
    where other_m.id <> v_match.id
      and other_m.status = 'confirmed'
      and (
        other_m.lost_item_id = v_lost_item.id
        or other_m.found_item_id = v_found_item.id
      )
  ) then
    raise exception 'MATCH_ITEM_ALREADY_RESOLVED: One of the items in this match has already been resolved.'
      using errcode = 'P0001';
  end if;

  -- Lock conflicting pending matches deterministically before updating
  perform 1
  from public.matches cm
  where cm.id <> v_match.id
    and cm.status = 'pending'
    and (
      cm.lost_item_id = v_lost_item.id
      or cm.found_item_id = v_found_item.id
    )
  order by cm.id asc
  for update;

  -- Mark both items resolved first so superseded match notification trigger
  -- knows which item was resolved and notifies only the remaining active owner.
  update public.items
  set status = 'resolved'
  where id in (v_lost_item.id, v_found_item.id)
    and status = 'active';

  update public.matches
  set status = 'confirmed',
      resolved_by = v_uid,
      resolved_at = v_now
  where id = v_match.id
    and status = 'pending';

  with superseded as (
    update public.matches cm
    set status = 'rejected',
        resolved_by = v_uid,
        resolved_at = v_now
    where cm.id <> v_match.id
      and cm.status = 'pending'
      and (
        cm.lost_item_id = v_lost_item.id
        or cm.found_item_id = v_found_item.id
      )
    returning cm.id
  )
  select coalesce(pg_catalog.array_agg(id order by id), array[]::uuid[])
  into v_superseded_ids
  from superseded;

  return pg_catalog.jsonb_build_object(
    'match_id', v_match.id,
    'status', 'confirmed',
    'already_resolved', false,
    'lost_item_id', v_lost_item.id,
    'found_item_id', v_found_item.id,
    'lost_item_status', 'resolved',
    'found_item_status', 'resolved',
    'superseded_match_ids', pg_catalog.to_jsonb(v_superseded_ids)
  );
end;
$$;

revoke all on function public.resolve_match(uuid, text) from public, anon;
grant execute on function public.resolve_match(uuid, text) to authenticated;
