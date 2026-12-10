-- ==============================================================================
-- Migration 3: Replace Mistral Vector Search with Postgres FTS + pg_trgm
-- Note: Legacy table public.item_vectors and index idx_item_vectors_embedding_hnsw
-- are intentionally retained unused during transition; the vector pipeline is
-- deprecated and no longer called by runtime Edge Functions.
-- ==============================================================================

create extension if not exists pg_trgm with schema extensions;

-- ------------------------------------------------------------------------------
-- Normalized search text & tsvector columns on public.items
-- (Authenticated users cannot write search_text / search_tsv due to column grants)
-- ------------------------------------------------------------------------------
alter table public.items
  add column if not exists search_text text not null default '',
  add column if not exists search_tsv tsvector not null default ''::tsvector;

create or replace function public.extract_ai_label_terms(p_ai jsonb)
returns text
language sql
immutable
set search_path = ''
as $$
  select coalesce(
    pg_catalog.string_agg(
      distinct pg_catalog.btrim(
        case
          when pg_catalog.jsonb_typeof(elem) = 'object' then coalesce(elem ->> 'label', '')
          when pg_catalog.jsonb_typeof(elem) = 'string' then pg_catalog.btrim(elem::text, '"')
          else ''
        end
      ),
      ' '
    ),
    ''
  )
  from pg_catalog.jsonb_array_elements(
    case
      when p_ai is not null and pg_catalog.jsonb_typeof(p_ai -> 'labels') = 'array' then p_ai -> 'labels'
      else '[]'::jsonb
    end
  ) as elem;
$$;

create or replace function public.extract_jsonb_text_array(p_arr jsonb)
returns text
language sql
immutable
set search_path = ''
as $$
  select coalesce(
    pg_catalog.string_agg(distinct pg_catalog.btrim(elem::text, '"'), ' '),
    ''
  )
  from pg_catalog.jsonb_array_elements(
    case
      when p_arr is not null and pg_catalog.jsonb_typeof(p_arr) = 'array' then p_arr
      else '[]'::jsonb
    end
  ) as elem
  where pg_catalog.jsonb_typeof(elem) = 'string';
$$;

create or replace function public.build_item_search_text(
  p_title text,
  p_note text,
  p_location_text text,
  p_ai jsonb
)
returns text
language sql
immutable
set search_path = ''
as $$
  select pg_catalog.btrim(
    pg_catalog.regexp_replace(
      pg_catalog.lower(
        pg_catalog.concat_ws(
          ' ',
          coalesce(p_title, ''),
          coalesce(p_note, ''),
          coalesce(p_location_text, ''),
          coalesce(p_ai ->> 'category', ''),
          coalesce(p_ai ->> 'brand', ''),
          coalesce(p_ai ->> 'description', ''),
          public.extract_jsonb_text_array(p_ai -> 'colors'),
          public.extract_jsonb_text_array(p_ai -> 'features'),
          public.extract_ai_label_terms(p_ai),
          -- Strip masked bullet ID tokens (e.g. ••••••••34) before indexing
          pg_catalog.regexp_replace(coalesce(p_ai ->> 'ocrText', ''), '•+\d*', ' ', 'g')
        )
      ),
      '\s+',
      ' ',
      'g'
    )
  );
$$;

create or replace function public.sync_item_search_fields()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  new.search_text := public.build_item_search_text(
    new.title,
    new.note,
    new.location_text,
    new.ai
  );
  new.search_tsv := pg_catalog.to_tsvector(
    'pg_catalog.english',
    coalesce(new.search_text, '')
  );
  return new;
end;
$$;

revoke all on function public.extract_ai_label_terms(jsonb) from public, anon, authenticated;
revoke all on function public.extract_jsonb_text_array(jsonb) from public, anon, authenticated;
revoke all on function public.build_item_search_text(text, text, text, jsonb) from public, anon, authenticated;
revoke all on function public.sync_item_search_fields() from public, anon, authenticated;

drop trigger if exists trg_items_sync_search_fields on public.items;
create trigger trg_items_sync_search_fields
  before insert or update of title, note, location_text, ai
  on public.items
  for each row
  execute function public.sync_item_search_fields();

-- ------------------------------------------------------------------------------
-- Safe search-field backfill preserving existing updated_at values:
-- Gate trg_items_updated_at on a transaction-local GUC instead of disabling
-- triggers (which would affect concurrent sessions or unrelated triggers),
-- backfill search_text / search_tsv, then restore trg_items_updated_at.
-- ------------------------------------------------------------------------------
create or replace trigger trg_items_updated_at
  before update on public.items
  for each row
  when (pg_catalog.current_setting('findit.preserve_updated_at', true) is distinct from 'on')
  execute function public.set_updated_at();

do $$
begin
  perform pg_catalog.set_config('findit.preserve_updated_at', 'on', true);

  update public.items
  set search_text = public.build_item_search_text(title, note, location_text, ai),
      search_tsv = pg_catalog.to_tsvector(
        'pg_catalog.english',
        coalesce(public.build_item_search_text(title, note, location_text, ai), '')
      );

  perform pg_catalog.set_config('findit.preserve_updated_at', 'off', true);
end;
$$;

create or replace trigger trg_items_updated_at
  before update on public.items
  for each row
  execute function public.set_updated_at();

-- GIN indexes for Full-Text Search and pg_trgm similarity
create index if not exists idx_items_search_tsv_gin
  on public.items using gin (search_tsv);

create index if not exists idx_items_search_text_trgm_gin
  on public.items using gin (search_text extensions.gin_trgm_ops);

create index if not exists idx_items_title_trgm_gin
  on public.items using gin (pg_catalog.lower(title) extensions.gin_trgm_ops);

-- ------------------------------------------------------------------------------
-- Category compatibility & array overlap helpers for explainable lexical scoring
-- ------------------------------------------------------------------------------
create or replace function public.are_categories_compatible(
  p_cat_a text,
  p_cat_b text
)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select
    coalesce(p_cat_a, 'other') = coalesce(p_cat_b, 'other')
    or coalesce(p_cat_a, 'other') = 'other'
    or coalesce(p_cat_b, 'other') = 'other'
    or (
      coalesce(p_cat_a, 'other') in ('wallet', 'id_card')
      and coalesce(p_cat_b, 'other') in ('wallet', 'id_card')
    );
$$;

create or replace function public.compute_text_array_jaccard(
  p_a text[],
  p_b text[]
)
returns double precision
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_inter int;
  v_union int;
begin
  if coalesce(pg_catalog.array_length(p_a, 1), 0) = 0
     or coalesce(pg_catalog.array_length(p_b, 1), 0) = 0 then
    return 0.0;
  end if;

  select pg_catalog.count(*) into v_inter
  from (
    select pg_catalog.unnest(p_a) as val
    intersect
    select pg_catalog.unnest(p_b) as val
  ) inter;

  select pg_catalog.count(*) into v_union
  from (
    select pg_catalog.unnest(p_a) as val
    union
    select pg_catalog.unnest(p_b) as val
  ) uni;

  if v_union = 0 then
    return 0.0;
  end if;

  return v_inter::double precision / v_union::double precision;
end;
$$;

create or replace function public.ai_label_array(p_ai jsonb)
returns text[]
language sql
immutable
set search_path = ''
as $$
  select coalesce(
    pg_catalog.array_agg(distinct pg_catalog.lower(pg_catalog.btrim(
      case
        when pg_catalog.jsonb_typeof(elem) = 'object' then coalesce(elem ->> 'label', '')
        when pg_catalog.jsonb_typeof(elem) = 'string' then pg_catalog.btrim(elem::text, '"')
        else ''
      end
    ))) filter (
      where pg_catalog.btrim(
        case
          when pg_catalog.jsonb_typeof(elem) = 'object' then coalesce(elem ->> 'label', '')
          when pg_catalog.jsonb_typeof(elem) = 'string' then pg_catalog.btrim(elem::text, '"')
          else ''
        end
      ) <> ''
    ),
    array[]::text[]
  )
  from pg_catalog.jsonb_array_elements(
    case
      when p_ai is not null and pg_catalog.jsonb_typeof(p_ai -> 'labels') = 'array' then p_ai -> 'labels'
      else '[]'::jsonb
    end
  ) as elem;
$$;

create or replace function public.ai_color_array(p_ai jsonb)
returns text[]
language sql
immutable
set search_path = ''
as $$
  select coalesce(
    pg_catalog.array_agg(distinct pg_catalog.lower(pg_catalog.btrim(elem::text, '"')))
      filter (where pg_catalog.btrim(elem::text, '"') <> ''),
    array[]::text[]
  )
  from pg_catalog.jsonb_array_elements(
    case
      when p_ai is not null and pg_catalog.jsonb_typeof(p_ai -> 'colors') = 'array' then p_ai -> 'colors'
      else '[]'::jsonb
    end
  ) as elem
  where pg_catalog.jsonb_typeof(elem) = 'string';
$$;

revoke all on function public.are_categories_compatible(text, text) from public, anon, authenticated;
revoke all on function public.compute_text_array_jaccard(text[], text[]) from public, anon, authenticated;
revoke all on function public.ai_label_array(jsonb) from public, anon, authenticated;
revoke all on function public.ai_color_array(jsonb) from public, anon, authenticated;

-- ------------------------------------------------------------------------------
-- Replace vector-based find_candidates with FTS + pg_trgm lexical candidate search
-- Remains strictly service_role only (SECURITY DEFINER, SET search_path = '').
-- ------------------------------------------------------------------------------
drop function if exists public.find_candidates(uuid, int);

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
        extensions.word_similarity(pg_catalog.lower(v_title), i.search_text),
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
      and i.status = 'active'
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
