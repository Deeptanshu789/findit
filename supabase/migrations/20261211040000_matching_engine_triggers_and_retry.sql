-- ==============================================================================
-- Migration 4: Matching Engine Trigger (pg_net + Vault), Atomic Match
-- Notifications, and Retry/Recovery Path
--
-- Manual Vault Setup Required Before Enabling Remote Async Calls:
--   select vault.create_secret('https://<PROJECT_REF>.supabase.co', 'project_url');
--   select vault.create_secret('<SUPABASE_SERVICE_ROLE_OR_SECRET_KEY>', 'service_role_key');
-- Never hardcode credentials or URLs in migration files.
-- ==============================================================================

-- ------------------------------------------------------------------------------
-- 1. Server-only matching lifecycle tracking columns on public.items
-- (Authenticated users cannot insert or update these due to column-level grants)
-- ------------------------------------------------------------------------------
alter table public.items
  add column if not exists match_status text not null default 'pending'
    check (match_status in ('pending', 'queued', 'running', 'completed', 'failed')),
  add column if not exists match_request_id bigint,
  add column if not exists match_attempts int not null default 0
    check (match_attempts >= 0),
  add column if not exists match_error_code text,
  add column if not exists last_match_attempt_at timestamptz,
  add column if not exists matched_at timestamptz;

-- Backfill already-active items cleanly without triggering updated_at noise
update public.items
set match_status = 'completed',
    matched_at = coalesce(matched_at, updated_at)
where status = 'active'
  and match_status = 'pending';

create index if not exists idx_items_analyzed_match_retry
  on public.items (status, match_status, last_match_attempt_at)
  where status = 'analyzed';

-- ------------------------------------------------------------------------------
-- 2. Atomic Notification Trigger on public.matches INSERT
-- Ensures exactly one notification per (user_id, match_id) with zero duplicates.
-- ------------------------------------------------------------------------------
create unique index if not exists idx_notifications_user_match_unique
  on public.notifications (user_id, match_id)
  where match_id is not null;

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

  insert into public.notifications (user_id, match_id, title, body)
  values
    (v_lost_owner_id, new.id, v_title, v_lost_body),
    (v_found_owner_id, new.id, v_title, v_found_body)
  on conflict (user_id, match_id) where match_id is not null do nothing;

  return new;
end;
$$;

revoke all on function public.create_match_notifications() from public, anon, authenticated;

drop trigger if exists trg_matches_create_notifications on public.matches;
create trigger trg_matches_create_notifications
  after insert on public.matches
  for each row
  execute function public.create_match_notifications();

-- ------------------------------------------------------------------------------
-- 3. Vault-backed pg_net Trigger on items.status transition -> 'analyzed'
-- Queues match-item asynchronously; never marks match_status = 'completed' here,
-- and preserves status = 'analyzed' if Vault or pg_net enqueueing fails.
-- ------------------------------------------------------------------------------
create or replace function public.enqueue_item_matching(p_item_id uuid)
returns bigint
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_status text;
  v_project_url text;
  v_service_key text;
  v_request_id bigint;
begin
  select i.status
  into v_status
  from public.items i
  where i.id = p_item_id;

  if v_status is distinct from 'analyzed' then
    return null;
  end if;

  select pg_catalog.rtrim(pg_catalog.btrim(decrypted_secret), '/')
  into v_project_url
  from vault.decrypted_secrets
  where name = 'project_url'
  limit 1;

  select pg_catalog.btrim(decrypted_secret)
  into v_service_key
  from vault.decrypted_secrets
  where name = 'service_role_key'
  limit 1;

  if v_project_url is null
     or v_project_url !~ '^https?://'
     or v_service_key is null
     or pg_catalog.char_length(v_service_key) < 20
     or v_service_key ~ '[\r\n\t\x00-\x1f\x7f]' then
    update public.items
    set match_status = 'failed',
        match_error_code = 'MATCH_VAULT_NOT_CONFIGURED',
        match_attempts = match_attempts + 1,
        last_match_attempt_at = pg_catalog.now()
    where id = p_item_id
      and status = 'analyzed';
    return null;
  end if;

  select net.http_post(
    url := v_project_url || '/functions/v1/match-item',
    headers := pg_catalog.jsonb_build_object(
      'Content-Type', 'application/json',
      'apikey', v_service_key,
      'Authorization', 'Bearer ' || v_service_key
    ),
    body := pg_catalog.jsonb_build_object(
      'itemId', p_item_id,
      'source', 'db_trigger'
    ),
    timeout_milliseconds := 10000
  )
  into v_request_id;

  -- Record as 'queued' (never 'completed'); match-item will activate on success.
  update public.items
  set match_request_id = v_request_id,
      match_status = 'queued',
      match_attempts = match_attempts + 1,
      match_error_code = null,
      last_match_attempt_at = pg_catalog.now()
  where id = p_item_id
    and status = 'analyzed';

  return v_request_id;
exception
  when others then
    update public.items
    set match_status = 'failed',
        match_error_code = 'MATCH_ENQUEUE_FAILED',
        match_attempts = match_attempts + 1,
        last_match_attempt_at = pg_catalog.now()
    where id = p_item_id
      and status = 'analyzed';
    return null;
end;
$$;

revoke all on function public.enqueue_item_matching(uuid) from public, anon, authenticated;
grant execute on function public.enqueue_item_matching(uuid) to service_role;

create or replace function public.trg_enqueue_item_matching_fn()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform public.enqueue_item_matching(new.id);
  return new;
end;
$$;

revoke all on function public.trg_enqueue_item_matching_fn() from public, anon, authenticated;

drop trigger if exists trg_items_enqueue_matching on public.items;
create trigger trg_items_enqueue_matching
  after update of status on public.items
  for each row
  when (old.status is distinct from 'analyzed' and new.status = 'analyzed')
  execute function public.trg_enqueue_item_matching_fn();

-- ------------------------------------------------------------------------------
-- 4. Safe Recovery / Retry Path for Failed or Stale Async Matching Requests
-- Inspects net._http_response for failed queued HTTP calls, preserves 'analyzed',
-- and re-enqueues up to bounded attempts.
-- ------------------------------------------------------------------------------
create or replace function public.retry_failed_item_matching(
  p_stale_after interval default interval '2 minutes',
  p_max_attempts int default 5,
  p_batch_limit int default 20
)
returns int
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_max_attempts int := least(greatest(coalesce(p_max_attempts, 5), 1), 20);
  v_batch_limit int := least(greatest(coalesce(p_batch_limit, 20), 1), 100);
  v_retried int := 0;
  v_item record;
begin
  -- Surface any completed pg_net HTTP errors onto still-analyzed items
  update public.items i
  set match_status = 'failed',
      match_error_code = case
        when r.timed_out is true then 'MATCH_HTTP_TIMEOUT'
        when r.status_code is not null and r.status_code >= 400 then 'MATCH_HTTP_' || r.status_code::text
        else 'MATCH_HTTP_NETWORK'
      end
  from net._http_response r
  where i.status = 'analyzed'
    and i.match_status = 'queued'
    and i.match_request_id = r.id
    and (
      r.timed_out is true
      or r.error_msg is not null
      or (r.status_code is not null and r.status_code >= 400)
    );

  for v_item in
    select i.id
    from public.items i
    where i.status = 'analyzed'
      and i.match_attempts < v_max_attempts
      and (
        i.match_status = 'failed'
        or (
          i.match_status in ('pending', 'queued', 'running')
          and coalesce(i.last_match_attempt_at, i.updated_at) <= pg_catalog.now() - p_stale_after
        )
      )
    order by coalesce(i.last_match_attempt_at, i.updated_at) asc
    limit v_batch_limit
  loop
    perform public.enqueue_item_matching(v_item.id);
    v_retried := v_retried + 1;
  end loop;

  return v_retried;
end;
$$;

revoke all on function public.retry_failed_item_matching(interval, int, int) from public, anon, authenticated;
grant execute on function public.retry_failed_item_matching(interval, int, int) to service_role;

-- Schedule automated background retry every 2 minutes via pg_cron
do $$
declare
  v_job_id bigint;
begin
  select jobid
  into v_job_id
  from cron.job
  where jobname = 'findit-retry-analyzed-matching'
  limit 1;

  if v_job_id is not null then
    perform cron.unschedule(v_job_id);
  end if;

  perform cron.schedule(
    'findit-retry-analyzed-matching',
    '*/2 * * * *',
    'select public.retry_failed_item_matching();'
  );
end;
$$;
