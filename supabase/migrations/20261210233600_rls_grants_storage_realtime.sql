-- ==============================================================================
-- Migration 2: RLS, Column-Level Grants, Storage Policies, find_candidates, Realtime
-- ==============================================================================

-- ------------------------------------------------------------------------------
-- Enable RLS on all user-facing and internal tables
-- ------------------------------------------------------------------------------
alter table public.profiles enable row level security;
alter table public.items enable row level security;
alter table public.item_vectors enable row level security;
alter table public.matches enable row level security;
alter table public.notifications enable row level security;
alter table public.device_tokens enable row level security;
alter table public.push_deliveries enable row level security;

-- ------------------------------------------------------------------------------
-- Reset broad default privileges and apply least-privilege grants
-- ------------------------------------------------------------------------------
revoke all on public.profiles from public, anon, authenticated;
revoke all on public.items from public, anon, authenticated;
revoke all on public.item_vectors from public, anon, authenticated;
revoke all on public.matches from public, anon, authenticated;
revoke all on public.notifications from public, anon, authenticated;
revoke all on public.device_tokens from public, anon, authenticated;
revoke all on public.push_deliveries from public, anon, authenticated;

grant all on all tables in schema public to service_role;
grant all on all sequences in schema public to service_role;

-- Profiles: authenticated read, own insert/update display_name
grant select on public.profiles to authenticated;
grant insert (id, display_name) on public.profiles to authenticated;
grant update (display_name) on public.profiles to authenticated;

create policy profiles_select_authenticated
  on public.profiles
  for select
  to authenticated
  using (true);

create policy profiles_insert_own
  on public.profiles
  for insert
  to authenticated
  with check (id = auth.uid());

create policy profiles_update_own
  on public.profiles
  for update
  to authenticated
  using (id = auth.uid())
  with check (id = auth.uid());

-- Items: read allowed feed + own items; insert only own processing item; update only title/note/location_text
grant select on public.items to authenticated;
grant insert (id, owner_id, type, title, note, location_text, image_path, status) on public.items to authenticated;
grant update (title, note, location_text) on public.items to authenticated;
grant delete on public.items to authenticated;

create policy items_select_allowed
  on public.items
  for select
  to authenticated
  using (
    owner_id = auth.uid()
    or status in ('active', 'resolved')
  );

create policy items_insert_own_processing
  on public.items
  for insert
  to authenticated
  with check (
    owner_id = auth.uid()
    and status = 'processing'
    and ai is null
    and error_code is null
  );

create policy items_update_own
  on public.items
  for update
  to authenticated
  using (owner_id = auth.uid())
  with check (owner_id = auth.uid());

create policy items_delete_own
  on public.items
  for delete
  to authenticated
  using (
    owner_id = auth.uid()
    and status <> 'resolved'
  );

-- Matches: readable only by participants; writes are server-only / resolve_match RPC
grant select on public.matches to authenticated;

create policy matches_select_participant
  on public.matches
  for select
  to authenticated
  using (auth.uid() = any (participants));

-- Notifications: readable only by recipient; user can update only 'read' on own notifications
grant select on public.notifications to authenticated;
grant update (read) on public.notifications to authenticated;

create policy notifications_select_recipient
  on public.notifications
  for select
  to authenticated
  using (user_id = auth.uid());

create policy notifications_update_read_own
  on public.notifications
  for update
  to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid());

-- Device Tokens: user can manage only their own rows, never read other users' tokens
grant select, delete on public.device_tokens to authenticated;
grant insert (id, user_id, token, platform, is_active, last_seen_at) on public.device_tokens to authenticated;
grant update (platform, is_active, last_seen_at) on public.device_tokens to authenticated;

create policy device_tokens_select_own
  on public.device_tokens
  for select
  to authenticated
  using (user_id = auth.uid());

create policy device_tokens_insert_own
  on public.device_tokens
  for insert
  to authenticated
  with check (user_id = auth.uid());

create policy device_tokens_update_own
  on public.device_tokens
  for update
  to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid());

create policy device_tokens_delete_own
  on public.device_tokens
  for delete
  to authenticated
  using (user_id = auth.uid());

-- Safe RPC for claiming/refreshing the current physical device's FCM token on account switch
create or replace function public.register_device_token(
  p_token text,
  p_platform text default 'android'
)
returns uuid
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_uid uuid := auth.uid();
  v_id uuid;
begin
  if v_uid is null then
    raise exception 'Authentication required' using errcode = '42501';
  end if;

  if p_token is null or char_length(trim(p_token)) < 20 then
    raise exception 'Invalid FCM token' using errcode = '22023';
  end if;

  if p_platform not in ('android', 'ios', 'web') then
    raise exception 'Invalid platform' using errcode = '22023';
  end if;

  insert into public.device_tokens (user_id, token, platform, is_active, last_seen_at)
  values (v_uid, trim(p_token), p_platform, true, now())
  on conflict (token) do update
    set user_id = v_uid,
        platform = excluded.platform,
        is_active = true,
        last_seen_at = now(),
        updated_at = now()
  returning id into v_id;

  return v_id;
end;
$$;

revoke all on function public.register_device_token(text, text) from public, anon;
grant execute on function public.register_device_token(text, text) to authenticated;

create or replace function public.unregister_device_token(p_token text)
returns void
language plpgsql
security definer
set search_path = public, pg_temp
as $$
declare
  v_uid uuid := auth.uid();
begin
  if v_uid is null then
    raise exception 'Authentication required' using errcode = '42501';
  end if;

  delete from public.device_tokens
  where user_id = v_uid
    and token = trim(p_token);
end;
$$;

revoke all on function public.unregister_device_token(text) from public, anon;
grant execute on function public.unregister_device_token(text) to authenticated;

-- ------------------------------------------------------------------------------
-- Private Storage Bucket: item-images (5 MB max, images only, UID folder isolation)
-- ------------------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'item-images',
  'item-images',
  false,
  5242880,
  array['image/jpeg', 'image/png', 'image/webp']
)
on conflict (id) do update
  set public = false,
      file_size_limit = 5242880,
      allowed_mime_types = array['image/jpeg', 'image/png', 'image/webp'];

create policy item_images_insert_own_folder
  on storage.objects
  for insert
  to authenticated
  with check (
    bucket_id = 'item-images'
    and name !~ '\.\.'
    and array_length(storage.foldername(name), 1) = 1
    and (storage.foldername(name))[1] = auth.uid()::text
  );

create policy item_images_update_own_folder
  on storage.objects
  for update
  to authenticated
  using (
    bucket_id = 'item-images'
    and name !~ '\.\.'
    and array_length(storage.foldername(name), 1) = 1
    and (storage.foldername(name))[1] = auth.uid()::text
  )
  with check (
    bucket_id = 'item-images'
    and name !~ '\.\.'
    and array_length(storage.foldername(name), 1) = 1
    and (storage.foldername(name))[1] = auth.uid()::text
  );

create policy item_images_delete_own_folder
  on storage.objects
  for delete
  to authenticated
  using (
    bucket_id = 'item-images'
    and name !~ '\.\.'
    and array_length(storage.foldername(name), 1) = 1
    and (storage.foldername(name))[1] = auth.uid()::text
  );

create policy item_images_select_authorized
  on storage.objects
  for select
  to authenticated
  using (
    bucket_id = 'item-images'
    and name !~ '\.\.'
    and (
      (
        array_length(storage.foldername(name), 1) = 1
        and (storage.foldername(name))[1] = auth.uid()::text
      )
      or exists (
        select 1
        from public.items i
        where i.image_path = name
          and i.status in ('active', 'resolved')
      )
    )
  );

-- ------------------------------------------------------------------------------
-- Service-role-only pgvector candidate lookup: find_candidates(p_item_id, p_limit)
-- ------------------------------------------------------------------------------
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
  cosine_similarity double precision
)
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  v_type text;
  v_category text;
  v_opposite_type text;
  v_embedding extensions.vector(1024);
  v_limit int := least(greatest(coalesce(p_limit, 20), 1), 100);
begin
  select i.type, i.ai ->> 'category', iv.embedding
  into v_type, v_category, v_embedding
  from public.items i
  join public.item_vectors iv on iv.item_id = i.id
  where i.id = p_item_id;

  if v_type is null or v_category is null or v_embedding is null then
    return;
  end if;

  v_opposite_type := case when v_type = 'lost' then 'found' else 'lost' end;

  return query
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
    (1 - (iv.embedding <=> v_embedding))::double precision as cosine_similarity
  from public.items i
  join public.item_vectors iv on iv.item_id = i.id
  where i.id <> p_item_id
    and i.type = v_opposite_type
    and i.status = 'active'
    and (i.ai ->> 'category') = v_category
    and i.created_at >= now() - interval '30 days'
  order by iv.embedding <=> v_embedding asc
  limit v_limit;
end;
$$;

revoke all on function public.find_candidates(uuid, int) from public, anon, authenticated;
grant execute on function public.find_candidates(uuid, int) to service_role;

-- ------------------------------------------------------------------------------
-- Enable Supabase Realtime on items, matches, notifications
-- ------------------------------------------------------------------------------
alter table public.items replica identity full;
alter table public.matches replica identity full;
alter table public.notifications replica identity full;

alter publication supabase_realtime add table public.items;
alter publication supabase_realtime add table public.matches;
alter publication supabase_realtime add table public.notifications;
