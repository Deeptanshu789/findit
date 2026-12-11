import { createClient } from "npm:@supabase/supabase-js@2.120.0";
import { z } from "npm:zod@3.25.76";
import {
  ClientAnalysisInputSchema,
  detectImageMimeType,
  validateAndBuildAiMetadata,
} from "../_shared/item_metadata.ts";
import { logError, logInfo } from "../_shared/logger.ts";
import {
  extractOcrWithOcrSpace,
  normalizeOcrSpaceApiKey,
  OCR_SPACE_MAX_IMAGE_BYTES,
  OcrSpaceError,
  shouldSkipItemAnalysis,
} from "../_shared/ocr_space.ts";

const RequestSchema = z.object({
  itemId: z.string().uuid("itemId must be a valid UUID"),
  clientAnalysis: ClientAnalysisInputSchema.optional(),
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
  const ocrSpaceApiKeyRaw = Deno.env.get("OCR_SPACE_API_KEY") ?? "";

  if (!supabaseUrl || !supabaseAnonKey || !supabaseServiceKey) {
    return jsonResponse(
      { errorCode: "SERVER_MISCONFIGURED", message: "Missing Supabase runtime configuration." },
      500,
    );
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

  const { itemId, clientAnalysis } = parsedReq.data;
  const requestId = crypto.randomUUID();

  logInfo({
    event: "analyze_item_request_received",
    itemId,
    requestId,
  });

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
    .select("id, owner_id, type, title, note, location_text, image_path, status")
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

  // Terminal or already analysed items must not trigger another OCR run.
  if (shouldSkipItemAnalysis(item.status)) {
    logInfo({
      event: "analyze_item_idempotent_skip",
      itemId,
      userId: callerId,
      status: item.status,
      requestId,
    });
    return jsonResponse({
      ok: true,
      alreadyProcessed: true,
      itemId,
      status: item.status,
    });
  }

  // Claim the item atomically before downloading its image or invoking OCR.
  const claimId = crypto.randomUUID();
  const { data: claimed, error: claimError } = await serviceClient.rpc(
    "claim_item_analysis",
    {
      p_item_id: itemId,
      p_owner_id: callerId,
      p_claim_id: claimId,
    },
  );

  if (claimError) {
    logError({
      event: "analyze_item_claim_failed",
      itemId,
      userId: callerId,
      requestId,
      errorCode: "ANALYSIS_CLAIM_FAILED",
      detail: claimError.message.slice(0, 200),
    });
    return jsonResponse({
      ok: false,
      itemId,
      errorCode: "ANALYSIS_CLAIM_FAILED",
    }, 500);
  }

  if (claimed !== true) {
    const { data: latestItem, error: latestItemError } = await serviceClient
      .from("items")
      .select("status")
      .eq("id", itemId)
      .maybeSingle();

    if (latestItemError) {
      return jsonResponse({
        ok: false,
        itemId,
        errorCode: "ANALYSIS_STATUS_FETCH_FAILED",
      }, 500);
    }

    if (!latestItem) {
      return jsonResponse({
        ok: false,
        itemId,
        errorCode: "ITEM_NOT_FOUND",
      }, 404);
    }

    if (shouldSkipItemAnalysis(latestItem.status)) {
      return jsonResponse({
        ok: true,
        alreadyProcessed: true,
        itemId,
        status: latestItem.status,
      });
    }

    logInfo({
      event: "analyze_item_already_in_progress",
      itemId,
      userId: callerId,
      requestId,
    });

    return jsonResponse({
      ok: false,
      itemId,
      errorCode: "ANALYSIS_ALREADY_IN_PROGRESS",
    }, 409);
  }

  try {
    logInfo({
      event: "analyze_item_started",
      itemId,
      userId: callerId,
      status: "processing",
      requestId,
      claimId,
    });

    const { data: imageBlob, error: downloadError } = await serviceClient.storage
      .from("item-images")
      .download(item.image_path);

    if (downloadError || !imageBlob) {
      throw new OcrSpaceError(
        "OCR_SPACE_PROCESSING_FAILED",
        downloadError?.message ?? "Failed to download item image from private storage.",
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

    const ocr = await extractOcrWithOcrSpace(imageBytes, mimeType, ocrSpaceApiKey, {
      filename: item.image_path.split("/").pop(),
    });

    const storedAi = validateAndBuildAiMetadata({
      clientAnalysis,
      itemTitle: item.title,
      itemNote: item.note ?? "",
      itemLocationText: item.location_text ?? "",
      ocr,
    });

    const { data: analyzedItem, error: analyzedErr } = await serviceClient
      .from("items")
      .update({
        status: "analyzed",
        ai: storedAi,
        error_code: null,
        analysis_claim_id: null,
        analysis_claimed_at: null,
      })
      .eq("id", itemId)
      .eq("analysis_claim_id", claimId)
      .select("id")
      .maybeSingle();

    if (analyzedErr) {
      throw new OcrSpaceError("OCR_SPACE_PROCESSING_FAILED", analyzedErr.message, 500);
    }

    // An expired invocation must not overwrite a newer analysis attempt.
    if (!analyzedItem) {
      logInfo({
        event: "analyze_item_stale_attempt_ignored",
        itemId,
        userId: callerId,
        requestId,
        claimId,
      });
      return jsonResponse({
        ok: false,
        itemId,
        errorCode: "ANALYSIS_ATTEMPT_SUPERSEDED",
      }, 409);
    }

    logInfo({
      event: "analyze_item_completed",
      itemId,
      userId: callerId,
      status: "analyzed",
      requestId,
      claimId,
      category: storedAi.category,
      containsId: storedAi.containsId,
      ocrProvider: storedAi.ocrProvider,
      ocrStatus: storedAi.ocrStatus,
      visionProvider: storedAi.visionProvider,
      labelCount: storedAi.labels.length,
      durationMs: Date.now() - startedAt,
    });

    return jsonResponse({
      ok: true,
      itemId,
      status: "analyzed",
      ai: storedAi,
    });
  } catch (err) {
    const errorCode = err instanceof OcrSpaceError ? err.errorCode : "ANALYZE_UNEXPECTED_ERROR";
    const statusCode = err instanceof OcrSpaceError ? err.statusCode : 500;
    const message = err instanceof Error ? err.message : "Unexpected error";

    const { data: failedItem, error: failureUpdateError } = await serviceClient
      .from("items")
      .update({
        status: "failed",
        error_code: errorCode,
        analysis_claim_id: null,
        analysis_claimed_at: null,
      })
      .eq("id", itemId)
      .eq("analysis_claim_id", claimId)
      .select("id")
      .maybeSingle();

    if (failureUpdateError) {
      logError({
        event: "analyze_item_failure_persist_failed",
        itemId,
        userId: callerId,
        requestId,
        claimId,
        detail: failureUpdateError.message.slice(0, 200),
      });
      return jsonResponse({
        ok: false,
        itemId,
        errorCode: "ANALYSIS_FAILURE_PERSIST_FAILED",
      }, 500);
    }

    if (!failedItem) {
      logInfo({
        event: "analyze_item_stale_failure_ignored",
        itemId,
        userId: callerId,
        requestId,
        claimId,
      });
      return jsonResponse({
        ok: false,
        itemId,
        errorCode: "ANALYSIS_ATTEMPT_SUPERSEDED",
      }, 409);
    }

    logError({
      event: "analyze_item_failed",
      itemId,
      userId: callerId,
      requestId,
      claimId,
      status: "failed",
      errorCode,
      detail: message.slice(0, 200),
      durationMs: Date.now() - startedAt,
    });

    return jsonResponse({ ok: false, itemId, status: "failed", errorCode }, statusCode);
  }
});
