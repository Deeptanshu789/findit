# FindIt — Campus Lost & Found

FindIt is an Android-first campus Lost & Found application built with Flutter, Supabase (Postgres 17 + Full-Text Search & `pg_trgm` + private Storage + Realtime + Deno Edge Functions), on-device **Google ML Kit Image Labeling**, and **OCR.space Engine 2**.

## Stack Overview

- **Mobile App (`app/`)**: Flutter (`com.findit.campus`), Material 3, Riverpod, `go_router`, `supabase_flutter`, `image_picker`, `flutter_image_compress`, `google_mlkit_image_labeling` (bundled base model).
- **Backend (`supabase/`)**: Supabase Auth (email/password), Postgres 17 with RLS + column-level grants, `pg_trgm` + `tsvector` GIN indexes, private `item-images` Storage bucket, Supabase Realtime, and Deno 2 Edge Functions.
- **On-Device Vision (`app/lib/core/utils/image_labeling.dart`)**: Google ML Kit Image Labeling (object labels only; never used for OCR) + local dominant color classification into a fixed allowlist.
- **OCR (`supabase/functions/_shared/ocr_space.ts`)**: **OCR.space Engine 2** exclusively (`https://api.ocr.space/parse/image`).
- **Candidate Search & Scoring (`supabase/migrations/20261211030000_fts_trgm_lexical_matching.sql`, `supabase/functions/_shared/scoring.ts`)**: PostgreSQL Full-Text Search + `pg_trgm` trigram similarity + category/color/label/OCR overlap (zero paid Mistral API calls).

## Zero-Mistral Analysis & Matching Pipeline

| Stage | Provider | Execution | Auth Secret | Cost & Limitations |
| --- | --- | --- | --- | --- |
| **Visual Labels & Colors** | Google ML Kit Image Labeling + local RGBA color classifier | On-device (Android) | None | Free, offline; bundled model increases APK size; detects general labels (e.g. `Bottle`, `Backpack`), **not** brand names or specific product models |
| **Text Recognition (OCR)** | OCR.space Engine 2 (`OCREngine=2`) | Server-side (`analyze-item` Edge Function) | `OCR_SPACE_API_KEY` (server-only) | Free tier: 25,000 req/month, 500 req/day per IP, 1 MB raw limit (app enforces 900 KB ceiling) |
| **Candidate Matching** | Postgres FTS (`tsvector`) + `pg_trgm` + TS scoring | Postgres RPC (`find_candidates`) + Edge | Service role only | Free, lexical/attribute matching (not semantic vector embeddings) |

> **Legacy Vector Schema Note:** The earlier `public.item_vectors` table and `pgvector` HNSW index from migration `20261210233500` remain in schema history as deprecated/unused so previously applied migrations stay immutable. Active matching uses `public.items.search_text` / `search_tsv` via `find_candidates`.

## OCR.space Engine 2 Configuration & Limits

- **Endpoint**: `POST https://api.ocr.space/parse/image`
- **Authentication**: `apikey` HTTP header read from `OCR_SPACE_API_KEY` in Supabase Edge Function secrets (never sent in URL query params, never bundled into Flutter, never logged).
- **Fixed Multipart Fields**:
  - `file`: private item image bytes downloaded server-side via Supabase service role (no public or signed URLs sent to OCR.space)
  - `OCREngine=2` (exclusive; no Engine 1/3 or external/local OCR fallbacks)
  - `language=auto`
  - `detectOrientation=true`
  - `isOverlayRequired=false`
- **Free-Tier Quotas & Image Size**:
  - **25,000** Engine 1/2 requests/month
  - **500** requests/day per IP
  - **1 MB** maximum payload — FindIt enforces a **900 KB** ceiling both in Flutter ([`image_compression.dart`](app/lib/core/utils/image_compression.dart)) and in the `analyze-item` Edge Function (`OCR_IMAGE_TOO_LARGE`).

## Privacy & Data Handling

1. **External Transmission Disclosure**: Before a user's first OCR submission, the app displays both an inline notice and a confirmation modal explaining that the original photo is transmitted to OCR.space servers for text extraction **before** FindIt masks sensitive ID digits on its backend, while visual labeling and color extraction remain on-device.
2. **Server-Side Masking**: [`sanitizeOcrText`](supabase/functions/_shared/ocr_space.ts) strips markdown/formatting noise, detects ID keywords (`student id`, `roll no`, `passport`, `aadhaar`, etc.) or `4+` digit sequences, masks digits leaving only the last 2 (`••••••••34`), and truncates text to 500 characters before persisting to `items.ai.ocrText`. Furthermore, masked tokens (`•+\d*`) are stripped before indexing `items.search_text` and `items.search_tsv`.
3. **Logging & Storage**: API keys, `apikey` headers, raw OCR text, and complete OCR.space payloads are never logged. Private images remain isolated in `item-images/{owner_uid}/{item_id}.jpg`.
4. **Server-Authoritative Writes**: Flutter never writes `items.ai` or `items.status = 'active'` directly; `analyze-item` validates `clientAnalysis` via `validateAndBuildAiMetadata` and writes `ai` and `status` using the service role.

## Local Setup & Secrets

### 1. Flutter Config

Copy `app/assets/config/app_config.example.json` to `app/assets/config/app_config.json` (git-ignored) and fill in your Supabase URL and publishable key.

### 2. Supabase Edge Function Secrets (Server-Only)

Register a free OCR.space API key at `https://ocr.space/ocrapi`, then store the secret on the linked Supabase project (never commit secrets or place them in `.env` / Flutter):

```bash
npx supabase secrets set OCR_SPACE_API_KEY='YOUR_OCR_SPACE_API_KEY' --remote=jvlkeqlnumyynsdggoxs
```

Verify secret names (without printing values):

```bash
npx supabase secrets list --remote=jvlkeqlnumyynsdggoxs
```

## Verification Commands

```bash
# Edge Function checks & unit tests (Deno 2.1.4)
docker run --rm --user "$(id -u):$(id -g)" -e DENO_DIR=/tmp/deno-cache \
  -v "$PWD:/workspace" -w /workspace/supabase/functions denoland/deno:2.1.4 \
  sh -c "deno fmt --check && deno lint && deno check analyze-item/index.ts _shared/item_metadata.ts _shared/ocr_space.ts _shared/scoring.ts _shared/logger.ts _shared/item_metadata_test.ts _shared/ocr_space_test.ts _shared/scoring_test.ts && deno test _shared/item_metadata_test.ts _shared/ocr_space_test.ts _shared/scoring_test.ts"

# Local Postgres migrations + pgTAP RLS & FTS/pg_trgm tests
npx supabase db reset && npx supabase test db

# Flutter formatting, static analysis, tests, and Android debug build
cd app && dart format --output=none --set-exit-if-changed lib test && flutter analyze && flutter test && flutter build apk --debug

# Secret scan
./scripts/check-secrets.sh
```
