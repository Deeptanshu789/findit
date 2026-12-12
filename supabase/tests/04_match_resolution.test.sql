begin;

select plan(50);

-- 1. Security metadata, partial unique indexes, and function grants
select is(
  (
    select count(*)::int
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.proname in (
        'resolve_match',
        'create_match_resolution_notifications',
        'insert_qualifying_matches',
        'validate_match_pair_orientation'
      )
      and p.prosecdef = true
      and ('search_path=""' = any(coalesce(p.proconfig, array[]::text[])))
  ),
  4,
  'resolve_match, notification trigger, and match-insertion guards enforce SECURITY DEFINER with empty search_path'
);

select has_index(
  'public',
  'matches',
  'idx_matches_one_confirmed_lost_item',
  'partial unique index prevents multiple confirmed matches per lost item'
);

select has_index(
  'public',
  'matches',
  'idx_matches_one_confirmed_found_item',
  'partial unique index prevents multiple confirmed matches per found item'
);

select has_index(
  'public',
  'notifications',
  'idx_notifications_user_match_kind_unique',
  'unique index enforces one notification per (user_id, match_id, kind)'
);

select is(
  has_function_privilege('anon', 'public.resolve_match(uuid, text)', 'EXECUTE'),
  false,
  'anon role cannot execute resolve_match'
);

select is(
  has_function_privilege('authenticated', 'public.resolve_match(uuid, text)', 'EXECUTE'),
  true,
  'authenticated role can execute resolve_match'
);

select is(
  has_function_privilege('authenticated', 'public.insert_qualifying_matches(jsonb)', 'EXECUTE'),
  false,
  'authenticated role cannot execute insert_qualifying_matches'
);

-- 2. Seed users, items, and candidate matches
insert into auth.users (id, aud, role, email, raw_user_meta_data, created_at, updated_at)
values
  ('11111111-aaaa-1111-1111-111111111111', 'authenticated', 'authenticated', 'alice.res@campus.edu', '{"display_name":"Alice"}', now(), now()),
  ('22222222-aaaa-2222-2222-222222222222', 'authenticated', 'authenticated', 'bob.res@campus.edu', '{"display_name":"Bob"}', now(), now()),
  ('33333333-aaaa-3333-3333-333333333333', 'authenticated', 'authenticated', 'charlie.res@campus.edu', '{"display_name":"Charlie"}', now(), now()),
  ('44444444-aaaa-4444-4444-444444444444', 'authenticated', 'authenticated', 'eve.res@campus.edu', '{"display_name":"Eve"}', now(), now());

insert into public.items (id, owner_id, type, title, note, location_text, image_path, status, ai)
values
  (
    'a1000000-0000-0000-0000-000000000001',
    '11111111-aaaa-1111-1111-111111111111',
    'lost',
    'Blue HydroFlask ••••••89',
    'Lost in Science Hall',
    'Science Hall',
    '11111111-aaaa-1111-1111-111111111111/a1000000-0000-0000-0000-000000000001.jpg',
    'active',
    '{"isValidItem":true,"category":"bottle","colors":["blue"]}'::jsonb
  ),
  (
    'b1000000-0000-0000-0000-000000000002',
    '22222222-aaaa-2222-2222-222222222222',
    'found',
    'Blue HydroFlask Bottle',
    'Found near lab bench',
    'Science Hall',
    '22222222-aaaa-2222-2222-222222222222/b1000000-0000-0000-0000-000000000002.jpg',
    'active',
    '{"isValidItem":true,"category":"bottle","colors":["blue"]}'::jsonb
  ),
  (
    'c1000000-0000-0000-0000-000000000003',
    '33333333-aaaa-3333-3333-333333333333',
    'found',
    'Blue Water Bottle',
    'Found outside library',
    'Library',
    '33333333-aaaa-3333-3333-333333333333/c1000000-0000-0000-0000-000000000003.jpg',
    'active',
    '{"isValidItem":true,"category":"bottle","colors":["blue"]}'::jsonb
  ),
  (
    'a2000000-0000-0000-0000-000000000004',
    '11111111-aaaa-1111-1111-111111111111',
    'lost',
    'Silver Bottle',
    'Lost near gym',
    'Campus Gym',
    '11111111-aaaa-1111-1111-111111111111/a2000000-0000-0000-0000-000000000004.jpg',
    'active',
    '{"isValidItem":true,"category":"bottle","colors":["silver"]}'::jsonb
  ),
  (
    'a3000000-0000-0000-0000-000000000005',
    '11111111-aaaa-1111-1111-111111111111',
    'lost',
    'Old Expired Bottle',
    'Expired item',
    'Quad',
    '11111111-aaaa-1111-1111-111111111111/a3000000-0000-0000-0000-000000000005.jpg',
    'active',
    '{"isValidItem":true,"category":"bottle","colors":["blue"]}'::jsonb
  ),
  (
    'a4000000-0000-0000-0000-000000000006',
    '11111111-aaaa-1111-1111-111111111111',
    'lost',
    'Already Resolved Lost Bottle',
    'Already resolved out of band',
    'Cafe',
    '11111111-aaaa-1111-1111-111111111111/a4000000-0000-0000-0000-000000000006.jpg',
    'active',
    '{"isValidItem":true,"category":"bottle","colors":["blue"]}'::jsonb
  );

insert into public.matches (id, lost_item_id, found_item_id, score, reason, status, participants)
values
  -- M1: Alice L1 <-> Bob F1
  (
    'd1000000-0000-0000-0000-000000000001',
    'a1000000-0000-0000-0000-000000000001',
    'b1000000-0000-0000-0000-000000000002',
    0.88,
    'Strong bottle and color match.',
    'pending',
    array['11111111-aaaa-1111-1111-111111111111'::uuid, '22222222-aaaa-2222-2222-222222222222'::uuid]
  ),
  -- M2: Conflicting pending match on Alice L1 <-> Charlie F2
  (
    'd2000000-0000-0000-0000-000000000002',
    'a1000000-0000-0000-0000-000000000001',
    'c1000000-0000-0000-0000-000000000003',
    0.76,
    'Alternative bottle match.',
    'pending',
    array['11111111-aaaa-1111-1111-111111111111'::uuid, '33333333-aaaa-3333-3333-333333333333'::uuid]
  ),
  -- M3: Alice L2 <-> Charlie F2 (used for manual rejection test)
  (
    'd3000000-0000-0000-0000-000000000003',
    'a2000000-0000-0000-0000-000000000004',
    'c1000000-0000-0000-0000-000000000003',
    0.65,
    'Possible bottle match.',
    'pending',
    array['11111111-aaaa-1111-1111-111111111111'::uuid, '33333333-aaaa-3333-3333-333333333333'::uuid]
  ),
  -- M4: Stale match with expired item
  (
    'd4000000-0000-0000-0000-000000000004',
    'a3000000-0000-0000-0000-000000000005',
    'c1000000-0000-0000-0000-000000000003',
    0.70,
    'Expired lost item match.',
    'pending',
    array['11111111-aaaa-1111-1111-111111111111'::uuid, '33333333-aaaa-3333-3333-333333333333'::uuid]
  ),
  -- M5: Stale match where item is already resolved
  (
    'd5000000-0000-0000-0000-000000000005',
    'a4000000-0000-0000-0000-000000000006',
    'c1000000-0000-0000-0000-000000000003',
    0.71,
    'Already resolved lost item match.',
    'pending',
    array['11111111-aaaa-1111-1111-111111111111'::uuid, '33333333-aaaa-3333-3333-333333333333'::uuid]
  );

-- Transition seeded items to expired/resolved after match creation (mirrors production lifecycle)
update public.items
set status = 'expired'
where id = 'a3000000-0000-0000-0000-000000000005';

update public.items
set status = 'resolved'
where id = 'a4000000-0000-0000-0000-000000000006';

-- 3. Authentication & role fail-closed checks
select set_config('request.jwt.claims', '{}', true);
select set_config('request.jwt.claim.sub', '', true);
select set_config('request.jwt.claim.role', '', true);
set local role authenticated;

select throws_ok(
  $$select public.resolve_match('d1000000-0000-0000-0000-000000000001', 'confirmed')$$,
  '42501',
  null,
  'unauthenticated caller without sub is rejected with 42501'
);

reset role;
select set_config('request.jwt.claims', '{"sub":"11111111-aaaa-1111-1111-111111111111","role":"authenticated","is_anonymous":true}', true);
select set_config('request.jwt.claim.sub', '11111111-aaaa-1111-1111-111111111111', true);
set local role authenticated;

select throws_ok(
  $$select public.resolve_match('d1000000-0000-0000-0000-000000000001', 'confirmed')$$,
  '42501',
  null,
  'anonymous user session is rejected with 42501'
);

reset role;
select set_config('request.jwt.claims', '{"sub":"11111111-aaaa-1111-1111-111111111111"}', true);
select set_config('request.jwt.claim.sub', '11111111-aaaa-1111-1111-111111111111', true);
select set_config('request.jwt.claim.role', '', true);
set local role authenticated;

select throws_ok(
  $$select public.resolve_match('d1000000-0000-0000-0000-000000000001', 'confirmed')$$,
  '42501',
  null,
  'missing role claim is rejected fail-closed with 42501'
);

reset role;
select set_config('request.jwt.claims', '{"sub":"11111111-aaaa-1111-1111-111111111111","role":"anon"}', true);
select set_config('request.jwt.claim.sub', '11111111-aaaa-1111-1111-111111111111', true);
select set_config('request.jwt.claim.role', 'anon', true);
set local role authenticated;

select throws_ok(
  $$select public.resolve_match('d1000000-0000-0000-0000-000000000001', 'confirmed')$$,
  '42501',
  null,
  'invalid JWT role claim (anon) is rejected with 42501'
);

-- 4. Input validation & missing match checks (as authenticated Alice)
reset role;
select set_config('request.jwt.claims', '{"sub":"11111111-aaaa-1111-1111-111111111111","role":"authenticated"}', true);
select set_config('request.jwt.claim.sub', '11111111-aaaa-1111-1111-111111111111', true);
set local role authenticated;

select throws_ok(
  $$select public.resolve_match(null, 'confirmed')$$,
  '22023',
  null,
  'null p_match_id raises 22023'
);

select throws_ok(
  $$select public.resolve_match('d1000000-0000-0000-0000-000000000001', 'invalid_action')$$,
  '22023',
  null,
  'invalid resolution decision raises 22023'
);

select throws_ok(
  $$select public.resolve_match('99999999-9999-9999-9999-999999999999', 'confirmed')$$,
  'P0002',
  null,
  'non-existent match ID raises P0002'
);

-- 5. Unauthorized non-participant Eve cannot confirm M1
reset role;
select set_config('request.jwt.claims', '{"sub":"44444444-aaaa-4444-4444-444444444444","role":"authenticated"}', true);
select set_config('request.jwt.claim.sub', '44444444-aaaa-4444-4444-444444444444', true);
set local role authenticated;

select throws_ok(
  $$select public.resolve_match('d1000000-0000-0000-0000-000000000001', 'confirmed')$$,
  '42501',
  null,
  'non-participant Eve is rejected with 42501'
);

reset role;
select is(
  (select m.status || ':' || l.status || ':' || f.status
   from public.matches m
   join public.items l on l.id = m.lost_item_id
   join public.items f on f.id = m.found_item_id
   where m.id = 'd1000000-0000-0000-0000-000000000001'),
  'pending:active:active',
  'unauthorized attempt leaves match pending and both items active'
);

-- 6. Valid match confirmation by Alice confirms M1, resolves L1 & F1, supersedes M2, and creates notifications
select set_config('request.jwt.claims', '{"sub":"11111111-aaaa-1111-1111-111111111111","role":"authenticated"}', true);
select set_config('request.jwt.claim.sub', '11111111-aaaa-1111-1111-111111111111', true);
set local role authenticated;

select is(
  (
    select (res ->> 'status') || ':' ||
           (res ->> 'already_resolved') || ':' ||
           (res ->> 'lost_item_status') || ':' ||
           (res ->> 'found_item_status') || ':' ||
           ((res -> 'superseded_match_ids') ? 'd2000000-0000-0000-0000-000000000002')::text
    from (select public.resolve_match('d1000000-0000-0000-0000-000000000001', 'confirmed') as res) t
  ),
  'confirmed:false:resolved:resolved:true',
  'Alice confirming M1 resolves both items and returns superseded M2'
);

reset role;
select is(
  (select status || ':' || coalesce(resolved_by::text, '') || ':' || (resolved_at is not null)::text
   from public.matches where id = 'd1000000-0000-0000-0000-000000000001'),
  'confirmed:11111111-aaaa-1111-1111-111111111111:true',
  'M1 records status=confirmed, resolved_by=Alice, and resolved_at'
);

select is(
  (select l.status || ':' || f.status
   from public.items l, public.items f
   where l.id = 'a1000000-0000-0000-0000-000000000001'
     and f.id = 'b1000000-0000-0000-0000-000000000002'),
  'resolved:resolved',
  'both lost item L1 and found item F1 transition to resolved'
);

select is(
  (select status from public.matches where id = 'd2000000-0000-0000-0000-000000000002'),
  'rejected',
  'conflicting pending match M2 is automatically superseded to rejected'
);

select is(
  (select status from public.items where id = 'c1000000-0000-0000-0000-000000000003'),
  'active',
  'unmatched candidate item F2 from superseded match M2 remains active'
);

select is(
  (
    select count(*)::int
    from public.notifications
    where match_id = 'd1000000-0000-0000-0000-000000000001'
      and user_id = '22222222-aaaa-2222-2222-222222222222'
      and kind = 'match_confirmed'
      and title = 'Match Confirmed'
      and body not like '%•%'
      and body not like '%89%'
  ),
  1,
  'Bob receives 1 sanitized Match Confirmed notification for M1'
);

select is(
  (
    select count(*)::int
    from public.notifications
    where match_id = 'd1000000-0000-0000-0000-000000000001'
      and user_id = '11111111-aaaa-1111-1111-111111111111'
      and kind = 'match_confirmed'
  ),
  0,
  'confirmer Alice does not receive redundant confirmation notification for her own action'
);

select is(
  (
    select count(*)::int
    from public.notifications
    where match_id = 'd2000000-0000-0000-0000-000000000002'
      and user_id = '33333333-aaaa-3333-3333-333333333333'
      and kind = 'match_rejected'
      and title = 'Match Closed'
  ),
  1,
  'Charlie receives Match Closed notification when M2 is superseded'
);

select is(
  (
    select count(*)::int
    from public.notifications
    where match_id = 'd2000000-0000-0000-0000-000000000002'
      and user_id = '11111111-aaaa-1111-1111-111111111111'
      and kind = 'match_rejected'
  ),
  0,
  'Alice does not receive a Match Closed notification for her own resolved item'
);

-- 7. Duplicate confirmation is idempotent and produces zero extra notifications
select set_config('request.jwt.claims', '{"sub":"11111111-aaaa-1111-1111-111111111111","role":"authenticated"}', true);
select set_config('request.jwt.claim.sub', '11111111-aaaa-1111-1111-111111111111', true);
set local role authenticated;

select is(
  (
    select (res ->> 'status') || ':' || (res ->> 'already_resolved')
    from (select public.resolve_match('d1000000-0000-0000-0000-000000000001', 'confirmed') as res) t
  ),
  'confirmed:true',
  'duplicate confirmation by Alice is idempotent'
);

reset role;
select set_config('request.jwt.claims', '{"sub":"22222222-aaaa-2222-2222-222222222222","role":"authenticated"}', true);
select set_config('request.jwt.claim.sub', '22222222-aaaa-2222-2222-222222222222', true);
set local role authenticated;

select is(
  (
    select (res ->> 'status') || ':' || (res ->> 'already_resolved')
    from (select public.resolve_match('d1000000-0000-0000-0000-000000000001', 'confirmed') as res) t
  ),
  'confirmed:true',
  'confirmation call by counterparty Bob on already-confirmed M1 is idempotent'
);

reset role;
select is(
  (
    select count(*)::int
    from public.notifications
    where match_id = 'd1000000-0000-0000-0000-000000000001'
      and kind = 'match_confirmed'
  ),
  1,
  'duplicate confirmations create zero duplicate notifications'
);

-- 8. Conflicting decisions on already-resolved matches and DB constraint enforcement
select set_config('request.jwt.claims', '{"sub":"11111111-aaaa-1111-1111-111111111111","role":"authenticated"}', true);
select set_config('request.jwt.claim.sub', '11111111-aaaa-1111-1111-111111111111', true);
set local role authenticated;

select throws_ok(
  $$select public.resolve_match('d1000000-0000-0000-0000-000000000001', 'rejected')$$,
  'P0001',
  'MATCH_ALREADY_CONFIRMED: This match has already been confirmed.',
  'cannot reject an already-confirmed match'
);

reset role;
select set_config('request.jwt.claims', '{"sub":"33333333-aaaa-3333-3333-333333333333","role":"authenticated"}', true);
select set_config('request.jwt.claim.sub', '33333333-aaaa-3333-3333-333333333333', true);
set local role authenticated;

select throws_ok(
  $$select public.resolve_match('d2000000-0000-0000-0000-000000000002', 'confirmed')$$,
  'P0001',
  'MATCH_ALREADY_REJECTED: This match has already been rejected.',
  'Charlie cannot confirm superseded match M2 after M1 was confirmed'
);

reset role;
select throws_ok(
  $$
    update public.matches
    set status = 'confirmed'
    where id = 'd2000000-0000-0000-0000-000000000002'
  $$,
  '23505',
  null,
  'partial unique index rejects a second confirmed match on L1 even under direct SQL update'
);

-- 9. Manual rejection flow on M3 (L2 <-> F2)
select set_config('request.jwt.claims', '{"sub":"33333333-aaaa-3333-3333-333333333333","role":"authenticated"}', true);
select set_config('request.jwt.claim.sub', '33333333-aaaa-3333-3333-333333333333', true);
set local role authenticated;

select is(
  (
    select (res ->> 'status') || ':' || (res ->> 'already_resolved')
    from (select public.resolve_match('d3000000-0000-0000-0000-000000000003', 'rejected') as res) t
  ),
  'rejected:false',
  'Charlie can reject pending match M3'
);

reset role;
select is(
  (select l.status || ':' || f.status
   from public.items l, public.items f
   where l.id = 'a2000000-0000-0000-0000-000000000004'
     and f.id = 'c1000000-0000-0000-0000-000000000003'),
  'active:active',
  'rejecting M3 keeps both L2 and F2 active'
);

select is(
  (
    select count(*)::int
    from public.notifications
    where match_id = 'd3000000-0000-0000-0000-000000000003'
      and user_id = '11111111-aaaa-1111-1111-111111111111'
      and kind = 'match_rejected'
      and title = 'Match Dismissed'
  ),
  1,
  'Alice receives Match Dismissed notification when Charlie rejects M3'
);

select set_config('request.jwt.claims', '{"sub":"11111111-aaaa-1111-1111-111111111111","role":"authenticated"}', true);
select set_config('request.jwt.claim.sub', '11111111-aaaa-1111-1111-111111111111', true);
set local role authenticated;

select is(
  (
    select (res ->> 'status') || ':' || (res ->> 'already_resolved')
    from (select public.resolve_match('d3000000-0000-0000-0000-000000000003', 'rejected') as res) t
  ),
  'rejected:true',
  'repeated rejection on M3 is idempotent'
);

reset role;
select is(
  (
    select count(*)::int
    from public.notifications
    where match_id = 'd3000000-0000-0000-0000-000000000003'
      and kind = 'match_rejected'
  ),
  1,
  'repeated rejection creates no duplicate notifications'
);

select set_config('request.jwt.claims', '{"sub":"11111111-aaaa-1111-1111-111111111111","role":"authenticated"}', true);
select set_config('request.jwt.claim.sub', '11111111-aaaa-1111-1111-111111111111', true);
set local role authenticated;

select throws_ok(
  $$select public.resolve_match('d3000000-0000-0000-0000-000000000003', 'confirmed')$$,
  'P0001',
  'MATCH_ALREADY_REJECTED: This match has already been rejected.',
  'cannot confirm an already-rejected match M3'
);

-- 10. Stale match checks (expired item & pre-resolved item)
select throws_ok(
  $$select public.resolve_match('d4000000-0000-0000-0000-000000000004', 'confirmed')$$,
  'P0001',
  'MATCH_STALE: This match is stale because one of the items is no longer active.',
  'confirming stale match M4 with expired item raises MATCH_STALE'
);

reset role;
select is(
  (select status from public.matches where id = 'd4000000-0000-0000-0000-000000000004'),
  'pending',
  'stale confirmation attempt leaves M4 unchanged'
);

select set_config('request.jwt.claims', '{"sub":"11111111-aaaa-1111-1111-111111111111","role":"authenticated"}', true);
select set_config('request.jwt.claim.sub', '11111111-aaaa-1111-1111-111111111111', true);
set local role authenticated;

select throws_ok(
  $$select public.resolve_match('d5000000-0000-0000-0000-000000000005', 'confirmed')$$,
  'P0001',
  'MATCH_ITEM_ALREADY_RESOLVED: One of the items in this match has already been resolved.',
  'confirming stale match M5 with already-resolved item raises MATCH_ITEM_ALREADY_RESOLVED'
);

-- 11. Database insertion boundary guards against resolved/expired items
reset role;

select throws_ok(
  $$
    insert into public.matches (id, lost_item_id, found_item_id, score, reason, status, participants)
    values (
      'd6000000-0000-0000-0000-000000000006',
      'a4000000-0000-0000-0000-000000000006',
      'b1000000-0000-0000-0000-000000000002',
      0.85,
      'Resolved lost item insert',
      'pending',
      array['11111111-aaaa-1111-1111-111111111111'::uuid, '22222222-aaaa-2222-2222-222222222222'::uuid]
    )
  $$,
  '23514',
  null,
  'direct insert of pending match with resolved item is rejected with 23514'
);

select is(
  (select count(*)::int from public.notifications where match_id = 'd6000000-0000-0000-0000-000000000006'),
  0,
  'rejected insert on resolved item creates zero notifications'
);

select throws_ok(
  $$
    insert into public.matches (id, lost_item_id, found_item_id, score, reason, status, participants)
    values (
      'd7000000-0000-0000-0000-000000000007',
      'a3000000-0000-0000-0000-000000000005',
      'b1000000-0000-0000-0000-000000000002',
      0.85,
      'Expired lost item insert',
      'pending',
      array['11111111-aaaa-1111-1111-111111111111'::uuid, '22222222-aaaa-2222-2222-222222222222'::uuid]
    )
  $$,
  '23514',
  null,
  'direct insert of pending match with expired item is rejected with 23514'
);

-- 12. Competing matches sharing found_item_id & found-owner confirmation + insert_qualifying_matches batch guard
insert into public.items (id, owner_id, type, title, note, location_text, image_path, status, ai)
values
  (
    'a5000000-0000-0000-0000-000000000007',
    '11111111-aaaa-1111-1111-111111111111',
    'lost',
    'Lost AirPods Case Alice',
    'Lost in library',
    'Library',
    '11111111-aaaa-1111-1111-111111111111/a5000000-0000-0000-0000-000000000007.jpg',
    'active',
    '{"isValidItem":true,"category":"electronics","colors":["white"]}'::jsonb
  ),
  (
    'a6000000-0000-0000-0000-000000000008',
    '44444444-aaaa-4444-4444-444444444444',
    'lost',
    'Lost AirPods Case Eve',
    'Lost in union',
    'Union',
    '44444444-aaaa-4444-4444-444444444444/a6000000-0000-0000-0000-000000000008.jpg',
    'active',
    '{"isValidItem":true,"category":"electronics","colors":["white"]}'::jsonb
  ),
  (
    'b2000000-0000-0000-0000-000000000009',
    '22222222-aaaa-2222-2222-222222222222',
    'found',
    'Found AirPods Case Bob',
    'Found near desk',
    'Library',
    '22222222-aaaa-2222-2222-222222222222/b2000000-0000-0000-0000-000000000009.jpg',
    'analyzed',
    '{"isValidItem":true,"category":"electronics","colors":["white"]}'::jsonb
  );

set local role service_role;
select is(
  (
    select count(*)::int
    from public.insert_qualifying_matches(
      jsonb_build_array(
        jsonb_build_object(
          'lost_item_id', 'a4000000-0000-0000-0000-000000000006',
          'found_item_id', 'b2000000-0000-0000-0000-000000000009',
          'score', 0.90,
          'reason', 'Ineligible resolved item'
        ),
        jsonb_build_object(
          'lost_item_id', 'a3000000-0000-0000-0000-000000000005',
          'found_item_id', 'b2000000-0000-0000-0000-000000000009',
          'score', 0.89,
          'reason', 'Ineligible expired item'
        ),
        jsonb_build_object(
          'lost_item_id', 'a5000000-0000-0000-0000-000000000007',
          'found_item_id', 'b2000000-0000-0000-0000-000000000009',
          'score', 0.86,
          'reason', 'Eligible Alice lost <-> Bob found'
        ),
        jsonb_build_object(
          'lost_item_id', 'a6000000-0000-0000-0000-000000000008',
          'found_item_id', 'b2000000-0000-0000-0000-000000000009',
          'score', 0.82,
          'reason', 'Eligible Eve lost <-> Bob found'
        )
      )
    )
  ),
  2,
  'insert_qualifying_matches filters out resolved/expired pairs and inserts the 2 eligible matches'
);
reset role;

select is(
  (
    select count(*)::int
    from public.matches
    where found_item_id = 'b2000000-0000-0000-0000-000000000009'
      and lost_item_id in ('a3000000-0000-0000-0000-000000000005', 'a4000000-0000-0000-0000-000000000006')
  ),
  0,
  'no pending matches exist for ineligible resolved/expired items'
);

update public.items
set status = 'active'
where id = 'b2000000-0000-0000-0000-000000000009';

-- Found-item owner Bob confirms match with Alice (a5 <-> b2), superseding competing match (a6 <-> b2)
select set_config('request.jwt.claims', '{"sub":"22222222-aaaa-2222-2222-222222222222","role":"authenticated"}', true);
select set_config('request.jwt.claim.sub', '22222222-aaaa-2222-2222-222222222222', true);
set local role authenticated;

select is(
  (
    select (res ->> 'status') || ':' ||
           (res ->> 'lost_item_status') || ':' ||
           (res ->> 'found_item_status') || ':' ||
           pg_catalog.jsonb_array_length(res -> 'superseded_match_ids')::text
    from (
      select public.resolve_match(
        (select id from public.matches where lost_item_id = 'a5000000-0000-0000-0000-000000000007' and found_item_id = 'b2000000-0000-0000-0000-000000000009'),
        'confirmed'
      ) as res
    ) t
  ),
  'confirmed:resolved:resolved:1',
  'found-item owner Bob confirming match resolves both items and supersedes competing match sharing found_item_id'
);

reset role;
select is(
  (
    select status
    from public.matches
    where lost_item_id = 'a6000000-0000-0000-0000-000000000008'
      and found_item_id = 'b2000000-0000-0000-0000-000000000009'
  ),
  'rejected',
  'competing match sharing found_item_id is superseded to rejected'
);

select is(
  (select status from public.items where id = 'a6000000-0000-0000-0000-000000000008'),
  'active',
  'unmatched lost item from superseded match sharing found_item_id remains active'
);

select is(
  (
    select count(*)::int
    from public.notifications
    where match_id = (
      select id from public.matches
      where lost_item_id = 'a6000000-0000-0000-0000-000000000008'
        and found_item_id = 'b2000000-0000-0000-0000-000000000009'
    )
      and user_id = '44444444-aaaa-4444-4444-444444444444'
      and kind = 'match_rejected'
      and title = 'Match Closed'
  ),
  1,
  'owner of still-active lost item receives Match Closed when competing found-item match is confirmed'
);

select is(
  (
    select count(*)::int
    from public.notifications
    where match_id = (
      select id from public.matches
      where lost_item_id = 'a6000000-0000-0000-0000-000000000008'
        and found_item_id = 'b2000000-0000-0000-0000-000000000009'
    )
      and user_id = '22222222-aaaa-2222-2222-222222222222'
      and kind = 'match_rejected'
  ),
  0,
  'found-item owner Bob does not receive redundant Match Closed for his own confirmation'
);

select * from finish();
rollback;
