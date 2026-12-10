export const OCR_SPACE_ENDPOINT = "https://api.ocr.space/parse/image";
export const OCR_SPACE_ENGINE = "2";
export const OCR_SPACE_LANGUAGE = "auto";
export const OCR_SPACE_MAX_IMAGE_BYTES = 900 * 1024; // 900 KB safe ceiling below OCR.space Free 1 MB limit
export const OCR_SPACE_MAX_TEXT_LENGTH = 500;
export const OCR_SPACE_DEFAULT_TIMEOUT_MS = 15_000;

export type OcrSpaceErrorCode =
  | "OCR_SPACE_NOT_CONFIGURED"
  | "OCR_SPACE_INVALID_KEY"
  | "OCR_SPACE_RATE_LIMITED"
  | "OCR_SPACE_QUOTA_EXCEEDED"
  | "OCR_SPACE_TIMEOUT"
  | "OCR_SPACE_NETWORK"
  | "OCR_SPACE_PROCESSING_FAILED"
  | "OCR_IMAGE_TOO_LARGE"
  | "OCR_EMPTY_RESULT";

export class OcrSpaceError extends Error {
  constructor(
    public readonly errorCode: OcrSpaceErrorCode,
    message: string,
    public readonly statusCode: number = 502,
    public readonly retryable: boolean = false,
  ) {
    super(message);
    this.name = "OcrSpaceError";
  }
}

export interface OcrSpaceParsedResult {
  TextOrientation?: string;
  FileParseExitCode?: number;
  ParsedText?: string;
  ErrorMessage?: string | string[] | null;
  ErrorDetails?: string | null;
}

export interface OcrSpaceApiResponse {
  ParsedResults?: OcrSpaceParsedResult[] | null;
  OCRExitCode?: number;
  IsErroredOnProcessing?: boolean;
  ErrorMessage?: string | string[] | null;
  ErrorDetails?: string | null;
  ProcessingTimeInMilliseconds?: string | number | null;
}

export type OcrStatus = "success" | "partial" | "empty";

export interface OcrSpaceExtractionResult {
  ocrText: string | null;
  containsId: boolean;
  ocrStatus: OcrStatus;
  outcomeCode: "OCR_OK" | "OCR_PARTIAL" | "OCR_EMPTY_RESULT";
  provider: "ocr_space";
  engine: 2;
  processingTimeMs: number | null;
}

export interface OcrSpaceRequestOptions {
  fetchImpl?: typeof fetch;
  sleepImpl?: (ms: number) => Promise<void>;
  maxAttempts?: number;
  baseDelayMs?: number;
  timeoutMs?: number;
  filename?: string;
}

const defaultSleep = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));

const ID_KEYWORD_REGEX =
  /\b(student\s*id|id\s*no\.?|roll\s*no\.?|reg(istration)?\s*no\.?|matric|enrollment|campus\s*id|dob|date\s*of\s*birth|ssn|passport|aadhaar|aadhar|driver'?s?\s*licen[cs]e|dl\s*no\.?)\b/i;

/**
 * Normalizes OCR output, detects student-ID or long numeric sequences,
 * masks all digits except the last two in sensitive sequences, and caps
 * the persisted string at 500 characters.
 */
export function sanitizeOcrText(rawText: string): {
  ocrText: string | null;
  containsId: boolean;
} {
  const cleaned = rawText
    .replace(/!\[[^\]]*\]\([^)]*\)/g, " ")
    .replace(/\[tbl-\d+\.html\]\([^)]*\)/g, " ")
    .replace(/[\r\n\t]+/g, " ")
    .replace(/[#*_`>|]+/g, " ")
    .replace(/\s+/g, " ")
    .trim();

  if (!cleaned) {
    return { ocrText: null, containsId: false };
  }

  const hasLongDigits = /\d{4,}/.test(cleaned);
  const hasIdKeyword = ID_KEYWORD_REGEX.test(cleaned);
  const containsId = hasLongDigits || hasIdKeyword;

  let safeText = cleaned;
  if (containsId) {
    safeText = safeText.replace(/\d{4,}/g, (digits) => {
      const hidden = "•".repeat(digits.length - 2);
      return `${hidden}${digits.slice(-2)}`;
    });
  }

  if (safeText.length > OCR_SPACE_MAX_TEXT_LENGTH) {
    safeText = safeText.slice(0, OCR_SPACE_MAX_TEXT_LENGTH).trimEnd();
  }

  return {
    ocrText: safeText.length > 0 ? safeText : null,
    containsId,
  };
}

/**
 * Validates and trims OCR_SPACE_API_KEY before placing it into HTTP headers.
 */
export function normalizeOcrSpaceApiKey(rawKey: string): string {
  if (typeof rawKey !== "string") {
    throw new OcrSpaceError(
      "OCR_SPACE_NOT_CONFIGURED",
      "OCR_SPACE_API_KEY is missing.",
      500,
      false,
    );
  }

  const trimmed = rawKey.trim();
  if (trimmed.length === 0) {
    throw new OcrSpaceError(
      "OCR_SPACE_NOT_CONFIGURED",
      "OCR_SPACE_API_KEY is missing or empty.",
      500,
      false,
    );
  }

  for (let i = 0; i < trimmed.length; i++) {
    const code = trimmed.charCodeAt(i);
    if (code <= 0x20 || code >= 0x7f) {
      throw new OcrSpaceError(
        "OCR_SPACE_INVALID_KEY",
        "OCR_SPACE_API_KEY contains invalid control characters, whitespace, or non-ASCII bytes.",
        500,
        false,
      );
    }
  }

  return trimmed;
}

export function buildOcrSpaceHeaders(rawKey: string): Headers {
  const apiKey = normalizeOcrSpaceApiKey(rawKey);
  try {
    const headers = new Headers();
    headers.set("apikey", apiKey);
    return headers;
  } catch {
    throw new OcrSpaceError(
      "OCR_SPACE_INVALID_KEY",
      "Failed to construct valid HTTP headers for OCR.space request.",
      500,
      false,
    );
  }
}

function extensionForMime(mimeType: string): string {
  const normalized = mimeType.toLowerCase();
  if (normalized === "image/png") return "png";
  if (normalized === "image/webp") return "webp";
  return "jpg";
}

export function buildOcrSpaceFormData(
  imageBytes: Uint8Array,
  mimeType: string,
  filename?: string,
): FormData {
  if (imageBytes.byteLength === 0) {
    throw new OcrSpaceError(
      "OCR_SPACE_PROCESSING_FAILED",
      "Cannot submit an empty image to OCR.space.",
      400,
      false,
    );
  }

  if (imageBytes.byteLength > OCR_SPACE_MAX_IMAGE_BYTES) {
    throw new OcrSpaceError(
      "OCR_IMAGE_TOO_LARGE",
      `Image size ${imageBytes.byteLength} bytes exceeds the 900 KB (${OCR_SPACE_MAX_IMAGE_BYTES} bytes) OCR limit.`,
      413,
      false,
    );
  }

  const ext = extensionForMime(mimeType);
  const safeName = (filename && filename.trim().length > 0) ? filename.trim() : `item.${ext}`;
  const copiedBytes = new Uint8Array(imageBytes);
  const blob = new Blob([copiedBytes], { type: mimeType });

  const formData = new FormData();
  formData.append("file", blob, safeName);
  formData.append("OCREngine", OCR_SPACE_ENGINE);
  formData.append("language", OCR_SPACE_LANGUAGE);
  formData.append("detectOrientation", "true");
  formData.append("isOverlayRequired", "false");
  return formData;
}

function flattenMessages(
  msg?: string | string[] | null,
  details?: string | null,
): string {
  const parts: string[] = [];
  if (Array.isArray(msg)) {
    for (const entry of msg) {
      if (typeof entry === "string" && entry.trim().length > 0) {
        parts.push(entry.trim());
      }
    }
  } else if (typeof msg === "string" && msg.trim().length > 0) {
    parts.push(msg.trim());
  }
  if (typeof details === "string" && details.trim().length > 0) {
    parts.push(details.trim());
  }
  return parts.join(" | ").slice(0, 240);
}

function classifyProviderError(
  message: string,
  fileExitCode?: number,
): OcrSpaceError {
  const lower = message.toLowerCase();

  if (
    lower.includes("invalid api key") ||
    lower.includes("api key") && lower.includes("invalid") ||
    lower.includes("apikey") && lower.includes("invalid") ||
    lower.includes("unauthorized")
  ) {
    return new OcrSpaceError(
      "OCR_SPACE_INVALID_KEY",
      message || "OCR.space rejected the configured API key.",
      502,
      false,
    );
  }

  if (
    lower.includes("maximum") && (lower.includes("limit") || lower.includes("request")) ||
    lower.includes("quota") ||
    lower.includes("monthly limit") ||
    lower.includes("daily limit") ||
    lower.includes("exhausted")
  ) {
    return new OcrSpaceError(
      "OCR_SPACE_QUOTA_EXCEEDED",
      message || "OCR.space free-tier quota exceeded.",
      429,
      false,
    );
  }

  if (lower.includes("rate limit") || lower.includes("too many requests")) {
    return new OcrSpaceError(
      "OCR_SPACE_RATE_LIMITED",
      message || "OCR.space rate limit reached.",
      429,
      true,
    );
  }

  if (
    lower.includes("file size") ||
    lower.includes("too large") ||
    lower.includes("exceeds the maximum")
  ) {
    return new OcrSpaceError(
      "OCR_IMAGE_TOO_LARGE",
      message || "Image exceeds OCR.space size limit.",
      413,
      false,
    );
  }

  if (fileExitCode === -20 || lower.includes("timed out") || lower.includes("timeout")) {
    return new OcrSpaceError(
      "OCR_SPACE_TIMEOUT",
      message || "OCR.space timed out while processing the image.",
      504,
      true,
    );
  }

  return new OcrSpaceError(
    "OCR_SPACE_PROCESSING_FAILED",
    message || `OCR.space failed to parse image (FileParseExitCode=${fileExitCode ?? "unknown"}).`,
    502,
    false,
  );
}

export function parseOcrSpaceResponse(payload: OcrSpaceApiResponse): OcrSpaceExtractionResult {
  if (!payload || typeof payload !== "object") {
    throw new OcrSpaceError(
      "OCR_SPACE_PROCESSING_FAILED",
      "OCR.space returned an invalid JSON payload.",
      502,
      false,
    );
  }

  const parsedTime = Number(payload.ProcessingTimeInMilliseconds);
  const processingTimeMs = Number.isFinite(parsedTime) && parsedTime >= 0 ? parsedTime : null;

  const topError = flattenMessages(payload.ErrorMessage, payload.ErrorDetails);
  const results = Array.isArray(payload.ParsedResults) ? payload.ParsedResults : [];

  const firstFailureResult = results.find((r) =>
    typeof r?.FileParseExitCode === "number" && r.FileParseExitCode !== 1
  );
  const firstFailureMsg = firstFailureResult
    ? flattenMessages(firstFailureResult.ErrorMessage, firstFailureResult.ErrorDetails)
    : "";
  const combinedErrorMsg = [topError, firstFailureMsg].filter(Boolean).join(" | ");

  const exitCode = payload.OCRExitCode;

  // Reject explicit failure codes or error-marked responses without partial results.
  if (exitCode === 3 || exitCode === 4) {
    throw classifyProviderError(
      combinedErrorMsg || `OCR.space returned OCRExitCode=${exitCode}.`,
      firstFailureResult?.FileParseExitCode,
    );
  }

  if (exitCode !== 1 && exitCode !== 2) {
    if (payload.IsErroredOnProcessing || combinedErrorMsg) {
      throw classifyProviderError(
        combinedErrorMsg || `OCR.space returned unexpected OCRExitCode=${exitCode ?? "missing"}.`,
        firstFailureResult?.FileParseExitCode,
      );
    }
    throw new OcrSpaceError(
      "OCR_SPACE_PROCESSING_FAILED",
      `OCR.space returned unsupported OCRExitCode=${exitCode ?? "missing"}.`,
      502,
      false,
    );
  }

  const successfulResults = results.filter((r) => r?.FileParseExitCode === 1);

  if (successfulResults.length === 0) {
    if (payload.IsErroredOnProcessing || firstFailureResult || combinedErrorMsg) {
      throw classifyProviderError(
        combinedErrorMsg || "OCR.space did not return any successful ParsedResults.",
        firstFailureResult?.FileParseExitCode,
      );
    }
    return {
      ocrText: null,
      containsId: false,
      ocrStatus: "empty",
      outcomeCode: "OCR_EMPTY_RESULT",
      provider: "ocr_space",
      engine: 2,
      processingTimeMs,
    };
  }

  const joinedText = successfulResults
    .map((r) => (typeof r.ParsedText === "string" ? r.ParsedText.trim() : ""))
    .filter((t) => t.length > 0)
    .join("\n");

  const sanitized = sanitizeOcrText(joinedText);

  if (!sanitized.ocrText) {
    return {
      ocrText: null,
      containsId: false,
      ocrStatus: "empty",
      outcomeCode: "OCR_EMPTY_RESULT",
      provider: "ocr_space",
      engine: 2,
      processingTimeMs,
    };
  }

  return {
    ocrText: sanitized.ocrText,
    containsId: sanitized.containsId,
    ocrStatus: exitCode === 2 ? "partial" : "success",
    outcomeCode: exitCode === 2 ? "OCR_PARTIAL" : "OCR_OK",
    provider: "ocr_space",
    engine: 2,
    processingTimeMs,
  };
}

export async function extractOcrWithOcrSpace(
  imageBytes: Uint8Array,
  mimeType: string,
  rawApiKey: string,
  opts: OcrSpaceRequestOptions = {},
): Promise<OcrSpaceExtractionResult> {
  const fetchFn = opts.fetchImpl ?? fetch;
  const sleepFn = opts.sleepImpl ?? defaultSleep;
  const maxAttempts = Math.max(1, Math.min(opts.maxAttempts ?? 3, 5));
  const baseDelayMs = opts.baseDelayMs ?? 400;
  const timeoutMs = opts.timeoutMs ?? OCR_SPACE_DEFAULT_TIMEOUT_MS;

  const headers = buildOcrSpaceHeaders(rawApiKey);

  // Enforce size limit before entering retry loop so oversized images never retry or hit network.
  buildOcrSpaceFormData(imageBytes, mimeType, opts.filename);

  let lastError: OcrSpaceError = new OcrSpaceError(
    "OCR_SPACE_NETWORK",
    "OCR.space request failed.",
    503,
    true,
  );

  for (let attempt = 1; attempt <= maxAttempts; attempt++) {
    const formData = buildOcrSpaceFormData(imageBytes, mimeType, opts.filename);
    const controller = new AbortController();
    const timeoutId = setTimeout(() => controller.abort(), timeoutMs);

    try {
      const response = await fetchFn(OCR_SPACE_ENDPOINT, {
        method: "POST",
        headers,
        body: formData,
        signal: controller.signal,
      });

      if (response.status === 401 || response.status === 403) {
        const bodyText = await response.text().catch(() => "");
        if (bodyText.toLowerCase().includes("quota") || bodyText.toLowerCase().includes("limit")) {
          throw new OcrSpaceError(
            "OCR_SPACE_QUOTA_EXCEEDED",
            "OCR.space free-tier quota exceeded.",
            429,
            false,
          );
        }
        throw new OcrSpaceError(
          "OCR_SPACE_INVALID_KEY",
          `OCR.space rejected credentials (HTTP ${response.status}).`,
          502,
          false,
        );
      }

      if (response.status === 429) {
        lastError = new OcrSpaceError(
          "OCR_SPACE_RATE_LIMITED",
          "OCR.space rate limit exceeded (HTTP 429).",
          429,
          true,
        );
        if (attempt === maxAttempts) throw lastError;
      } else if (response.status >= 500) {
        lastError = new OcrSpaceError(
          "OCR_SPACE_NETWORK",
          `OCR.space upstream error (HTTP ${response.status}).`,
          503,
          true,
        );
        if (attempt === maxAttempts) throw lastError;
      } else if (!response.ok) {
        throw new OcrSpaceError(
          "OCR_SPACE_PROCESSING_FAILED",
          `OCR.space rejected request (HTTP ${response.status}).`,
          502,
          false,
        );
      } else {
        let json: OcrSpaceApiResponse;
        try {
          json = await response.json();
        } catch {
          throw new OcrSpaceError(
            "OCR_SPACE_PROCESSING_FAILED",
            "OCR.space returned non-JSON response.",
            502,
            false,
          );
        }

        const result = parseOcrSpaceResponse(json);
        return result;
      }
    } catch (err) {
      if (err instanceof OcrSpaceError) {
        if (!err.retryable || attempt === maxAttempts) {
          throw err;
        }
        lastError = err;
      } else if (err instanceof DOMException && err.name === "AbortError") {
        lastError = new OcrSpaceError(
          "OCR_SPACE_TIMEOUT",
          `OCR.space request timed out after ${timeoutMs}ms.`,
          504,
          true,
        );
        if (attempt === maxAttempts) throw lastError;
      } else if (err instanceof Error && err.name === "AbortError") {
        lastError = new OcrSpaceError(
          "OCR_SPACE_TIMEOUT",
          `OCR.space request timed out after ${timeoutMs}ms.`,
          504,
          true,
        );
        if (attempt === maxAttempts) throw lastError;
      } else {
        lastError = new OcrSpaceError(
          "OCR_SPACE_NETWORK",
          err instanceof Error ? err.message.slice(0, 200) : "OCR.space network error.",
          503,
          true,
        );
        if (attempt === maxAttempts) throw lastError;
      }
    } finally {
      clearTimeout(timeoutId);
    }

    const delayMs = baseDelayMs * Math.pow(2, attempt - 1);
    await sleepFn(delayMs);
  }

  throw lastError;
}

/**
 * Returns true if the item is already in a terminal/active state and must not
 * trigger duplicate OCR.space or Mistral invocations on repeated calls.
 */
export function shouldSkipItemAnalysis(status: string): boolean {
  return status !== "processing" && status !== "failed";
}

export interface IsolatedOcrInput {
  itemId: string;
  status: string;
  imagePath: string;
  downloadImage: (imagePath: string) => Promise<{ bytes: Uint8Array; mimeType: string }>;
  apiKey: string;
  requestOpts?: OcrSpaceRequestOptions;
}

export interface IsolatedOcrOutput {
  alreadyProcessed: boolean;
  itemId: string;
  status: string;
  ocr?: OcrSpaceExtractionResult;
}

/**
 * Runs the OCR.space Engine 2 stage in isolation from Mistral Vision/Embeddings,
 * enforcing idempotency and size limits before invoking OCR.space.
 */
export async function runIsolatedOcrStage(
  input: IsolatedOcrInput,
): Promise<IsolatedOcrOutput> {
  if (shouldSkipItemAnalysis(input.status)) {
    return {
      alreadyProcessed: true,
      itemId: input.itemId,
      status: input.status,
    };
  }

  const { bytes, mimeType } = await input.downloadImage(input.imagePath);
  const ocr = await extractOcrWithOcrSpace(bytes, mimeType, input.apiKey, {
    filename: input.imagePath.split("/").pop(),
    ...input.requestOpts,
  });

  return {
    alreadyProcessed: false,
    itemId: input.itemId,
    status: input.status,
    ocr,
  };
}
