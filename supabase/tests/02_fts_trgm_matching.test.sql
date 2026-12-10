begin;

select plan(12);

-- 1. pg_trgm extension and GIN indexes exist, and legacy item_vectors remains intact
select has_extension('extensions', 'pg_trgm', 'pg_trgm extension is installed');
select has_index('public', 'items', 'idx_items_search_tsv_gin', 'FTS GIN index exists on items.search_tsv');
select has_index('public', 'items', 'idx_items_search_text_trgm_gin', 'Trigram GIN index exists on items.search_text');
select has_index('public', 'items', 'idx_items_title_trgm_gin', 'Trigram GIN index exists on lower(items.title)');
select has_table('public', 'item_vectors', 'legacy item_vectors table is preserved unused during deprecation');

-- 2. Seed users & diverse items for lexical/trigram/category/colour matching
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
  );

update public.items
set created_at = now() - interval '40 days'
where id = '40000000-0000-0000-0000-000000000004';

-- 3. Verify trigger stripped masked bullet digits from search_text while keeping safe words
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

-- 4. Verify service_role find_candidates returns only the valid compatible active candidate
set local role service_role;
select is(
  (select count(*)::int from public.find_candidates('10000000-0000-0000-0000-000000000001', 10)),
  1,
  'find_candidates returns only compatible active opposite-type candidates within 30 days'
);
select is(
  (select item_id from public.find_candidates('10000000-0000-0000-0000-000000000001', 10) limit 1),
  '20000000-0000-0000-0000-000000000002'::uuid,
  'find_candidates selects matching found HydroFlask bottle'
);
select is(
  (select lexical_score > 0.4 from public.find_candidates('10000000-0000-0000-0000-000000000001', 10) limit 1),
  true,
  'find_candidates produces strong explainable lexical_score for matching pair'
);
reset role;

-- 5. RLS & privilege checks on new columns & functions for authenticated users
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

select * from finish();
rollback;
