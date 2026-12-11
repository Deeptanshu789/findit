-- ==============================================================================
-- Migration 4: Matching Engine Trigger (pg_net + Vault), Atomic Match
-- Notifications, and Retry/Recovery Path
--
-- Manual Vault Setup Required Before Enabling Remote Async Calls:
--   select vault.create_secret('https://<PROJECT_REF>.supabase.co', 'project_url');
--   select vault.create_secret('<SUPABASE_SECRET_KEY>', 'service_role_key');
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

-- Preserve existing updated_at values during this metadata-only backfill.
-- The existing BEFORE UPDATE trigger would otherwise overwrite updated_at.
alter table public.items disable trigger trg_items_updated_at;

update public.items
set match_status = 'completed',
    matched_at = coalesce(matched_at, updated_at)
where status = 'active'
  and match_status = 'pending';

alter table public.items enable trigger trg_items_updated_at;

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
      'apikey', v_service_key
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
  -- (skipping rows currently locked by another overlapping retry transaction).
  update public.items i
  set match_status = 'failed',
      match_error_code = case
        when r.timed_out is true then 'MATCH_HTTP_TIMEOUT'
        when r.status_code is not null and r.status_code >= 400 then 'MATCH_HTTP_' || r.status_code::text
        else 'MATCH_HTTP_NETWORK'
      end
  from net._http_response r
  where i.id in (
      select i2.id
      from public.items i2
      join net._http_response r2
        on i2.match_request_id = r2.id
      where i2.status = 'analyzed'
        and i2.match_status = 'queued'
        and (
          r2.timed_out is true
          or r2.error_msg is not null
          or (r2.status_code is not null and r2.status_code >= 400)
        )
      for update of i2 skip locked
    )
    and i.match_request_id = r.id;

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
    for update of i skip locked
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

-- ------------------------------------------------------------------------------
-- 5. Symmetric Duplicate & Canonical Orientation Guards on public.matches
-- Prevents duplicate logical pairs even if an out-of-band caller swaps IDs,
-- and enforces lost_item_id -> type='lost' and found_item_id -> type='found'.
-- ------------------------------------------------------------------------------
create unique index if not exists idx_matches_symmetric_pair_unique
  on public.matches (
    least(lost_item_id, found_item_id),
    greatest(lost_item_id, found_item_id)
  );

create or replace function public.validate_match_pair_orientation()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_lost_type text;
  v_lost_owner_id uuid;
  v_found_type text;
  v_found_owner_id uuid;
begin
  select type, owner_id
  into v_lost_type, v_lost_owner_id
  from public.items
  where id = new.lost_item_id;

  select type, owner_id
  into v_found_type, v_found_owner_id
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

  return new;
end;
$$;

revoke all on function public.validate_match_pair_orientation() from public, anon, authenticated;

drop trigger if exists trg_matches_validate_pair_orientation on public.matches;
create trigger trg_matches_validate_pair_orientation
  before insert or update of lost_item_id, found_item_id on public.matches
  for each row
  execute function public.validate_match_pair_orientation();

-- ------------------------------------------------------------------------------
-- 6. Concurrency-Safe Candidate Discovery in public.find_candidates
-- Allows matching against opposite-type items whose status is 'analyzed' or
-- 'active' (with non-null AI metadata) so simultaneous LOST/FOUND matching runs
-- discover each other instead of missing each other before activation.
-- ------------------------------------------------------------------------------
create index if not exists idx_items_ai_category_matchable
  on public.items ((ai ->> 'category'))
  where status in ('analyzed', 'active');

create or replace function public.find_candidates(
  p_item_id uuid,
  p_limit int default 20
)
returns table (
  item_id uuid,
  owner_id uuid,
  type text,
  title text,
  note text,
  location_text text,
  image_path text,
  ai jsonb,
  created_at timestamptz,
  fts_score double precision,
  trigram_score double precision,
  category_score double precision,
  color_score double precision,
  label_score double precision,
  lexical_score double precision
)
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_type text;
  v_title text;
  v_category text;
  v_search_text text;
  v_search_tsv pg_catalog.tsvector;
  v_colors text[];
  v_labels text[];
  v_opposite_type text;
  v_or_query_text text;
  v_or_tsquery pg_catalog.tsquery;
  v_limit int := least(greatest(coalesce(p_limit, 20), 1), 100);
begin
  select
    i.type,
    i.title,
    coalesce(i.ai ->> 'category', 'other'),
    i.search_text,
    i.search_tsv,
    public.ai_color_array(i.ai),
    public.ai_label_array(i.ai)
  into
    v_type,
    v_title,
    v_category,
    v_search_text,
    v_search_tsv,
    v_colors,
    v_labels
  from public.items i
  where i.id = p_item_id;

  if v_type is null then
    return;
  end if;

  v_opposite_type := case when v_type = 'lost' then 'found' else 'lost' end;

  -- Build an OR tsquery directly from pre-stemmed tsvector lexemes (up to 24),
  -- escaping backslashes and single quotes so apostrophes, hyphens, parentheses,
  -- ampersands, non-ASCII text, and metacharacters never cause parse errors or double-stemming.
  select pg_catalog.string_agg(
    '''' || pg_catalog.replace(pg_catalog.replace(lex, '\', '\\'), '''', '''''') || '''',
    ' | '
  )
  into v_or_query_text
  from (
    select lex
    from pg_catalog.unnest(pg_catalog.tsvector_to_array(v_search_tsv)) as lex
    where pg_catalog.length(pg_catalog.btrim(lex)) > 0
    limit 24
  ) t;

  if v_or_query_text is not null and pg_catalog.length(v_or_query_text) > 0 then
    v_or_tsquery := v_or_query_text::pg_catalog.tsquery;
  end if;

  return query
  with scored as (
    select
      i.id as item_id,
      i.owner_id,
      i.type,
      i.title,
      i.note,
      i.location_text,
      i.image_path,
      i.ai,
      i.created_at,
      case
        when v_or_tsquery is not null and i.search_tsv @@ v_or_tsquery then
          (
            pg_catalog.ts_rank_cd(i.search_tsv, v_or_tsquery)::double precision
            / (pg_catalog.ts_rank_cd(i.search_tsv, v_or_tsquery)::double precision + 0.5::double precision)
          )
        else 0.0::double precision
      end as fts_score,
      greatest(
        extensions.similarity(pg_catalog.lower(i.title), pg_catalog.lower(v_title)),
        extensions.word_similarity(pg_catalog.lower(i.title), i.search_text),
        extensions.similarity(i.search_text, v_search_text)
      )::double precision as trigram_score,
      case
        when coalesce(i.ai ->> 'category', 'other') = v_category then 1.0::double precision
        when public.are_categories_compatible(v_category, coalesce(i.ai ->> 'category', 'other')) then 0.35::double precision
        else 0.0::double precision
      end as category_score,
      public.compute_text_array_jaccard(v_colors, public.ai_color_array(i.ai)) as color_score,
      public.compute_text_array_jaccard(v_labels, public.ai_label_array(i.ai)) as label_score
    from public.items i
    where i.id <> p_item_id
      and i.type = v_opposite_type
      and i.status in ('analyzed', 'active')
      and i.ai is not null
      and i.created_at >= pg_catalog.now() - interval '30 days'
      and public.are_categories_compatible(v_category, coalesce(i.ai ->> 'category', 'other'))
  )
  select
    s.item_id,
    s.owner_id,
    s.type,
    s.title,
    s.note,
    s.location_text,
    s.image_path,
    s.ai,
    s.created_at,
    s.fts_score,
    s.trigram_score,
    s.category_score,
    s.color_score,
    s.label_score,
    (
      0.30 * s.fts_score
      + 0.25 * s.trigram_score
      + 0.20 * s.label_score
      + 0.15 * s.category_score
      + 0.10 * s.color_score
    )::double precision as lexical_score
  from scored s
  where s.fts_score > 0.0
     or s.trigram_score >= 0.12
     or s.label_score > 0.0
     or s.color_score > 0.0
  order by lexical_score desc, s.created_at desc
  limit v_limit;
end;
$$;

revoke all on function public.find_candidates(uuid, int) from public, anon, authenticated;
grant execute on function public.find_candidates(uuid, int) to service_role;
