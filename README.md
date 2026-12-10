# FindIt — Campus Lost & Found

FindIt is an Android-first campus Lost & Found application built with Flutter, Supabase (Postgres + pgvector + private Storage + Realtime + Deno Edge Functions), OCR.space Engine 2, and Mistral AI.

## Stack Overview

- **Mobile App (`app/`)**: Flutter (`com.findit.campus`), Material 3, Riverpod, `go_router`, `supabase_flutter`, `image_picker`, `flutter_image_compress`.
- **Backend (`supabase/`)**: Supabase Auth (email/password), Postgres 17 with RLS + column-level grants, `pgvector` (1024-dim HNSW cosine index), private `item-images` Storage bucket, Supabase Realtime, and Deno 2 Edge Functions.
- **OCR (`supabase/functions/_shared/ocr_space.ts`)**: **OCR.space Engine 2** exclusively (`https://api.ocr.space/parse/image`).
- **Vision & Embeddings (`supabase/functions/_shared/mistral.ts`)**: Mistral Vision (`mistral-small-latest`) and Mistral Embeddings (`mistral-embed`, 1024 dimensions), called only from Supabase Edge Functions.

## AI Pipeline Separation & Billing Dependency

FindIt separates text recognition from visual classification and vector embeddings:

| Stage | Provider | Model / Engine | Auth Secret (Server-Only) | Billing / Tier Notes |
| --- | --- | --- | --- | --- |
| **OCR** | OCR.space | Engine 2 (`OCREngine=2`) | `OCR_SPACE_API_KEY` | Free tier: 25,000 req/month, 500 req/day per IP, 1 MB raw limit (app enforces 900 KB ceiling) |
| **Vision** | Mistral AI | `mistral-small-latest` | `MISTRAL_API_KEY` | **Paid API dependency** (requires active Mistral billing/credits; fails with `MISTRAL_VISION_HTTP_402` if unbilled) |
| **Embeddings** | Mistral AI | `mistral-embed` (`1024`-dim) | `MISTRAL_API_KEY` | **Paid API dependency** (requires active Mistral billing/credits) |

> **Important:** Migrating OCR to OCR.space eliminates Mistral OCR usage only. The full `analyze-item` pipeline still depends on Mistral Vision and Mistral Embeddings and is **not** completely free while paid Mistral models remain active.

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

1. **External Transmission Disclosure**: Before a user's first OCR submission, the app displays both an inline notice and a confirmation modal explaining that the original photo is transmitted to OCR.space servers for text extraction **before** FindIt masks sensitive ID digits on its backend.
2. **Server-Side Masking**: [`sanitizeOcrText`](supabase/functions/_shared/ocr_space.ts) strips markdown/formatting noise, detects ID keywords (`student id`, `roll no`, `passport`, `aadhaar`, etc.) or `4+` digit sequences, masks digits leaving only the last 2 (`••••••••34`), and truncates text to 500 characters before persisting to `items.ai.ocrText`.
3. **Logging & Storage**: API keys, `apikey` headers, raw OCR text, and complete OCR.space payloads are never logged. Private images remain isolated in `item-images/{owner_uid}/{item_id}.jpg`.

## Local Setup & Secrets

### 1. Flutter Config

Copy `app/assets/config/app_config.example.json` to `app/assets/config/app_config.json` (git-ignored) and fill in your Supabase URL and publishable key.

### 2. Supabase Edge Function Secrets (Server-Only)

Register a free OCR.space API key at `https://ocr.space/ocrapi`, then store secrets on the linked Supabase project (never commit secrets or place them in `.env` / Flutter):

```bash
npx supabase secrets set OCR_SPACE_API_KEY='YOUR_OCR_SPACE_API_KEY' --remote=jvlkeqlnumyynsdggoxs
npx supabase secrets set MISTRAL_API_KEY='YOUR_MISTRAL_API_KEY' --remote=jvlkeqlnumyynsdggoxs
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
  sh -c "deno fmt --check && deno lint && deno check analyze-item/index.ts _shared/mistral.ts _shared/ocr_space.ts _shared/logger.ts _shared/mistral_test.ts _shared/ocr_space_test.ts && deno test _shared/mistral_test.ts _shared/ocr_space_test.ts"

# Flutter static analysis, tests, and Android debug build
cd app && flutter analyze && flutter test && flutter build apk --debug

# Secret scan
./scripts/check-secrets.sh
```
