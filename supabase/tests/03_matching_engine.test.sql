begin;

select plan(29);

-- 1. All new SECURITY DEFINER functions enforce SET search_path = ''
select is(
  (
    select count(*)::int
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public'
      and p.proname in (
        'create_match_notifications',
        'enqueue_item_matching',
        'trg_enqueue_item_matching_fn',
        'retry_failed_item_matching',
        'validate_match_pair_orientation'
      )
      and p.prosecdef = true
      and ('search_path=""' = any(coalesce(p.proconfig, array[]::text[])))
  ),
  5,
  'all 5 matching/notification SECURITY DEFINER functions enforce empty search_path'
);

select has_index(
  'public',
  'matches',
  'idx_matches_symmetric_pair_unique',
  'symmetric unique index exists on matches(least, greatest)'
);

select is(
  (select count(*)::int from cron.job where jobname = 'findit-retry-analyzed-matching'),
  1,
  'pg_cron retry job findit-retry-analyzed-matching is scheduled'
);

-- 2. Seed 3 users (Alice = lost owner, Bob = found owner, Eve = unrelated non-participant)
insert into auth.users (id, aud, role, email, raw_user_meta_data, created_at, updated_at)
values
  ('11111111-1111-1111-1111-111111111111', 'authenticated', 'authenticated', 'alice@campus.edu', '{"display_name":"Alice"}', now(), now()),
  ('22222222-2222-2222-2222-222222222222', 'authenticated', 'authenticated', 'bob@campus.edu', '{"display_name":"Bob"}', now(), now()),
  ('55555555-5555-5555-5555-555555555555', 'authenticated', 'authenticated', 'eve@campus.edu', '{"display_name":"Eve"}', now(), now());

insert into public.items (id, owner_id, type, title, note, location_text, image_path, status, ai)
values
  (
    'aaaaaaaa-1111-1111-1111-111111111111',
    '11111111-1111-1111-1111-111111111111',
    'lost',
    'Blue HydroFlask ••••••89',
    'Lost in Science Hall',
    'Science Hall',
    '11111111-1111-1111-1111-111111111111/aaaaaaaa-1111-1111-1111-111111111111.jpg',
    'processing',
    null
  ),
  (
    'bbbbbbbb-2222-2222-2222-222222222222',
    '22222222-2222-2222-2222-222222222222',
    'found',
    'Blue HydroFlask Bottle',
    'Found in Science Hall',
    'Science Hall',
    '22222222-2222-2222-2222-222222222222/bbbbbbbb-2222-2222-2222-222222222222.jpg',
    'active',
    '{"isValidItem":true,"category":"bottle","colors":["blue"],"labels":[{"label":"Bottle","confidence":0.92}]}'::jsonb
  ),
  (
    'cccccccc-1111-1111-1111-111111111111',
    '11111111-1111-1111-1111-111111111111',
    'found',
    'Alice Same-Owner Bottle',
    'Same owner edge case',
    'Library',
    '11111111-1111-1111-1111-111111111111/cccccccc-1111-1111-1111-111111111111.jpg',
    'active',
    '{"isValidItem":true,"category":"bottle","colors":["blue"]}'::jsonb
  );

-- 3. Without Vault configured, transitioning processing -> analyzed marks match_status=failed and preserves status='analyzed'
update public.items
set status = 'analyzed',
    ai = '{"isValidItem":true,"category":"bottle","colors":["blue"],"labels":[{"label":"Bottle","confidence":0.95}]}'::jsonb
where id = 'aaaaaaaa-1111-1111-1111-111111111111';

select is(
  (select status from public.items where id = 'aaaaaaaa-1111-1111-1111-111111111111'),
  'analyzed',
  'missing Vault secrets preserve status = analyzed'
);
select is(
  (select match_status || ':' || coalesce(match_error_code, '') from public.items where id = 'aaaaaaaa-1111-1111-1111-111111111111'),
  'failed:MATCH_VAULT_NOT_CONFIGURED',
  'missing Vault secrets record MATCH_VAULT_NOT_CONFIGURED without completing match'
);

-- 4. Configure temporary Vault secrets inside rolled-back test tx and test retry + pg_net queue
delete from vault.secrets where name in ('project_url', 'service_role_key');
select vault.create_secret('http://127.0.0.1:54321', 'project_url');
select vault.create_secret('test-service-role-key-at-least-20-chars', 'service_role_key');

set local role service_role;
select is(
  public.retry_failed_item_matching(interval '0 seconds', 5, 20),
  1,
  'retry_failed_item_matching retries analyzed item once Vault is configured'
);
reset role;

select is(
  (select status || ':' || match_status || ':' || (match_request_id is not null)::text || ':' || match_attempts::text
   from public.items where id = 'aaaaaaaa-1111-1111-1111-111111111111'),
  'analyzed:queued:true:2',
  'queued pg_net request records match_status=queued (not completed) and preserves analyzed status'
);

select is(
  (
    select (headers ? 'apikey')
       and not (headers ? 'Authorization')
       and not (headers ? 'authorization')
    from net.http_request_queue
    where id = (select match_request_id from public.items where id = 'aaaaaaaa-1111-1111-1111-111111111111')
  ),
  true,
  'queued pg_net request sends apikey header only without Authorization Bearer'
);

-- Simulate failed pg_net HTTP 500 response for that request and verify recovery re-queues safely
insert into net._http_response (id, status_code, error_msg, timed_out, created)
values (
  (select match_request_id from public.items where id = 'aaaaaaaa-1111-1111-1111-111111111111'),
  500,
  null,
  false,
  now()
);

set local role service_role;
select is(
  public.retry_failed_item_matching(interval '5 minutes', 5, 20),
  1,
  'retry_failed_item_matching surfaces HTTP 500 from net._http_response and re-queues immediately'
);
reset role;

select is(
  (select match_attempts from public.items where id = 'aaaaaaaa-1111-1111-1111-111111111111'),
  3,
  'retry increments match_attempts safely while preserving analyzed status'
);

-- 5. Test atomic match notification trigger & duplicate/same-owner safety
insert into public.matches (id, lost_item_id, found_item_id, score, reason, status, participants)
values (
  'dddddddd-3333-3333-3333-333333333333',
  'aaaaaaaa-1111-1111-1111-111111111111',
  'bbbbbbbb-2222-2222-2222-222222222222',
  0.84,
  'Matched on same category (bottle), shared colors (blue), matching image labels (bottle).',
  'pending',
  array['11111111-1111-1111-1111-111111111111'::uuid, '22222222-2222-2222-2222-222222222222'::uuid]
);

select is(
  (select count(*)::int from public.notifications where match_id = 'dddddddd-3333-3333-3333-333333333333'),
  2,
  'inserting a match atomically creates 2 notifications (one per participant)'
);

select is(
  (select bool_and(body not like '%•%' and body not like '%89%')
   from public.notifications where match_id = 'dddddddd-3333-3333-3333-333333333333'),
  true,
  'notification bodies exclude masked bullet tokens'
);

-- ON CONFLICT DO NOTHING on matches does not trigger duplicate notifications
insert into public.matches (lost_item_id, found_item_id, score, reason, status, participants)
values (
  'aaaaaaaa-1111-1111-1111-111111111111',
  'bbbbbbbb-2222-2222-2222-222222222222',
  0.90,
  'Duplicate attempt',
  'pending',
  array['11111111-1111-1111-1111-111111111111'::uuid, '22222222-2222-2222-2222-222222222222'::uuid]
)
on conflict (lost_item_id, found_item_id) do nothing;

select is(
  (select count(*)::int from public.notifications where match_id = 'dddddddd-3333-3333-3333-333333333333'),
  2,
  'conflicting match insert does not duplicate notifications'
);

-- Same-owner LOST/FOUND pair is rejected at DB trigger boundary with SQLSTATE 23514
select throws_ok(
  $$
    insert into public.matches (id, lost_item_id, found_item_id, score, reason, status, participants)
    values (
      'eeeeeeee-4444-4444-4444-444444444444',
      'aaaaaaaa-1111-1111-1111-111111111111',
      'cccccccc-1111-1111-1111-111111111111',
      0.75,
      'Same owner test',
      'pending',
      array['11111111-1111-1111-1111-111111111111'::uuid, '11111111-1111-1111-1111-111111111111'::uuid]
    )
  $$,
  '23514',
  null,
  'matches rejects same-owner LOST/FOUND pair with SQLSTATE 23514'
);

select is(
  (select count(*)::int from public.matches where id = 'eeeeeeee-4444-4444-4444-444444444444'),
  0,
  'rejected same-owner insert creates no match row'
);

select is(
  (select count(*)::int from public.notifications where match_id = 'eeeeeeee-4444-4444-4444-444444444444'),
  0,
  'rejected same-owner insert creates no notifications'
);

-- 6. RLS & privilege verification: participants can read own match & mark own notification read
select set_config('request.jwt.claims', '{"sub":"11111111-1111-1111-1111-111111111111","role":"authenticated"}', true);
select set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', true);
set local role authenticated;

select is(
  (select count(*)::int from public.matches where id = 'dddddddd-3333-3333-3333-333333333333'),
  1,
  'participant Alice can read her match'
);
select is(
  (select count(*)::int from public.notifications where match_id = 'dddddddd-3333-3333-3333-333333333333'),
  1,
  'participant Alice sees only her own notification'
);
select lives_ok(
  $$update public.notifications set read = true where match_id = 'dddddddd-3333-3333-3333-333333333333'$$,
  'participant Alice can mark her own notification read'
);

-- Authenticated users cannot tamper with match tracking columns or invoke internal RPCs
select throws_ok(
  $$update public.items set match_status = 'completed' where id = 'aaaaaaaa-1111-1111-1111-111111111111'$$,
  '42501',
  null,
  'authenticated user cannot update items.match_status'
);
select throws_ok(
  $$select public.enqueue_item_matching('aaaaaaaa-1111-1111-1111-111111111111')$$,
  '42501',
  null,
  'authenticated user cannot invoke enqueue_item_matching'
);
select throws_ok(
  $$select public.retry_failed_item_matching()$$,
  '42501',
  null,
  'authenticated user cannot invoke retry_failed_item_matching'
);

-- Non-participant Eve sees 0 matches & 0 notifications
reset role;
select set_config('request.jwt.claims', '{"sub":"55555555-5555-5555-5555-555555555555","role":"authenticated"}', true);
select set_config('request.jwt.claim.sub', '55555555-5555-5555-5555-555555555555', true);
set local role authenticated;

select is(
  (select count(*)::int from public.matches where id = 'dddddddd-3333-3333-3333-333333333333'),
  0,
  'non-participant Eve cannot read Alice/Bob match'
);
select is(
  (select count(*)::int from public.notifications where match_id = 'dddddddd-3333-3333-3333-333333333333'),
  0,
  'non-participant Eve cannot read Alice/Bob notifications'
);

-- 7. Simultaneous matching candidate discovery & canonical/symmetric match guards
reset role;

insert into public.items (id, owner_id, type, title, note, location_text, image_path, status, ai)
values
  (
    'ffffffff-1111-1111-1111-111111111111',
    '11111111-1111-1111-1111-111111111111',
    'lost',
    'Green Steel Flask',
    'Lost near Engineering',
    'Engineering Hall',
    '11111111-1111-1111-1111-111111111111/ffffffff-1111-1111-1111-111111111111.jpg',
    'analyzed',
    '{"isValidItem":true,"category":"bottle","colors":["green"],"labels":[{"label":"Bottle","confidence":0.95}]}'::jsonb
  ),
  (
    'ffffffff-2222-2222-2222-222222222222',
    '22222222-2222-2222-2222-222222222222',
    'found',
    'Green Steel Flask Found',
    'Found near Engineering bench',
    'Engineering Hall',
    '22222222-2222-2222-2222-222222222222/ffffffff-2222-2222-2222-222222222222.jpg',
    'analyzed',
    '{"isValidItem":true,"category":"bottle","colors":["green"],"labels":[{"label":"Bottle","confidence":0.94}]}'::jsonb
  ),
  (
    'ffffffff-3333-3333-3333-333333333333',
    '22222222-2222-2222-2222-222222222222',
    'found',
    'Green Steel Flask Processing',
    'Still analyzing',
    'Engineering Hall',
    '22222222-2222-2222-2222-222222222222/ffffffff-3333-3333-3333-333333333333.jpg',
    'processing',
    null
  );

set local role service_role;
select is(
  (
    select count(*)::int
    from public.find_candidates('ffffffff-1111-1111-1111-111111111111', 20)
    where item_id = 'ffffffff-2222-2222-2222-222222222222'
  ),
  1,
  'find_candidates discovers concurrent opposite-type item in analyzed status'
);
select is(
  (
    select count(*)::int
    from public.find_candidates('ffffffff-2222-2222-2222-222222222222', 20)
    where item_id = 'ffffffff-1111-1111-1111-111111111111'
  ),
  1,
  'find_candidates works symmetrically for concurrent analyzed found->lost item'
);
select is(
  (
    select count(*)::int
    from public.find_candidates('ffffffff-1111-1111-1111-111111111111', 20)
    where item_id = 'ffffffff-3333-3333-3333-333333333333'
  ),
  0,
  'find_candidates still excludes items in processing status'
);
reset role;

select throws_ok(
  $$
    insert into public.matches (lost_item_id, found_item_id, score, reason, status, participants)
    values (
      'ffffffff-2222-2222-2222-222222222222',
      'ffffffff-1111-1111-1111-111111111111',
      0.85,
      'Swapped orientation',
      'pending',
      array['11111111-1111-1111-1111-111111111111'::uuid, '22222222-2222-2222-2222-222222222222'::uuid]
    )
  $$,
  '23514',
  null,
  'matches rejects swapped found->lost orientation at DB trigger boundary'
);

select lives_ok(
  $$
    insert into public.matches (id, lost_item_id, found_item_id, score, reason, status, participants)
    values (
      'ffffffff-4444-4444-4444-444444444444',
      'ffffffff-1111-1111-1111-111111111111',
      'ffffffff-2222-2222-2222-222222222222',
      0.85,
      'Valid different-owner LOST/FOUND pair',
      'pending',
      array['11111111-1111-1111-1111-111111111111'::uuid, '22222222-2222-2222-2222-222222222222'::uuid]
    )
  $$,
  'matches accepts valid LOST/FOUND pair belonging to different owners'
);

select * from finish();
rollback;
