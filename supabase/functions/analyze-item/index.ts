import { createClient } from "npm:@supabase/supabase-js@2.120.0";
import { z } from "npm:zod@3.25.76";
import { logError, logInfo } from "../_shared/logger.ts";
import {
  analyzeImageWithMistralVision,
  buildEmbeddingText,
  createMistralEmbedding,
  DEFAULT_EMBED_MODEL,
  DEFAULT_VISION_MODEL,
  detectImageMimeType,
  MistralError,
  normalizeMistralApiKey,
  type StoredAiOutput,
  uint8ArrayToBase64,
} from "../_shared/mistral.ts";
import {
  extractOcrWithOcrSpace,
  normalizeOcrSpaceApiKey,
  OCR_SPACE_MAX_IMAGE_BYTES,
  OcrSpaceError,
  shouldSkipItemAnalysis,
} from "../_shared/ocr_space.ts";

const RequestSchema = z.object({
  itemId: z.string().uuid("itemId must be a valid UUID"),
});

const CORS_HEADERS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      ...CORS_HEADERS,
      "Content-Type": "application/json",
    },
  });
}

Deno.serve(async (req: Request): Promise<Response> => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: CORS_HEADERS });
  }

  if (req.method !== "POST") {
    return jsonResponse({ errorCode: "METHOD_NOT_ALLOWED", message: "Use POST." }, 405);
  }

  const startedAt = Date.now();
  const supabaseUrl = (Deno.env.get("SUPABASE_URL") ?? "").trim();
  const supabaseAnonKey = (Deno.env.get("SUPABASE_ANON_KEY") ?? "").trim();
  const supabaseServiceKey = (Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "").trim();
  const mistralApiKeyRaw = Deno.env.get("MISTRAL_API_KEY") ?? "";
  const ocrSpaceApiKeyRaw = Deno.env.get("OCR_SPACE_API_KEY") ?? "";

  if (!supabaseUrl || !supabaseAnonKey || !supabaseServiceKey) {
    return jsonResponse(
      { errorCode: "SERVER_MISCONFIGURED", message: "Missing Supabase runtime configuration." },
      500,
    );
  }

  let mistralApiKey: string;
  try {
    mistralApiKey = normalizeMistralApiKey(mistralApiKeyRaw);
  } catch (err) {
    const errorCode = err instanceof MistralError ? err.errorCode : "INVALID_MISTRAL_KEY";
    const message = err instanceof MistralError ? err.message : "MISTRAL_API_KEY is invalid.";
    logError({
      event: "analyze_item_config_invalid",
      errorCode,
      detail: message,
    });
    return jsonResponse({ errorCode, message }, 500);
  }

  let ocrSpaceApiKey: string;
  try {
    ocrSpaceApiKey = normalizeOcrSpaceApiKey(ocrSpaceApiKeyRaw);
  } catch (err) {
    const errorCode = err instanceof OcrSpaceError ? err.errorCode : "OCR_SPACE_NOT_CONFIGURED";
    const message = err instanceof OcrSpaceError
      ? err.message
      : "OCR_SPACE_API_KEY is missing or invalid.";
    logError({
      event: "analyze_item_ocr_config_invalid",
      errorCode,
      detail: message,
    });
    return jsonResponse({ errorCode, message }, 500);
  }

  const authHeader = (req.headers.get("Authorization") ?? "").trim();
  if (!/^Bearer\s+\S+$/i.test(authHeader)) {
    return jsonResponse({ errorCode: "UNAUTHORIZED", message: "Missing bearer token." }, 401);
  }

  let rawBody: unknown;
  try {
    rawBody = await req.json();
  } catch {
    return jsonResponse({ errorCode: "INVALID_JSON", message: "Malformed JSON body." }, 400);
  }

  const parsedReq = RequestSchema.safeParse(rawBody);
  if (!parsedReq.success) {
    return jsonResponse(
      {
        errorCode: "INVALID_INPUT",
        message: parsedReq.error.issues[0]?.message ?? "Invalid request payload.",
      },
      400,
    );
  }

  const { itemId } = parsedReq.data;

  const token = authHeader.replace(/^Bearer\s+/i, "").trim();
  for (let i = 0; i < token.length; i++) {
    const code = token.charCodeAt(i);
    if (code <= 0x20 || code >= 0x7f) {
      return jsonResponse({ errorCode: "UNAUTHORIZED", message: "Malformed bearer token." }, 401);
    }
  }

  const userClient = createClient(supabaseUrl, supabaseAnonKey, {
    global: { headers: { Authorization: `Bearer ${token}` } },
  });
  const { data: authData, error: authError } = await userClient.auth.getUser(token);
  if (authError || !authData?.user) {
    return jsonResponse({ errorCode: "UNAUTHORIZED", message: "Invalid session token." }, 401);
  }

  const callerId = authData.user.id;
  const serviceClient = createClient(supabaseUrl, supabaseServiceKey);

  const { data: item, error: itemFetchError } = await serviceClient
    .from("items")
    .select("id, owner_id, type, image_path, status")
    .eq("id", itemId)
    .maybeSingle();

  if (itemFetchError) {
    logError({
      event: "analyze_item_fetch_failed",
      itemId,
      userId: callerId,
      errorCode: "DB_FETCH_FAILED",
      detail: itemFetchError.message,
    });
    return jsonResponse({ errorCode: "DB_FETCH_FAILED", message: "Failed to load item." }, 500);
  }

  if (!item) {
    return jsonResponse({ errorCode: "ITEM_NOT_FOUND", message: "Item not found." }, 404);
  }

  if (item.owner_id !== callerId) {
    return jsonResponse(
      { errorCode: "FORBIDDEN", message: "Only the item owner can analyze this item." },
      403,
    );
  }

  // Idempotent short-circuit for already processed items; allow 'processing' or retrying 'failed'.
  if (shouldSkipItemAnalysis(item.status)) {
    logInfo({
      event: "analyze_item_idempotent_skip",
      itemId,
      userId: callerId,
      status: item.status,
    });
    return jsonResponse({
      ok: true,
      alreadyProcessed: true,
      itemId,
      status: item.status,
    });
  }

  try {
    if (item.status === "failed") {
      await serviceClient
        .from("items")
        .update({ status: "processing", error_code: null })
        .eq("id", itemId);
    }

    logInfo({ event: "analyze_item_started", itemId, userId: callerId, status: "processing" });

    const { data: imageBlob, error: downloadError } = await serviceClient.storage
      .from("item-images")
      .download(item.image_path);

    if (downloadError || !imageBlob) {
      throw new MistralError(
        "STORAGE_DOWNLOAD_FAILED",
        downloadError?.message ?? "Failed to download item image.",
        404,
      );
    }

    const imageBytes = new Uint8Array(await imageBlob.arrayBuffer());
    if (imageBytes.byteLength === 0) {
      throw new OcrSpaceError(
        "OCR_SPACE_PROCESSING_FAILED",
        "Downloaded item image is empty.",
        400,
      );
    }
    if (imageBytes.byteLength > OCR_SPACE_MAX_IMAGE_BYTES) {
      throw new OcrSpaceError(
        "OCR_IMAGE_TOO_LARGE",
        `Image size ${imageBytes.byteLength} bytes exceeds the 900 KB OCR limit.`,
        413,
      );
    }

    const mimeType = detectImageMimeType(item.image_path, imageBlob.type);
    const dataUrl = `data:${mimeType};base64,${uint8ArrayToBase64(imageBytes)}`;

    const visionModel = (Deno.env.get("MISTRAL_VISION_MODEL") ?? "").trim() ||
      DEFAULT_VISION_MODEL;
    const embedModel = (Deno.env.get("MISTRAL_EMBED_MODEL") ?? "").trim() || DEFAULT_EMBED_MODEL;

    const [vision, ocr] = await Promise.all([
      analyzeImageWithMistralVision(dataUrl, mistralApiKey, visionModel),
      extractOcrWithOcrSpace(imageBytes, mimeType, ocrSpaceApiKey, {
        filename: item.image_path.split("/").pop(),
      }),
    ]);

    const storedAi: StoredAiOutput = {
      ...vision,
      ocrText: ocr.ocrText,
      containsId: ocr.containsId,
      ocrProvider: ocr.provider,
      ocrEngine: ocr.engine,
      ocrStatus: ocr.ocrStatus,
      ocrOutcomeCode: ocr.outcomeCode,
    };

    if (!vision.isValidItem) {
      const { error: rejectErr } = await serviceClient
        .from("items")
        .update({
          status: "rejected",
          ai: storedAi,
          error_code: "INVALID_ITEM_IMAGE",
        })
        .eq("id", itemId);

      if (rejectErr) {
        throw new MistralError("DB_UPDATE_FAILED", rejectErr.message, 500);
      }

      logInfo({
        event: "analyze_item_rejected",
        itemId,
        userId: callerId,
        status: "rejected",
        durationMs: Date.now() - startedAt,
      });

      return jsonResponse({
        ok: true,
        itemId,
        status: "rejected",
        ai: storedAi,
      });
    }

    const embeddingText = buildEmbeddingText(storedAi);
    const embedding = await createMistralEmbedding(embeddingText, mistralApiKey, embedModel);

    const { error: vectorErr } = await serviceClient
      .from("item_vectors")
      .upsert(
        {
          item_id: itemId,
          embedding: JSON.stringify(embedding),
        },
        { onConflict: "item_id" },
      );

    if (vectorErr) {
      throw new MistralError("DB_VECTOR_UPSERT_FAILED", vectorErr.message, 500);
    }

    const { error: analyzedErr } = await serviceClient
      .from("items")
      .update({
        status: "analyzed",
        ai: storedAi,
        error_code: null,
      })
      .eq("id", itemId);

    if (analyzedErr) {
      throw new MistralError("DB_UPDATE_FAILED", analyzedErr.message, 500);
    }

    const { error: activeErr } = await serviceClient
      .from("items")
      .update({ status: "active" })
      .eq("id", itemId);

    if (activeErr) {
      throw new MistralError("DB_UPDATE_FAILED", activeErr.message, 500);
    }

    logInfo({
      event: "analyze_item_completed",
      itemId,
      userId: callerId,
      status: "active",
      category: storedAi.category,
      containsId: storedAi.containsId,
      ocrProvider: storedAi.ocrProvider,
      ocrStatus: storedAi.ocrStatus,
      durationMs: Date.now() - startedAt,
    });

    return jsonResponse({
      ok: true,
      itemId,
      status: "active",
      ai: storedAi,
    });
  } catch (err) {
    const errorCode = err instanceof MistralError || err instanceof OcrSpaceError
      ? err.errorCode
      : "ANALYZE_UNEXPECTED_ERROR";
    const statusCode = err instanceof MistralError || err instanceof OcrSpaceError
      ? err.statusCode
      : 500;
    const message = err instanceof Error ? err.message : "Unexpected error";

    await serviceClient
      .from("items")
      .update({
        status: "failed",
        error_code: errorCode,
      })
      .eq("id", itemId);

    logError({
      event: "analyze_item_failed",
      itemId,
      userId: callerId,
      status: "failed",
      errorCode,
      detail: message.slice(0, 200),
      durationMs: Date.now() - startedAt,
    });

    return jsonResponse({ ok: false, itemId, status: "failed", errorCode }, statusCode);
  }
});
