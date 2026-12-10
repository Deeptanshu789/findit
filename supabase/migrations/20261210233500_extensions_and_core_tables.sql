-- ==============================================================================
-- Migration 1: Extensions, Core Schema, Constraints, Indexes, and Triggers
-- ==============================================================================

create extension if not exists vector with schema extensions;
create extension if not exists pgcrypto with schema extensions;
create extension if not exists pg_net with schema extensions;
create extension if not exists pg_cron;

-- ------------------------------------------------------------------------------
-- Utility trigger function for updated_at columns
-- ------------------------------------------------------------------------------
create or replace function public.set_updated_at()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

revoke all on function public.set_updated_at() from public, anon, authenticated;

-- ------------------------------------------------------------------------------
-- Profiles
-- ------------------------------------------------------------------------------
create table public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  display_name text not null default '' check (char_length(display_name) <= 80),
  created_at timestamptz not null default now()
);

create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_display_name text;
begin
  v_display_name := left(
    coalesce(
      nullif(trim(new.raw_user_meta_data ->> 'display_name'), ''),
      nullif(split_part(coalesce(new.email, ''), '@', 1), ''),
      'Campus User'
    ),
    80
  );

  insert into public.profiles (id, display_name)
  values (new.id, v_display_name)
  on conflict (id) do nothing;

  return new;
end;
$$;

revoke all on function public.handle_new_user() from public, anon, authenticated;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- ------------------------------------------------------------------------------
-- Items
-- ------------------------------------------------------------------------------
create table public.items (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  type text not null check (type in ('lost', 'found')),
  title text not null check (char_length(trim(title)) between 1 and 120),
  note text not null default '' check (char_length(note) <= 1000),
  location_text text not null default '' check (char_length(location_text) <= 200),
  image_path text not null,
  status text not null default 'processing'
    check (status in ('processing', 'analyzed', 'active', 'resolved', 'expired', 'rejected', 'failed')),
  ai jsonb,
  error_code text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint items_image_path_owner_prefix check (
    image_path !~ '\.\.'
    and split_part(image_path, '/', 1) = owner_id::text
    and image_path ~ '^[0-9a-fA-F-]+/[A-Za-z0-9._-]+\.(jpg|jpeg|png|webp)$'
  )
);

create index idx_items_type_status_created_at
  on public.items (type, status, created_at desc);

create index idx_items_owner_created_at
  on public.items (owner_id, created_at desc);

create index idx_items_ai_category_active
  on public.items ((ai ->> 'category'))
  where status = 'active';

create trigger trg_items_updated_at
  before update on public.items
  for each row execute function public.set_updated_at();

-- ------------------------------------------------------------------------------
-- Item Vectors (1024-dim for Mistral mistral-embed)
-- ------------------------------------------------------------------------------
create table public.item_vectors (
  item_id uuid primary key references public.items(id) on delete cascade,
  embedding extensions.vector(1024) not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index idx_item_vectors_embedding_hnsw
  on public.item_vectors
  using hnsw (embedding extensions.vector_cosine_ops);

create trigger trg_item_vectors_updated_at
  before update on public.item_vectors
  for each row execute function public.set_updated_at();

-- ------------------------------------------------------------------------------
-- Matches
-- ------------------------------------------------------------------------------
create table public.matches (
  id uuid primary key default gen_random_uuid(),
  lost_item_id uuid not null references public.items(id) on delete cascade,
  found_item_id uuid not null references public.items(id) on delete cascade,
  score double precision not null check (score >= 0 and score <= 1),
  reason text not null default '' check (char_length(reason) <= 500),
  status text not null default 'pending' check (status in ('pending', 'confirmed', 'rejected')),
  participants uuid[] not null check (array_length(participants, 1) = 2),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint matches_distinct_items check (lost_item_id <> found_item_id),
  constraint matches_unique_pair unique (lost_item_id, found_item_id)
);

create index idx_matches_participants_gin
  on public.matches using gin (participants);

create index idx_matches_status_created_at
  on public.matches (status, created_at desc);

create trigger trg_matches_updated_at
  before update on public.matches
  for each row execute function public.set_updated_at();

-- ------------------------------------------------------------------------------
-- Notifications
-- ------------------------------------------------------------------------------
create table public.notifications (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references public.profiles(id) on delete cascade,
  match_id uuid references public.matches(id) on delete cascade,
  title text not null check (char_length(trim(title)) between 1 and 120),
  body text not null check (char_length(trim(body)) between 1 and 300),
  read boolean not null default false,
  created_at timestamptz not null default now()
);

create index idx_notifications_user_read_created_at
  on public.notifications (user_id, read, created_at desc);

create index idx_notifications_match_id
  on public.notifications (match_id);

-- ------------------------------------------------------------------------------
-- Device Tokens (FCM)
-- ------------------------------------------------------------------------------
create table public.device_tokens (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references public.profiles(id) on delete cascade,
  token text not null unique check (char_length(trim(token)) >= 20),
  platform text not null default 'android' check (platform in ('android', 'ios', 'web')),
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now()
);

create index idx_device_tokens_user_active
  on public.device_tokens (user_id, is_active);

create trigger trg_device_tokens_updated_at
  before update on public.device_tokens
  for each row execute function public.set_updated_at();

-- ------------------------------------------------------------------------------
-- Push Deliveries (Idempotent FCM delivery ledger + retry tracking)
-- ------------------------------------------------------------------------------
create table public.push_deliveries (
  id uuid primary key default gen_random_uuid(),
  notification_id uuid not null references public.notifications(id) on delete cascade,
  device_token_id uuid not null references public.device_tokens(id) on delete cascade,
  status text not null default 'pending'
    check (status in ('pending', 'sent', 'retry', 'invalid_token', 'failed')),
  attempts int not null default 0 check (attempts >= 0 and attempts <= 10),
  last_error_code text,
  next_attempt_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint push_deliveries_unique_notification_device unique (notification_id, device_token_id)
);

create index idx_push_deliveries_retry_schedule
  on public.push_deliveries (status, next_attempt_at)
  where status in ('pending', 'retry');

create trigger trg_push_deliveries_updated_at
  before update on public.push_deliveries
  for each row execute function public.set_updated_at();
