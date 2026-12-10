begin;

select plan(21);

-- 1. pg_trgm extension, GIN indexes, and preserved legacy item_vectors table
select has_extension('extensions', 'pg_trgm', 'pg_trgm extension is installed');
select has_index('public', 'items', 'idx_items_search_tsv_gin', 'FTS GIN index exists on items.search_tsv');
select has_index('public', 'items', 'idx_items_search_text_trgm_gin', 'Trigram GIN index exists on items.search_text');
select has_index('public', 'items', 'idx_items_title_trgm_gin', 'Trigram GIN index exists on lower(items.title)');
select has_table('public', 'item_vectors', 'legacy item_vectors table is preserved unused during deprecation');

-- 2. Both SECURITY DEFINER functions enforce SET search_path = ''
select is(
  (
    select p.prosecdef and ('search_path=""' = any(coalesce(p.proconfig, array[]::text[])))
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname = 'sync_item_search_fields'
  ),
  true,
  'sync_item_search_fields is SECURITY DEFINER with empty search_path'
);

select is(
  (
    select p.prosecdef and ('search_path=""' = any(coalesce(p.proconfig, array[]::text[])))
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname = 'find_candidates'
  ),
  true,
  'find_candidates is SECURITY DEFINER with empty search_path'
);

-- 3. Seed users & diverse items for lexical/trigram/special-character matching
insert into auth.users (id, aud, role, email, raw_user_meta_data, created_at, updated_at)
values
  ('33333333-3333-3333-3333-333333333333', 'authenticated', 'authenticated', 'carol@campus.edu', '{"display_name":"Carol"}', now(), now()),
  ('44444444-4444-4444-4444-444444444444', 'authenticated', 'authenticated', 'dave@campus.edu', '{"display_name":"Dave"}', now(), now());

insert into public.items (id, owner_id, type, title, note, location_text, image_path, status, ai)
values
  -- Source LOST item (with typo "HydroFlsk" and masked OCR ID)
  (
    '10000000-0000-0000-0000-000000000001',
    '33333333-3333-3333-3333-333333333333',
    'lost',
    'Black HydroFlsk Water Bottle',
    'Left on study desk',
    'Science Library',
    '33333333-3333-3333-3333-333333333333/10000000-0000-0000-0000-000000000001.jpg',
    'active',
    '{"isValidItem":true,"category":"bottle","colors":["black","silver"],"labels":[{"label":"Bottle","confidence":0.92},{"label":"Drinkware","confidence":0.85}],"ocrText":"HydroFlask ID ••••••89"}'::jsonb
  ),
  -- Strong matching FOUND item
  (
    '20000000-0000-0000-0000-000000000002',
    '44444444-4444-4444-4444-444444444444',
    'found',
    'Black HydroFlask Bottle',
    'Found near second floor desk',
    'Science Library',
    '44444444-4444-4444-4444-444444444444/20000000-0000-0000-0000-000000000002.jpg',
    'active',
    '{"isValidItem":true,"category":"bottle","colors":["black"],"labels":[{"label":"Bottle","confidence":0.90}],"ocrText":"HydroFlask"}'::jsonb
  ),
  -- Incompatible category FOUND item (keys, should be excluded)
  (
    '30000000-0000-0000-0000-000000000003',
    '44444444-4444-4444-4444-444444444444',
    'found',
    'Silver Dorm Keys',
    'Keychain on bench',
    'Quad',
    '44444444-4444-4444-4444-444444444444/30000000-0000-0000-0000-000000000003.jpg',
    'active',
    '{"isValidItem":true,"category":"keys","colors":["silver"],"labels":[{"label":"Key","confidence":0.88}],"ocrText":null}'::jsonb
  ),
  -- Expired/old FOUND bottle (> 30 days, should be excluded)
  (
    '40000000-0000-0000-0000-000000000004',
    '44444444-4444-4444-4444-444444444444',
    'found',
    'Black HydroFlask Bottle',
    'Old record',
    'Library',
    '44444444-4444-4444-4444-444444444444/40000000-0000-0000-0000-000000000004.jpg',
    'active',
    '{"isValidItem":true,"category":"bottle","colors":["black"],"labels":[{"label":"Bottle","confidence":0.90}],"ocrText":"HydroFlask"}'::jsonb
  ),
  -- Apostrophe LOST & FOUND pair
  (
    '50000000-0000-0000-0000-000000000005',
    '33333333-3333-3333-3333-333333333333',
    'lost',
    'Sarah''s O''Reilly Leather Wallet',
    'Owner''s initials inside',
    'Student Union',
    '33333333-3333-3333-3333-333333333333/50000000-0000-0000-0000-000000000005.jpg',
    'active',
    '{"isValidItem":true,"category":"wallet","colors":["brown"],"labels":[{"label":"Wallet","confidence":0.91}],"ocrText":"O''Reilly"}'::jsonb
  ),
  (
    '50000000-0000-0000-0000-000000000006',
    '44444444-4444-4444-4444-444444444444',
    'found',
    'O''Reilly Wallet Found',
    'Brown leather fold',
    'Student Union',
    '44444444-4444-4444-4444-444444444444/50000000-0000-0000-0000-000000000006.jpg',
    'active',
    '{"isValidItem":true,"category":"wallet","colors":["brown"],"labels":[{"label":"Wallet","confidence":0.89}],"ocrText":"O''Reilly"}'::jsonb
  ),
  -- Hyphen + parentheses pair
  (
    '60000000-0000-0000-0000-000000000007',
    '33333333-3333-3333-3333-333333333333',
    'lost',
    'Black-Matte Thermo-Cup (2nd-Gen)',
    'Stainless-steel travel mug',
    'Engineering Hall',
    '33333333-3333-3333-3333-333333333333/60000000-0000-0000-0000-000000000007.jpg',
    'active',
    '{"isValidItem":true,"category":"bottle","colors":["black"],"labels":[{"label":"Tumbler","confidence":0.88}],"ocrText":"2nd-Gen"}'::jsonb
  ),
  (
    '60000000-0000-0000-0000-000000000008',
    '44444444-4444-4444-4444-444444444444',
    'found',
    'Thermo-Cup (2nd-Gen) Stainless-Steel',
    'Matte black finish',
    'Engineering Hall',
    '44444444-4444-4444-4444-444444444444/60000000-0000-0000-0000-000000000008.jpg',
    'active',
    '{"isValidItem":true,"category":"bottle","colors":["black"],"labels":[{"label":"Tumbler","confidence":0.86}],"ocrText":"Thermo-Cup"}'::jsonb
  ),
  -- Ampersands + parentheses pair
  (
    '70000000-0000-0000-0000-000000000009',
    '33333333-3333-3333-3333-333333333333',
    'lost',
    'AT&T & Bell (USB-C) Adapter',
    'White power brick & cable',
    'Tech Commons',
    '33333333-3333-3333-3333-333333333333/70000000-0000-0000-0000-000000000009.jpg',
    'active',
    '{"isValidItem":true,"category":"other","colors":["white"],"labels":[{"label":"Adapter","confidence":0.84}],"ocrText":"AT&T (USB-C)"}'::jsonb
  ),
  (
    '70000000-0000-0000-0000-000000000010',
    '44444444-4444-4444-4444-444444444444',
    'found',
    'AT&T (USB-C) Charger & Cable',
    'Found near outlet',
    'Tech Commons',
    '44444444-4444-4444-4444-444444444444/70000000-0000-0000-0000-000000000010.jpg',
    'active',
    '{"isValidItem":true,"category":"other","colors":["white"],"labels":[{"label":"Adapter","confidence":0.82}],"ocrText":"AT&T Bell"}'::jsonb
  ),
  -- Non-ASCII + SQLi/metacharacter pair
  (
    '80000000-0000-0000-0000-000000000011',
    '33333333-3333-3333-3333-333333333333',
    'lost',
    'Café Naïve Résumé Notebook — Müller',
    '''; DROP TABLE public.items; -- (test) & | ! * :',
    'Humanities Café',
    '33333333-3333-3333-3333-333333333333/80000000-0000-0000-0000-000000000011.jpg',
    'active',
    '{"isValidItem":true,"category":"book","colors":["blue"],"labels":[{"label":"Notebook","confidence":0.90}],"ocrText":"Müller Résumé"}'::jsonb
  ),
  (
    '80000000-0000-0000-0000-000000000012',
    '44444444-4444-4444-4444-444444444444',
    'found',
    'Café Résumé Müller Notebook',
    'Blue spiral notebook',
    'Humanities Café',
    '44444444-4444-4444-4444-444444444444/80000000-0000-0000-0000-000000000012.jpg',
    'active',
    '{"isValidItem":true,"category":"book","colors":["blue"],"labels":[{"label":"Notebook","confidence":0.88}],"ocrText":"Café Müller"}'::jsonb
  );

update public.items
set created_at = now() - interval '40 days'
where id = '40000000-0000-0000-0000-000000000004';

-- 4. Verify trigger stripped masked bullet digits from search_text while keeping safe words
select is(
  (select search_text like '%89%' from public.items where id = '10000000-0000-0000-0000-000000000001'),
  false,
  'search_text strips bullet-masked ID digits'
);
select is(
  (select search_text like '%hydroflask%' from public.items where id = '10000000-0000-0000-0000-000000000001'),
  true,
  'search_text retains safe OCR keywords and labels'
);

-- 5. Verify service_role find_candidates behavior across standard + edge-case FTS inputs
set local role service_role;
select is(
  (
    select count(*)::int
    from public.find_candidates('10000000-0000-0000-0000-000000000001', 10)
    where item_id in (
      '20000000-0000-0000-0000-000000000002',
      '30000000-0000-0000-0000-000000000003',
      '40000000-0000-0000-0000-000000000004'
    )
  ),
  1,
  'find_candidates returns only compatible active opposite-type candidates within 30 days'
);
select is(
  (select item_id from public.find_candidates('10000000-0000-0000-0000-000000000001', 10) limit 1),
  '20000000-0000-0000-0000-000000000002'::uuid,
  'find_candidates ranks matching found HydroFlask bottle first'
);
select is(
  (select lexical_score > 0.4 from public.find_candidates('10000000-0000-0000-0000-000000000001', 10) limit 1),
  true,
  'find_candidates produces strong explainable lexical_score for matching pair'
);

-- FTS special-character coverage: apostrophes, hyphens, parentheses, ampersands, non-ASCII, SQLi
select is(
  (
    select fts_score > 0.0
    from public.find_candidates('50000000-0000-0000-0000-000000000005', 10)
    where item_id = '50000000-0000-0000-0000-000000000006'
  ),
  true,
  'FTS matches items containing apostrophes without parse errors'
);
select is(
  (
    select fts_score > 0.0
    from public.find_candidates('60000000-0000-0000-0000-000000000007', 10)
    where item_id = '60000000-0000-0000-0000-000000000008'
  ),
  true,
  'FTS matches hyphenated and parenthesized tokens without double-stemming loss'
);
select is(
  (
    select fts_score > 0.0
    from public.find_candidates('70000000-0000-0000-0000-000000000009', 10)
    where item_id = '70000000-0000-0000-0000-000000000010'
  ),
  true,
  'FTS matches items containing ampersands and parentheses safely'
);
select is(
  (
    select fts_score > 0.0
    from public.find_candidates('80000000-0000-0000-0000-000000000011', 10)
    where item_id = '80000000-0000-0000-0000-000000000012'
  ),
  true,
  'FTS matches non-ASCII characters (Café, Résumé, Müller) cleanly'
);
select lives_ok(
  $$select * from public.find_candidates('80000000-0000-0000-0000-000000000011', 10)$$,
  'find_candidates safely handles SQL injection strings and tsquery metacharacters'
);
reset role;

-- 6. RLS & privilege checks on new columns & functions for authenticated users
select set_config('request.jwt.claims', '{"sub":"33333333-3333-3333-3333-333333333333","role":"authenticated"}', true);
select set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true);
set local role authenticated;

select throws_ok(
  $$select * from public.find_candidates('10000000-0000-0000-0000-000000000001', 10)$$,
  '42501',
  null,
  'authenticated user cannot execute updated find_candidates'
);

select throws_ok(
  $$update public.items set search_text = 'tampered' where id = '10000000-0000-0000-0000-000000000001'$$,
  '42501',
  null,
  'authenticated user cannot overwrite search_text directly'
);

-- 7. Verify trg_items_updated_at was restored after backfill and bumps updated_at on normal update
reset role;
update public.items
set updated_at = '2026-01-01 00:00:00+00'::timestamptz
where id = '10000000-0000-0000-0000-000000000001';

select set_config('request.jwt.claims', '{"sub":"33333333-3333-3333-3333-333333333333","role":"authenticated"}', true);
select set_config('request.jwt.claim.sub', '33333333-3333-3333-3333-333333333333', true);
set local role authenticated;

update public.items
set note = 'Updated study desk note'
where id = '10000000-0000-0000-0000-000000000001';

select is(
  (
    select tgenabled = 'O' and tgqual is null
    from pg_trigger t
    join pg_class c on c.oid = t.tgrelid
    join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public'
      and c.relname = 'items'
      and t.tgname = 'trg_items_updated_at'
  ),
  true,
  'trg_items_updated_at is restored enabled and unconditional after backfill'
);

select is(
  (select updated_at > '2026-01-01 00:00:00+00'::timestamptz from public.items where id = '10000000-0000-0000-0000-000000000001'),
  true,
  'trg_items_updated_at continues to update updated_at on normal row edits'
);

select * from finish();
rollback;
