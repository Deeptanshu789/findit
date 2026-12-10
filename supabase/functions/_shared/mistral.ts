import { z } from "npm:zod@3.25.76";

export const EXPECTED_EMBEDDING_DIM = 1024;
export const DEFAULT_VISION_MODEL = "mistral-small-latest";
export const DEFAULT_OCR_MODEL = "mistral-ocr-latest";
export const DEFAULT_EMBED_MODEL = "mistral-embed";

export const ITEM_CATEGORIES = [
  "phone",
  "laptop",
  "wallet",
  "id_card",
  "keys",
  "bottle",
  "bag",
  "book",
  "headphones",
  "clothing",
  "other",
] as const;

export const VisionAnalysisSchema = z.object({
  isValidItem: z.boolean(),
  category: z.enum(ITEM_CATEGORIES),
  colors: z.array(z.string().trim().min(1).max(32)).max(6).default([]),
  brand: z.string().trim().max(60).nullable().optional().transform((v) =>
    v && v.length > 0 ? v : null
  ),
  features: z.array(z.string().trim().min(1).max(80)).max(5).default([]),
  description: z.string().trim().max(400).transform((text) => {
    const words = text.split(/\s+/).filter(Boolean);
    return words.length > 40 ? words.slice(0, 40).join(" ") : words.join(" ");
  }),
});

export type VisionAnalysis = z.infer<typeof VisionAnalysisSchema>;

export interface StoredAiOutput extends VisionAnalysis {
  ocrText: string | null;
  containsId: boolean;
}

export class MistralError extends Error {
  constructor(
    public readonly errorCode: string,
    message: string,
    public readonly statusCode: number = 502,
  ) {
    super(message);
    this.name = "MistralError";
  }
}

export function uint8ArrayToBase64(bytes: Uint8Array): string {
  const chunkSize = 0x8000;
  let binary = "";
  for (let i = 0; i < bytes.length; i += chunkSize) {
    const chunk = bytes.subarray(i, Math.min(i + chunkSize, bytes.length));
    binary += String.fromCharCode(...chunk);
  }
  return btoa(binary);
}

export function detectImageMimeType(path: string, blobType?: string): string {
  const normalized = (blobType ?? "").toLowerCase();
  if (
    normalized === "image/jpeg" || normalized === "image/png" ||
    normalized === "image/webp"
  ) {
    return normalized;
  }
  const lower = path.toLowerCase();
  if (lower.endsWith(".png")) return "image/png";
  if (lower.endsWith(".webp")) return "image/webp";
  return "image/jpeg";
}

const ID_KEYWORD_REGEX =
  /\b(student\s*id|id\s*no\.?|roll\s*no\.?|reg(istration)?\s*no\.?|matric|enrollment|campus\s*id|dob|date\s*of\s*birth|ssn)\b/i;

/**
 * Normalizes OCR markdown output, detects student-ID or long numeric sequences,
 * masks all digits except the last two in sensitive digit sequences, and trims
 * to at most 500 characters.
 */
export function sanitizeOcrText(rawMarkdown: string): {
  ocrText: string | null;
  containsId: boolean;
} {
  const withoutImages = rawMarkdown
    .replace(/!\[[^\]]*\]\([^)]*\)/g, " ")
    .replace(/\[tbl-\d+\.html\]\([^)]*\)/g, " ")
    .replace(/[#*_`>|]+/g, " ")
    .replace(/\s+/g, " ")
    .trim();

  if (!withoutImages) {
    return { ocrText: null, containsId: false };
  }

  const hasLongDigits = /\d{4,}/.test(withoutImages);
  const hasIdKeyword = ID_KEYWORD_REGEX.test(withoutImages);
  const containsId = hasLongDigits || hasIdKeyword;

  let safeText = withoutImages;
  if (containsId) {
    safeText = safeText.replace(/\d{4,}/g, (digits) => {
      const hidden = "•".repeat(digits.length - 2);
      return `${hidden}${digits.slice(-2)}`;
    });
  }

  if (safeText.length > 500) {
    safeText = safeText.slice(0, 500).trimEnd();
  }

  return {
    ocrText: safeText.length > 0 ? safeText : null,
    containsId,
  };
}

export function extractJsonString(rawContent: unknown): string {
  if (typeof rawContent === "string") {
    const trimmed = rawContent.trim();
    const fenced = trimmed.match(/```(?:json)?\s*([\s\S]*?)```/i);
    return (fenced ? fenced[1] : trimmed).trim();
  }
  if (Array.isArray(rawContent)) {
    const textParts = rawContent
      .map((part) => {
        if (typeof part === "string") return part;
        if (
          part && typeof part === "object" && "text" in part &&
          typeof (part as { text?: unknown }).text === "string"
        ) {
          return (part as { text: string }).text;
        }
        return "";
      })
      .join("\n");
    return extractJsonString(textParts);
  }
  return "";
}

export function buildEmbeddingText(ai: StoredAiOutput): string {
  const parts: string[] = [
    `category: ${ai.category}`,
    ai.colors.length > 0 ? `colors: ${ai.colors.join(", ")}` : "",
    ai.brand ? `brand: ${ai.brand}` : "",
    ai.features.length > 0 ? `features: ${ai.features.join(", ")}` : "",
    ai.description ? `description: ${ai.description}` : "",
  ];

  if (ai.ocrText) {
    // Strip bullet-masked ID tokens before embedding so noisy masks do not dominate vectors.
    const safeKeywords = ai.ocrText
      .split(/\s+/)
      .filter((token) => token.length > 0 && !token.includes("•"))
      .join(" ")
      .trim();
    if (safeKeywords.length > 0) {
      parts.push(`keywords: ${safeKeywords}`);
    }
  }

  return parts.filter(Boolean).join(" | ");
}

/**
 * Normalizes and validates a Mistral API key read from environment secrets.
 * Trims accidental leading/trailing whitespace/newlines, rejects empty keys,
 * and rejects internal whitespace, control characters, or non-ASCII bytes that
 * would cause Fetch Header construction to fail.
 */
export function normalizeMistralApiKey(rawKey: string): string {
  if (typeof rawKey !== "string") {
    throw new MistralError("MISSING_MISTRAL_KEY", "MISTRAL_API_KEY is missing.", 500);
  }

  const trimmed = rawKey.trim();
  if (trimmed.length === 0) {
    throw new MistralError("MISSING_MISTRAL_KEY", "MISTRAL_API_KEY is missing or empty.", 500);
  }

  for (let i = 0; i < trimmed.length; i++) {
    const code = trimmed.charCodeAt(i);
    if (code <= 0x20 || code >= 0x7f) {
      throw new MistralError(
        "INVALID_MISTRAL_KEY",
        "MISTRAL_API_KEY contains invalid control characters, whitespace, or non-ASCII characters.",
        500,
      );
    }
  }

  return trimmed;
}

/**
 * Constructs and validates HTTP headers for Mistral API requests before
 * invoking fetch, ensuring header issues are never misclassified as network errors.
 */
export function buildMistralHeaders(rawKey: string): Headers {
  const apiKey = normalizeMistralApiKey(rawKey);
  try {
    const headers = new Headers();
    headers.set("Content-Type", "application/json");
    headers.set("Authorization", `Bearer ${apiKey}`);
    return headers;
  } catch {
    throw new MistralError(
      "INVALID_MISTRAL_HEADER",
      "Failed to construct valid HTTP headers for Mistral request.",
      500,
    );
  }
}

export interface FetchRetryOptions {
  fetchImpl?: typeof fetch;
  sleepImpl?: (ms: number) => Promise<void>;
  maxAttempts?: number;
  baseDelayMs?: number;
}

const defaultSleep = (ms: number) => new Promise<void>((resolve) => setTimeout(resolve, ms));

const HEADER_OR_REQUEST_CONFIG_ERROR_REGEX =
  /failed to parse header|invalid header|bytestring|invalid url|malformed url/i;

export async function fetchMistralWithRetry(
  url: string,
  apiKey: string,
  payload: unknown,
  errorPrefix: string,
  opts: FetchRetryOptions = {},
): Promise<Response> {
  const fetchFn = opts.fetchImpl ?? fetch;
  const sleepFn = opts.sleepImpl ?? defaultSleep;
  const maxAttempts = opts.maxAttempts ?? 4; // 1 initial + up to 3 transient retries
  const baseDelayMs = opts.baseDelayMs ?? 400;

  // Validate API key and construct Headers before entering retry loop.
  const headers = buildMistralHeaders(apiKey);

  let lastStatus = 502;
  let lastMessage = "Unknown Mistral error";

  for (let attempt = 1; attempt <= maxAttempts; attempt++) {
    try {
      const response = await fetchFn(url, {
        method: "POST",
        headers,
        body: JSON.stringify(payload),
      });

      if (response.ok) {
        return response;
      }

      lastStatus = response.status;
      const errBody = await response.text().catch(() => "");
      lastMessage = `HTTP ${response.status}: ${errBody.slice(0, 200)}`;

      const isTransient = response.status === 429 || response.status >= 500;
      if (!isTransient || attempt === maxAttempts) {
        const code = response.status === 429
          ? "MISTRAL_RATE_LIMIT"
          : `${errorPrefix}_HTTP_${response.status}`;
        throw new MistralError(code, lastMessage, isTransient ? 503 : 502);
      }
    } catch (err) {
      if (err instanceof MistralError) {
        throw err;
      }
      const rawMessage = err instanceof Error ? err.message : String(err);
      if (err instanceof TypeError && HEADER_OR_REQUEST_CONFIG_ERROR_REGEX.test(rawMessage)) {
        throw new MistralError(
          `${errorPrefix}_INVALID_REQUEST`,
          "Mistral request rejected due to invalid header or URL configuration.",
          500,
        );
      }
      lastMessage = rawMessage;
      if (attempt === maxAttempts) {
        throw new MistralError(`${errorPrefix}_NETWORK`, lastMessage, 503);
      }
    }

    const delayMs = baseDelayMs * Math.pow(2, attempt - 1);
    await sleepFn(delayMs);
  }

  throw new MistralError(`${errorPrefix}_EXHAUSTED`, `${lastStatus}: ${lastMessage}`, 503);
}

const VISION_SYSTEM_PROMPT = `You analyze photos for a campus Lost & Found app.
Return ONLY a single JSON object matching this exact schema:
{
  "isValidItem": boolean,
  "category": "phone" | "laptop" | "wallet" | "id_card" | "keys" | "bottle" | "bag" | "book" | "headphones" | "clothing" | "other",
  "colors": string[],
  "brand": string | null,
  "features": string[],
  "description": string
}
Rules:
- Set "isValidItem": false if there is no lost/found physical object (e.g. blank wall, meme, screenshot, person-only selfie, explicit/disallowed content).
- "features" max 5 concise visual traits.
- "description" max 40 words. Do NOT include sensitive personal ID digits.`;

export async function analyzeImageWithMistralVision(
  dataUrl: string,
  apiKey: string,
  model: string = DEFAULT_VISION_MODEL,
  opts: FetchRetryOptions = {},
): Promise<VisionAnalysis> {
  const callChat = async (messages: unknown[]) => {
    const res = await fetchMistralWithRetry(
      "https://api.mistral.ai/v1/chat/completions",
      apiKey,
      {
        model,
        temperature: 0.1,
        max_tokens: 500,
        response_format: { type: "json_object" },
        messages,
      },
      "MISTRAL_VISION",
      opts,
    );
    const json = await res.json();
    return extractJsonString(json?.choices?.[0]?.message?.content);
  };

  const initialMessages = [
    { role: "system", content: VISION_SYSTEM_PROMPT },
    {
      role: "user",
      content: [
        { type: "text", text: "Analyze this lost or found item photo and return strict JSON." },
        { type: "image_url", image_url: dataUrl },
      ],
    },
  ];

  const firstRaw = await callChat(initialMessages);
  try {
    const parsed = JSON.parse(firstRaw);
    return VisionAnalysisSchema.parse(parsed);
  } catch (firstErr) {
    const repairMessages = [
      ...initialMessages,
      { role: "assistant", content: firstRaw || "{}" },
      {
        role: "user",
        content: `Your previous JSON was invalid (${
          firstErr instanceof Error ? firstErr.message : "schema mismatch"
        }). Return ONLY valid JSON matching the exact schema.`,
      },
    ];
    const repairedRaw = await callChat(repairMessages);
    try {
      const parsedRepair = JSON.parse(repairedRaw);
      return VisionAnalysisSchema.parse(parsedRepair);
    } catch {
      throw new MistralError(
        "MISTRAL_VISION_INVALID_JSON",
        "Vision model returned invalid JSON after repair attempt.",
        502,
      );
    }
  }
}

export async function extractOcrWithMistral(
  dataUrl: string,
  apiKey: string,
  model: string = DEFAULT_OCR_MODEL,
  opts: FetchRetryOptions = {},
): Promise<{ ocrText: string | null; containsId: boolean }> {
  const res = await fetchMistralWithRetry(
    "https://api.mistral.ai/v1/ocr",
    apiKey,
    {
      model,
      document: {
        type: "image_url",
        image_url: dataUrl,
      },
    },
    "MISTRAL_OCR",
    opts,
  );

  const json = await res.json();
  const pages = Array.isArray(json?.pages) ? json.pages : [];
  const combinedMarkdown = pages
    .map((p: { markdown?: unknown }) => (typeof p?.markdown === "string" ? p.markdown : ""))
    .join("\n");

  return sanitizeOcrText(combinedMarkdown);
}

export async function createMistralEmbedding(
  inputText: string,
  apiKey: string,
  model: string = DEFAULT_EMBED_MODEL,
  opts: FetchRetryOptions = {},
): Promise<number[]> {
  const res = await fetchMistralWithRetry(
    "https://api.mistral.ai/v1/embeddings",
    apiKey,
    {
      model,
      input: [inputText],
    },
    "MISTRAL_EMBED",
    opts,
  );

  const json = await res.json();
  const vector = json?.data?.[0]?.embedding;
  if (!Array.isArray(vector) || vector.length !== EXPECTED_EMBEDDING_DIM) {
    throw new MistralError(
      "MISTRAL_EMBED_INVALID_DIM",
      `Expected ${EXPECTED_EMBEDDING_DIM}-dim embedding, got ${
        Array.isArray(vector) ? vector.length : "non-array"
      }.`,
      502,
    );
  }

  return vector.map((n: unknown) => Number(n));
}

export async function generateMatchReasonWithMistral(
  lostAi: Record<string, unknown>,
  foundAi: Record<string, unknown>,
  apiKey: string,
  model: string = DEFAULT_VISION_MODEL,
  opts: FetchRetryOptions = {},
): Promise<string> {
  const res = await fetchMistralWithRetry(
    "https://api.mistral.ai/v1/chat/completions",
    apiKey,
    {
      model,
      temperature: 0.2,
      max_tokens: 90,
      messages: [
        {
          role: "system",
          content:
            "Write ONE concise sentence (max 25 words) explaining why these two Lost & Found item descriptions likely match. Do not include any ID numbers or personal info.",
        },
        {
          role: "user",
          content: JSON.stringify({ lostItem: lostAi, foundItem: foundAi }),
        },
      ],
    },
    "MISTRAL_MATCH_REASON",
    opts,
  );

  const json = await res.json();
  const text = extractJsonString(json?.choices?.[0]?.message?.content);
  return text.replace(/\s+/g, " ").trim().slice(0, 300) ||
    "Visual attributes and item category strongly match.";
}
