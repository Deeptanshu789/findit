# FindIt Architecture

## System Overview

FindIt combines a Flutter Android client (with on-device ML Kit Image Labeling and local dominant color extraction) and a Supabase backend (`ap-south-1` / Mumbai) running OCR.space Engine 2 and PostgreSQL Full-Text Search + `pg_trgm` lexical matching inside Edge Functions and Postgres RPCs. Zero paid Mistral APIs are used anywhere in the pipeline.

```mermaid
flowchart LR
  App["Flutter App (com.findit.campus)"] -->|1. On-device ML Kit Labels + Local Colors| App
  App -->|2. Progressive JPEG <= 900 KB| Storage["Supabase Storage (item-images private)"]
  App -->|3. Insert status=processing| DB["Postgres 17 + RLS + FTS/pg_trgm"]
  App -->|4. JWT POST /analyze-item + clientAnalysis| Edge["Edge Function (analyze-item)"]
  Edge -->|5. Service-role download + 900 KB check| Storage
  Edge -->|6. HTTPS POST multipart + apikey| OcrSpace["OCR.space Engine 2"]
  Edge -->|7. Validate clientAnalysis + mask OCR + status=analyzed| DB
  DB -->|8. AFTER UPDATE trigger + pg_net (Vault secrets)| MatchEdge["Edge Function (match-item)"]
  MatchEdge -->|9. find_candidates + 5-component scoring + ON CONFLICT DO NOTHING| DB
  DB -->|10. AFTER INSERT on matches -> notifications + status=active| Realtime["Supabase Realtime"]
  Realtime -->|11. Live feed, matches, unread badge| App
```

## On-Device Visual Analysis (`app/lib/core/utils/image_labeling.dart`)

- **Google ML Kit Image Labeling (`google_mlkit_image_labeling`)**:
  - Uses the bundled base Android model (`com.google.mlkit:image-labeling:17.0.9`) solely for object/scene labeling — **never** for OCR.
  - Filters out labels below the configurable confidence threshold (`0.50` default), deduplicates case-insensitively, sorts by confidence descending, and caps at `10` labels.
  - Gracefully degrades to empty labels if ML Kit returns nothing or if invoked in an environment without the native plugin.
  - **Known Limitation**: General-purpose ML Kit image labeling identifies broad object types (e.g., `Water bottle`, `Backpack`, `Mobile phone`), **not** brand names or fine-grained product models, and bundling the model increases the Android APK size.
- **Local Dominant Color Extraction**:
  - Decodes a `64x64` RGBA thumbnail via `dart:ui`, ignores transparent pixels, and classifies RGB/HSV values into the fixed allowlist (`black`, `white`, `gray`, `silver`, `red`, `orange`, `yellow`, `green`, `blue`, `navy`, `purple`, `pink`, `brown`, `gold`, `beige`).
- **Category Suggestion & User Override**:
  - `mapLabelsToCategory` maps detected labels + user title/note/location (or an explicit optional category choice in `PostScreen`) to FindIt's `ItemCategory` enum.

## Client Image Compression & Privacy Gate (`app/`)

- **Progressive 900 KB Compression (`app/lib/core/utils/image_compression.dart`)**:
  - Checks original bytes first; if the selected file is already a valid JPEG `<= 900 KB`, it is returned unmodified to preserve text sharpness and avoid generational loss.
  - Otherwise compresses from the original file (never recompressing already-compressed output) across progressive steps (`1280px` at quality `85 -> 75 -> 65 -> 55`, then `1024px` at `65 -> 55`) and stops on the first output `<= 900 KB`.
  - Throws `ImageSizeLimitException` with a clear user-facing prompt if the photo still exceeds `900 KB`.
- **External OCR Disclosure (`app/lib/features/post/post_screen.dart`)**:
  - Displays a persistent notice and requires an explicit first-submission acknowledgment dialog (`ocrPrivacyConsentProvider`) stating that original images are sent to OCR.space servers before FindIt masks ID numbers on the backend, while visual labeling and color extraction run locally.

## OCR.space Engine 2 Client (`supabase/functions/_shared/ocr_space.ts`)

### Request Contract

- **Endpoint**: `POST https://api.ocr.space/parse/image`
- **Authentication**: `apikey` HTTP header validated via `normalizeOcrSpaceApiKey` (trimmed, no control/whitespace/non-ASCII bytes; never sent in URLs).
- **Multipart Payload (`multipart/form-data`)**:
  - `file`: raw private image bytes downloaded by the service-role client (no public or signed URLs are shared).
  - `OCREngine=2` (Engine 2 exclusively; no Engine 1, Engine 3, or secondary OCR provider).
  - `language=auto`
  - `detectOrientation=true`
  - `isOverlayRequired=false`

### Response Parsing & Exit Code Handling

`parseOcrSpaceResponse` inspects both HTTP status and JSON response fields:

- **Top-level `OCRExitCode`**:
  - `1`: full success — extracts and joins all `ParsedResults` with `FileParseExitCode === 1`.
  - `2`: partial success — preserves successful `FileParseExitCode === 1` results (`ocrStatus = "partial"`, `outcomeCode = "OCR_PARTIAL"`).
  - `3`: parsing failure — classifies provider error and throws `OcrSpaceError`.
  - `4`: fatal processing error — classifies provider error and throws `OcrSpaceError`.
- **Per-result `FileParseExitCode`**:
  - `1`: valid page/image text.
  - `-10`: OCR engine parse error (`OCR_SPACE_PROCESSING_FAILED`).
  - `-20`: engine timeout (`OCR_SPACE_TIMEOUT`).
  - `-30`: request/format validation error (`OCR_SPACE_PROCESSING_FAILED` or classified key/quota/size error).
  - `-99`: unknown processing error (`OCR_SPACE_PROCESSING_FAILED`).
- **Empty OCR Output**: When OCR succeeds (`OCRExitCode` `1` or `2`) and yields no readable text after sanitization, `extractOcrWithOcrSpace` returns `{ ocrText: null, containsId: false, ocrStatus: "empty", outcomeCode: "OCR_EMPTY_RESULT" }`, allowing items without printed labels (e.g., plain bottles or keys) to proceed cleanly without failing.

### Privacy & Sanitization

- `sanitizeOcrText` collapses formatting noise, detects ID keywords and `4+` digit sequences, masks sensitive digits leaving only the last two (`••••••••34`), and enforces the `500`-character storage limit.
- Only sanitized `ocrText`, `containsId`, and safe metadata (`ocrProvider: "ocr_space"`, `ocrEngine: 2`, `ocrStatus`, `ocrOutcomeCode`) are persisted in `items.ai`. Raw OCR responses and extracted text are never logged.

### Error Codes, Timeouts & Retries

Typed `OcrSpaceErrorCode` values:

| Code | Retryable | Trigger |
| --- | --- | --- |
| `OCR_SPACE_NOT_CONFIGURED` | No | Missing or blank `OCR_SPACE_API_KEY` |
| `OCR_SPACE_INVALID_KEY` | No | Invalid key format, HTTP 401/403, or provider invalid-key message |
| `OCR_SPACE_QUOTA_EXCEEDED` | No | Monthly (25k) or daily (500/IP) quota message from provider |
| `OCR_IMAGE_TOO_LARGE` | No | Image exceeds 900 KB ceiling (checked pre-upload & pre-OCR) |
| `OCR_SPACE_PROCESSING_FAILED` | No | `OCRExitCode` 3/4, HTTP 4xx validation, malformed JSON, `-10`/`-30`/`-99` |
| `OCR_SPACE_RATE_LIMITED` | Yes | HTTP 429 or transient rate-limit message |
| `OCR_SPACE_TIMEOUT` | Yes | 15s `AbortController` timeout or `FileParseExitCode === -20` |
| `OCR_SPACE_NETWORK` | Yes | Transient network errors or HTTP 5xx responses |
| `OCR_EMPTY_RESULT` | N/A | Valid response containing no readable text (non-fatal) |

Retries use bounded exponential backoff (`400ms * 2^(attempt-1)`, max 3 attempts) strictly for transient network, timeout, `429`, and `5xx` errors.

## Server-Side Metadata Validation (`supabase/functions/_shared/item_metadata.ts`)

- `analyze-item` parses `clientAnalysis` with `ClientAnalysisInputSchema` (Zod), enforces bounds (`max 10` deduplicated labels, `max 5` allowlisted dominant colors), resolves the final category from user override / text & OCR keywords / ML Kit suggestion, sets `brand: null` (never inventing unverified brands), and sets `visionProvider: "mlkit_on_device"`.
- Generates deduplicated `searchKeywords` (excluding masked `•+\d*` runs) and updates `items.ai` and `items.status` exclusively under the service role.

## Lexical Candidate Search & Explainable Scoring (`20261211030000` + `scoring.ts`)

- **Database Layer (`supabase/migrations/20261211030000_fts_trgm_lexical_matching.sql`)**:
  - Enables `extensions.pg_trgm` and adds `search_text` + `search_tsv` columns on `public.items`, kept synchronized by the `SECURITY DEFINER` trigger `sync_item_search_fields` (which strips `•+\d*` masked tokens before indexing).
  - Adds GIN indexes (`idx_items_search_tsv_gin`, `idx_items_search_text_trgm_gin`, `idx_items_title_trgm_gin`).
  - Replaces `public.find_candidates(p_item_id uuid, p_limit int)` (restricted to `service_role`) using OR-joined `tsquery` (`ts_rank_cd`), `pg_trgm` `similarity`, category compatibility, and label/color Jaccard overlap.
  - **Explicit Scope**: This is lexical and attribute matching — **not** semantic embedding similarity. Legacy `public.item_vectors` from migration `20261210233500` is left untouched in schema history as deprecated/unused.
- **TypeScript Scoring (`supabase/functions/_shared/scoring.ts`)**:
  - `scoreCandidatePair` computes an explainable normalized lexical/attribute ranking score in `[0, 1]` combining FTS relevance, trigram similarity, ML Kit label overlap, category agreement, dominant color overlap, and safe OCR keyword overlap (automatically redistributing OCR weight when neither item has OCR text), without ever exposing OCR text in `reason`.
  - When integrating SQL `find_candidates` hints (`DbLexicalHints`), all 5 independent component scores (`fts_score`, `trigram_score`, `category_score`, `color_score`, `label_score`) are passed directly while SQL `lexical_score` is ignored to prevent double-counting.

## Automatic Matching Engine & Live Notifications (`20261211040000` + `match-item`)

1. **Async Trigger Flow (Option A)**:
   - `analyze-item` ends with `status = 'analyzed'`.
   - `trg_items_enqueue_matching` (`AFTER UPDATE OF status` when `OLD.status IS DISTINCT FROM 'analyzed' AND NEW.status = 'analyzed'`) calls `enqueue_item_matching(NEW.id)`.
   - `enqueue_item_matching` reads `project_url` and `service_role_key` from `vault.decrypted_secrets`, marks `match_status = 'queued'`, increments `match_attempts`, and dispatches an async `net.http_post` to `/functions/v1/match-item` sending the secret in the `apikey` header only (no `Authorization: Bearer`).
2. **Matching Edge Function (`supabase/functions/match-item/index.ts` & `_shared/matching.ts`)**:
   - Configured in `supabase/config.jsonc` (`functions.match-item.verify_jwt = false`) and wrapped with `@supabase/server` `withSupabase({ auth: ['user', 'secret'] })`. Internal `secret` callers authenticate via `apikey` and use `ctx.supabaseAdmin`; user-triggered retries authenticate via JWKS-verified `Authorization: Bearer` JWT (`'user'` mode) and enforce owner-only authorization (`item.owner_id === ctx.userClaims.id`) before running matching. Unauthenticated, anonymous, publishable-only, non-owner, and invalid-credential requests fail with `401`/`403`.
   - Fetches opposite-type `'active'` candidates via `find_candidates`, excludes same-owner items unconditionally, filters at `MATCH_SCORE_THRESHOLD` (`0.55` default), persists up to 5 qualifying matches using `ON CONFLICT (lost_item_id, found_item_id) DO NOTHING` (preserving existing `confirmed`/`rejected` rows), and flips `status = 'active'`, `match_status = 'completed'`, `matched_at = now()` **only after success**.
   - On failure, `status` remains `'analyzed'` and `match_status = 'failed'` with `match_error_code` recorded.
3. **Atomic Notifications & Reliability**:
   - `trg_matches_create_notifications` (`AFTER INSERT ON public.matches`) inserts 1 notification per participant (`lost_item.owner_id`, `found_item.owner_id`) guarded by unique index `idx_notifications_user_match_unique` (`WHERE match_id IS NOT NULL`), sanitizing masked digits and never leaking OCR text.
   - `pg_cron` job `findit-retry-analyzed-matching` runs `retry_failed_item_matching` every 2 minutes to inspect `net._http_response` failures and re-enqueue stale `'analyzed'` items.
4. **Flutter Live Sync (`app/lib/features/matches/`)**:
   - `matchesRealtimeSyncProvider` listens to `postgres_changes` on `public.matches` to refresh `matchesListProvider` and `matchDetailProvider` automatically.
   - `notificationsStreamProvider` and `unreadNotificationsCountProvider` power the unread badge on the Matches tab and notifications bottom sheet (marking individual or all notifications `read = true` under RLS).
   - Owners can trigger `match-item` manually from `ItemDetailScreen` if an item remains in `status = 'analyzed'`.
