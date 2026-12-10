begin;

select plan(24);

-- 1. Core tables exist
select has_table('public', 'profiles', 'profiles table exists');
select has_table('public', 'items', 'items table exists');
select has_table('public', 'item_vectors', 'item_vectors table exists');
select has_table('public', 'matches', 'matches table exists');
select has_table('public', 'notifications', 'notifications table exists');
select has_table('public', 'device_tokens', 'device_tokens table exists');
select has_table('public', 'push_deliveries', 'push_deliveries table exists');

-- 2. RLS enabled on all core tables
select is(
  (
    select count(*)::int
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public'
      and c.relname in ('profiles', 'items', 'item_vectors', 'matches', 'notifications', 'device_tokens', 'push_deliveries')
      and c.relrowsecurity = true
  ),
  7,
  'RLS is enabled on all 7 public tables'
);

-- 3. HNSW index & items index exist
select has_index('public', 'item_vectors', 'idx_item_vectors_embedding_hnsw', 'HNSW index exists on item_vectors');
select has_index('public', 'items', 'idx_items_type_status_created_at', 'Composite index exists on items(type, status, created_at)');

-- 4. Private Storage bucket exists
select is(
  (select public from storage.buckets where id = 'item-images'),
  false,
  'item-images bucket exists and is private'
);
select is(
  (select file_size_limit from storage.buckets where id = 'item-images'),
  5242880::bigint,
  'item-images bucket enforces 5 MB file size limit'
);

-- 5. Realtime publication includes items, matches, notifications
select is(
  (
    select count(*)::int
    from pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'public'
      and tablename in ('items', 'matches', 'notifications')
  ),
  3,
  'items, matches, and notifications are in supabase_realtime publication'
);

-- 6. Seed two auth users and test data as superuser before switching roles
insert into auth.users (id, aud, role, email, raw_user_meta_data, created_at, updated_at)
values
  ('11111111-1111-1111-1111-111111111111', 'authenticated', 'authenticated', 'alice@campus.edu', '{"display_name":"Alice"}', now(), now()),
  ('22222222-2222-2222-2222-222222222222', 'authenticated', 'authenticated', 'bob@campus.edu', '{"display_name":"Bob"}', now(), now());

-- Verify profile trigger created both profiles
select is(
  (select count(*)::int from public.profiles where id in ('11111111-1111-1111-1111-111111111111', '22222222-2222-2222-2222-222222222222')),
  2,
  'auth.users insert trigger creates profile rows'
);

-- Seed Bob's device token, active found item + vector, and a notification for Bob
insert into public.device_tokens (id, user_id, token, platform)
values ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', '22222222-2222-2222-2222-222222222222', 'fcm-token-bob-very-long-unique-string-123456', 'android');

insert into public.items (id, owner_id, type, title, note, location_text, image_path, status, ai)
values (
  'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb',
  '22222222-2222-2222-2222-222222222222',
  'found',
  'Black Bottle',
  'Left near library',
  'Central Library',
  '22222222-2222-2222-2222-222222222222/bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb.jpg',
  'active',
  '{"isValidItem":true,"category":"bottle","colors":["black"],"brand":"HydroFlask","features":["matte finish"],"description":"A black insulated water bottle"}'::jsonb
);

insert into public.item_vectors (item_id, embedding)
values (
  'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb',
  ('[' || repeat('0.1,', 1023) || '0.1]')::extensions.vector(1024)
);

insert into public.items (id, owner_id, type, title, note, location_text, image_path, status, ai)
values (
  'cccccccc-cccc-cccc-cccc-cccccccccccc',
  '11111111-1111-1111-1111-111111111111',
  'lost',
  'Lost Black Flask',
  'Lost near library entrance',
  'Central Library',
  '11111111-1111-1111-1111-111111111111/cccccccc-cccc-cccc-cccc-cccccccccccc.jpg',
  'active',
  '{"isValidItem":true,"category":"bottle","colors":["black"],"brand":"HydroFlask","features":["matte finish"],"description":"Lost black water bottle"}'::jsonb
);

insert into public.item_vectors (item_id, embedding)
values (
  'cccccccc-cccc-cccc-cccc-cccccccccccc',
  ('[' || repeat('0.1,', 1023) || '0.1]')::extensions.vector(1024)
);

-- Test find_candidates as service_role
set local role service_role;
select is(
  (select count(*)::int from public.find_candidates('cccccccc-cccc-cccc-cccc-cccccccccccc', 10)),
  1,
  'service_role can invoke find_candidates and receives opposite-type match'
);
reset role;

-- Switch to authenticated Alice
select set_config('request.jwt.claims', '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated"}', true);
select set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true);
set local role authenticated;

-- 7. Authenticated user cannot read item_vectors or push_deliveries
select throws_ok(
  'select * from public.item_vectors',
  '42501',
  null,
  'authenticated user cannot read item_vectors'
);

select throws_ok(
  'select * from public.push_deliveries',
  '42501',
  null,
  'authenticated user cannot read push_deliveries'
);

-- 8. Authenticated user cannot read other users' device tokens
select is(
  (select count(*)::int from public.device_tokens where user_id = '22222222-2222-2222-2222-222222222222'),
  0,
  'authenticated user cannot read other users device_tokens'
);

-- 9. Authenticated user cannot call find_candidates
select throws_ok(
  $$select * from public.find_candidates('cccccccc-cccc-cccc-cccc-cccccccccccc', 10)$$,
  '42501',
  null,
  'authenticated user cannot execute find_candidates'
);

-- 10. Authenticated user cannot insert item with status=active or ai column
select throws_ok(
  $$insert into public.items (id, owner_id, type, title, image_path, status) values ('dddddddd-dddd-dddd-dddd-dddddddddddd', '11111111-1111-1111-1111-111111111111', 'lost', 'Bad Status', '11111111-1111-1111-1111-111111111111/dddddddd-dddd-dddd-dddd-dddddddddddd.jpg', 'active')$$,
  '42501',
  null,
  'authenticated user cannot insert item with non-processing status'
);

select throws_ok(
  $$insert into public.items (id, owner_id, type, title, image_path, status, ai) values ('dddddddd-dddd-dddd-dddd-dddddddddddd', '11111111-1111-1111-1111-111111111111', 'lost', 'Bad AI', '11111111-1111-1111-1111-111111111111/dddddddd-dddd-dddd-dddd-dddddddddddd.jpg', 'processing', '{}'::jsonb)$$,
  '42501',
  null,
  'authenticated user cannot insert item with ai column'
);

-- 11. Authenticated user cannot update item status or ai columns, but can update title
select throws_ok(
  $$update public.items set status = 'resolved' where id = 'cccccccc-cccc-cccc-cccc-cccccccccccc'$$,
  '42501',
  null,
  'authenticated user cannot update item status'
);

select throws_ok(
  $$update public.items set ai = '{}'::jsonb where id = 'cccccccc-cccc-cccc-cccc-cccccccccccc'$$,
  '42501',
  null,
  'authenticated user cannot update item ai column'
);

select lives_ok(
  $$update public.items set title = 'Lost Black HydroFlask' where id = 'cccccccc-cccc-cccc-cccc-cccccccccccc'$$,
  'authenticated owner can update item title'
);

select * from finish();
rollback;
