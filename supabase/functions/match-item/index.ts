import { createClient } from "npm:@supabase/supabase-js@2.120.0";
import { z } from "npm:zod@3.25.76";
import { logError, logInfo } from "../_shared/logger.ts";
import {
  type FindCandidateRow,
  type MatchingRepo,
  type MatchInsertPayload,
  type MatchSourceItemRow,
  runItemMatching,
  verifyMatchItemAuth,
} from "../_shared/matching.ts";
import { resolveMatchThreshold } from "../_shared/scoring.ts";

const RequestSchema = z.object({
  itemId: z.string().uuid("itemId must be a valid UUID"),
  source: z.string().max(40).optional(),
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
  const internalSecret = (Deno.env.get("MATCH_ITEM_INTERNAL_SECRET") ?? "").trim();
  const threshold = resolveMatchThreshold(Deno.env.get("MATCH_SCORE_THRESHOLD"));

  if (!supabaseUrl || !supabaseAnonKey || !supabaseServiceKey) {
    return jsonResponse(
      { errorCode: "SERVER_MISCONFIGURED", message: "Missing Supabase runtime configuration." },
      500,
    );
  }

  let rawBody: unknown;
  try {
    rawBody = await req.json();
  } catch {
    return jsonResponse({ errorCode: "INVALID_JSON", message: "Malformed JSON body." }, 400);
  }

  const parsed = RequestSchema.safeParse(rawBody);
  if (!parsed.success) {
    return jsonResponse(
      {
        errorCode: "INVALID_INPUT",
        message: parsed.error.issues[0]?.message ?? "Invalid request payload.",
      },
      400,
    );
  }

  const { itemId, source } = parsed.data;
  const serviceClient = createClient(supabaseUrl, supabaseServiceKey);

  const authOutcome = await verifyMatchItemAuth({
    apikeyHeader: req.headers.get("apikey"),
    authHeader: req.headers.get("Authorization"),
    itemId,
    serviceRoleKey: supabaseServiceKey,
    internalSecret,
    verifyUserJwt: async (token: string) => {
      const userClient = createClient(supabaseUrl, supabaseAnonKey, {
        global: { headers: { Authorization: `Bearer ${token}` } },
      });
      const { data, error } = await userClient.auth.getUser(token);
      if (error || !data?.user) return null;
      return data.user.id;
    },
    fetchItemOwner: async (id: string) => {
      const { data } = await serviceClient
        .from("items")
        .select("owner_id")
        .eq("id", id)
        .maybeSingle();
      return data?.owner_id ?? null;
    },
  });

  if (!authOutcome.authorized) {
    return jsonResponse(
      { errorCode: authOutcome.errorCode, message: authOutcome.message },
      authOutcome.statusCode,
    );
  }

  const repo: MatchingRepo = {
    async fetchSourceItem(id: string): Promise<MatchSourceItemRow | null> {
      const { data, error } = await serviceClient
        .from("items")
        .select("id, owner_id, type, title, note, location_text, status, ai")
        .eq("id", id)
        .maybeSingle();
      if (error) throw new Error("MATCH_DB_FETCH_FAILED");
      return data as MatchSourceItemRow | null;
    },

    async markMatchRunning(id: string): Promise<void> {
      const { error } = await serviceClient
        .from("items")
        .update({
          match_status: "running",
          last_match_attempt_at: new Date().toISOString(),
        })
        .eq("id", id)
        .eq("status", "analyzed");
      if (error) throw new Error("MATCH_DB_UPDATE_FAILED");
    },

    async findCandidates(id: string, limit: number): Promise<FindCandidateRow[]> {
      const { data, error } = await serviceClient.rpc("find_candidates", {
        p_item_id: id,
        p_limit: limit,
      });
      if (error) throw new Error("MATCH_RPC_FAILED");
      return (data ?? []) as FindCandidateRow[];
    },

    async insertMatchesIgnoreConflicts(
      rows: MatchInsertPayload[],
    ): Promise<{ insertedIds: string[] }> {
      if (rows.length === 0) return { insertedIds: [] };
      // ON CONFLICT DO NOTHING preserves existing confirmed/rejected matches and
      // only triggers trg_matches_create_notifications for newly inserted rows.
      const { data, error } = await serviceClient
        .from("matches")
        .upsert(rows, {
          onConflict: "lost_item_id,found_item_id",
          ignoreDuplicates: true,
        })
        .select("id");
      if (error) throw new Error("MATCH_INSERT_FAILED");
      return {
        insertedIds: (data ?? []).map((r: { id: string }) => r.id),
      };
    },

    async markItemActive(id: string): Promise<boolean> {
      const { data, error } = await serviceClient
        .from("items")
        .update({
          status: "active",
          match_status: "completed",
          match_error_code: null,
          matched_at: new Date().toISOString(),
        })
        .eq("id", id)
        .eq("status", "analyzed")
        .select("id");
      if (error) throw new Error("MATCH_ACTIVATION_FAILED");
      return (data ?? []).length > 0;
    },

    async markMatchFailed(id: string, errorCode: string): Promise<void> {
      await serviceClient
        .from("items")
        .update({
          match_status: "failed",
          match_error_code: errorCode,
        })
        .eq("id", id)
        .eq("status", "analyzed");
    },
  };

  logInfo({
    event: "match_item_started",
    itemId,
    authMode: authOutcome.mode,
    source: source ?? "direct",
  });

  const result = await runItemMatching({
    itemId,
    repo,
    threshold,
    maxMatches: 5,
    candidateLimit: 20,
  });

  if (result.ok) {
    logInfo({
      event: "match_item_completed",
      itemId,
      status: result.status,
      candidatesChecked: result.candidatesChecked,
      qualifyingMatches: result.qualifyingMatches,
      matchesInserted: result.matchesInserted,
      alreadyActive: Boolean(result.alreadyActive),
      skipped: Boolean(result.skipped),
      durationMs: Date.now() - startedAt,
    });
  } else {
    logError({
      event: "match_item_failed",
      itemId,
      status: result.status,
      errorCode: result.errorCode ?? "MATCH_EXECUTION_FAILED",
      durationMs: Date.now() - startedAt,
    });
  }

  return jsonResponse(result, result.statusCode);
});
