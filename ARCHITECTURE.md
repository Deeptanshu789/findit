# FindIt Architecture

## System Overview

FindIt combines a Flutter Android client with a Supabase backend (`ap-south-1` / Mumbai) and isolated server-side AI stages inside Edge Functions. All third-party AI API keys remain strictly on Supabase Edge Functions.

```mermaid
flowchart LR
  App["Flutter App (com.findit.campus)"] -->|1. Progressive JPEG <= 900 KB| Storage["Supabase Storage (item-images private)"]
  App -->|2. Insert status=processing| DB["Postgres 17 + RLS + pgvector"]
  App -->|3. JWT POST /analyze-item| Edge["Edge Function (analyze-item)"]
  Edge -->|4. Service-role download + 900 KB check| Storage
  Edge -->|5a. HTTPS POST multipart + apikey| OcrSpace["OCR.space Engine 2"]
  Edge -->|5b. HTTPS POST base64 + Bearer| MistralVision["Mistral Vision (mistral-small-latest)"]
  Edge -->|6. Masked OCR + Vision JSON -> 1024-dim embed| MistralEmbed["Mistral Embeddings (mistral-embed)"]
  Edge -->|7. Persist vectors, masked AI JSON, status=active| DB
  DB -->|8. Live item status updates| App
```

## Client Image Compression & Privacy Gate (`app/`)

- **Progressive 900 KB Compression (`app/lib/core/utils/image_compression.dart`)**:
  - Checks original bytes first; if the selected file is already a valid JPEG `<= 900 KB`, it is returned unmodified to preserve text sharpness and avoid generational loss.
  - Otherwise compresses from the original file (never recompressing already-compressed output) across progressive steps (`1280px` at quality `85 -> 75 -> 65 -> 55`, then `1024px` at `65 -> 55`) and stops on the first output `<= 900 KB`.
  - Throws `ImageSizeLimitException` with a clear user-facing prompt if the photo still exceeds `900 KB`.
- **External OCR Disclosure (`app/lib/features/post/post_screen.dart`)**:
  - Displays a persistent notice and requires an explicit first-submission acknowledgment dialog (`ocrPrivacyConsentProvider`) stating that original images are sent to OCR.space servers before FindIt masks ID numbers on the backend.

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

## Mistral Vision & Embeddings Isolation (`supabase/functions/_shared/mistral.ts`)

- `analyzeImageWithMistralVision` (`mistral-small-latest`) and `createMistralEmbedding` (`mistral-embed`, `1024`-dim) remain isolated from OCR.space.
- Both share `normalizeMistralApiKey` and `buildMistralHeaders` to prevent header-parsing `TypeError`s from being retried as network errors.
- **Billing Note**: While OCR uses OCR.space's free tier (within 25,000/month, 500/day/IP, and <= 900 KB/image), Mistral Vision and Embeddings still require active Mistral billing; an unbilled Mistral account causes `analyze-item` to fail with `MISTRAL_VISION_HTTP_402`.
