import { type SupabaseEnv, withSupabase } from "npm:@supabase/server@1.10.0";
import type { SupabaseClient } from "npm:@supabase/supabase-js@2.120.0";
import { z } from "npm:zod@3.25.76";
import { logError, logInfo } from "./logger.ts";
import {
  DEFAULT_MATCH_SCORE_THRESHOLD,
  resolveMatchThreshold,
  scoreCandidatePair,
  type ScoringItemInput,
} from "./scoring.ts";

export interface RawItemAiJson {
  category?: unknown;
  colors?: unknown;
  labels?: unknown;
  ocrText?: unknown;
}

export interface MatchSourceItemRow {
  id: string;
  owner_id: string;
  type: "lost" | "found";
  title: string;
  note: string | null;
  location_text: string | null;
  status: string;
  ai: RawItemAiJson | null;
}

export interface FindCandidateRow {
  item_id: string;
  owner_id: string;
  type: "lost" | "found";
  title: string;
  note: string | null;
  location_text: string | null;
  image_path: string;
  ai: RawItemAiJson | null;
  created_at: string;
  fts_score: number;
  trigram_score: number;
  category_score: number;
  color_score: number;
  label_score: number;
  /** Returned by find_candidates SQL RPC, intentionally unused to avoid double-counting. */
  lexical_score?: number;
}

export interface MatchInsertPayload {
  lost_item_id: string;
  found_item_id: string;
  score: number;
  reason: string;
  status: "pending";
  participants: [string, string];
}

export interface MatchingRepo {
  fetchSourceItem(itemId: string): Promise<MatchSourceItemRow | null>;
  markMatchRunning(itemId: string): Promise<void>;
  findCandidates(itemId: string, limit: number): Promise<FindCandidateRow[]>;
  insertMatchesIgnoreConflicts(
    rows: MatchInsertPayload[],
  ): Promise<{ insertedIds: string[] }>;
  markItemActive(itemId: string): Promise<boolean>;
  markMatchFailed(itemId: string, errorCode: string): Promise<void>;
}

export interface RunMatchingResult {
  ok: boolean;
  statusCode: number;
  itemId: string;
  status: string;
  alreadyActive?: boolean;
  skipped?: boolean;
  candidatesChecked: number;
  qualifyingMatches: number;
  matchesInserted: number;
  errorCode?: string;
}

function normalizeStringArray(raw: unknown): string[] {
  if (!Array.isArray(raw)) return [];
  const out: string[] = [];
  const seen = new Set<string>();
  for (const item of raw) {
    if (typeof item !== "string") continue;
    const clean = item.trim().toLowerCase();
    if (!clean || seen.has(clean)) continue;
    seen.add(clean);
    out.push(clean);
  }
  return out;
}

function normalizeLabelArray(raw: unknown): string[] {
  if (!Array.isArray(raw)) return [];
  const out: string[] = [];
  const seen = new Set<string>();
  for (const entry of raw) {
    let label = "";
    if (typeof entry === "string") {
      label = entry.trim();
    } else if (entry && typeof entry === "object" && "label" in entry) {
      const val = (entry as { label?: unknown }).label;
      if (typeof val === "string") label = val.trim();
    }
    if (!label) continue;
    const key = label.toLowerCase();
    if (seen.has(key)) continue;
    seen.add(key);
    out.push(label);
  }
  return out;
}

export function extractScoringItemFromDb(params: {
  id: string;
  type: "lost" | "found";
  title: string;
  note?: string | null;
  locationText?: string | null;
  ai?: RawItemAiJson | null;
}): ScoringItemInput {
  const ai = params.ai ?? {};
  const category = typeof ai.category === "string" && ai.category.trim()
    ? ai.category.trim().toLowerCase()
    : "other";
  const ocrText = typeof ai.ocrText === "string" ? ai.ocrText : null;

  return {
    id: params.id,
    type: params.type,
    title: params.title,
    note: params.note ?? "",
    locationText: params.locationText ?? "",
    category,
    colors: normalizeStringArray(ai.colors),
    labels: normalizeLabelArray(ai.labels),
    ocrText,
  };
}

export function buildQualifyingMatches(params: {
  source: MatchSourceItemRow;
  candidates: FindCandidateRow[];
  threshold?: number;
  maxMatches?: number;
}): MatchInsertPayload[] {
  const threshold = params.threshold ?? DEFAULT_MATCH_SCORE_THRESHOLD;
  const maxMatches = Math.max(1, Math.min(params.maxMatches ?? 5, 20));
  const sourceInput = extractScoringItemFromDb({
    id: params.source.id,
    type: params.source.type,
    title: params.source.title,
    note: params.source.note,
    locationText: params.source.location_text,
    ai: params.source.ai,
  });

  const scored: Array<{ payload: MatchInsertPayload; createdAt: string }> = [];

  for (const candidate of params.candidates) {
    // Exclude same-item, same-type, and same-owner matches unconditionally.
    if (candidate.item_id === params.source.id) continue;
    if (candidate.type === params.source.type) continue;
    if (candidate.owner_id === params.source.owner_id) continue;

    const candidateInput = extractScoringItemFromDb({
      id: candidate.item_id,
      type: candidate.type,
      title: candidate.title,
      note: candidate.note,
      locationText: candidate.location_text,
      ai: candidate.ai,
    });

    // Pass all 5 independent component hints; never pass lexical_score to avoid double-counting.
    const scoreResult = scoreCandidatePair(sourceInput, candidateInput, {
      ftsScore: candidate.fts_score,
      trigramScore: candidate.trigram_score,
      categoryScore: candidate.category_score,
      colorScore: candidate.color_score,
      labelScore: candidate.label_score,
    });

    if (scoreResult.totalScore < threshold) continue;

    const isSourceLost = params.source.type === "lost";
    const lostItemId = isSourceLost ? params.source.id : candidate.item_id;
    const foundItemId = isSourceLost ? candidate.item_id : params.source.id;
    const lostOwnerId = isSourceLost ? params.source.owner_id : candidate.owner_id;
    const foundOwnerId = isSourceLost ? candidate.owner_id : params.source.owner_id;

    scored.push({
      createdAt: candidate.created_at,
      payload: {
        lost_item_id: lostItemId,
        found_item_id: foundItemId,
        score: scoreResult.totalScore,
        reason: scoreResult.reason,
        status: "pending",
        participants: [lostOwnerId, foundOwnerId],
      },
    });
  }

  scored.sort((a, b) => {
    if (b.payload.score !== a.payload.score) {
      return b.payload.score - a.payload.score;
    }
    return b.createdAt.localeCompare(a.createdAt);
  });

  return scored.slice(0, maxMatches).map((entry) => entry.payload);
}

export async function runItemMatching(params: {
  itemId: string;
  repo: MatchingRepo;
  prefetchedSource?: MatchSourceItemRow | null;
  threshold?: number;
  maxMatches?: number;
  candidateLimit?: number;
}): Promise<RunMatchingResult> {
  const { itemId, repo } = params;
  const source = params.prefetchedSource !== undefined
    ? params.prefetchedSource
    : await repo.fetchSourceItem(itemId);

  if (!source) {
    return {
      ok: false,
      statusCode: 404,
      itemId,
      status: "missing",
      candidatesChecked: 0,
      qualifyingMatches: 0,
      matchesInserted: 0,
      errorCode: "ITEM_NOT_FOUND",
    };
  }

  if (source.status === "active") {
    return {
      ok: true,
      statusCode: 200,
      itemId,
      status: "active",
      alreadyActive: true,
      candidatesChecked: 0,
      qualifyingMatches: 0,
      matchesInserted: 0,
    };
  }

  if (source.status !== "analyzed") {
    return {
      ok: true,
      statusCode: 200,
      itemId,
      status: source.status,
      skipped: true,
      candidatesChecked: 0,
      qualifyingMatches: 0,
      matchesInserted: 0,
    };
  }

  try {
    await repo.markMatchRunning(itemId);
    const candidates = await repo.findCandidates(itemId, params.candidateLimit ?? 20);
    const qualifying = buildQualifyingMatches({
      source,
      candidates,
      threshold: params.threshold,
      maxMatches: params.maxMatches,
    });

    const { insertedIds } = await repo.insertMatchesIgnoreConflicts(qualifying);
    await repo.markItemActive(itemId);

    return {
      ok: true,
      statusCode: 200,
      itemId,
      status: "active",
      candidatesChecked: candidates.length,
      qualifyingMatches: qualifying.length,
      matchesInserted: insertedIds.length,
    };
  } catch (err) {
    const errorCode = err instanceof Error && err.message.startsWith("MATCH_")
      ? err.message
      : "MATCH_EXECUTION_FAILED";
    // Preserve status='analyzed' on failure so pg_cron or user retry can recover safely.
    try {
      await repo.markMatchFailed(itemId, errorCode);
    } catch {
      // Best-effort status tracking update.
    }
    return {
      ok: false,
      statusCode: 500,
      itemId,
      status: "analyzed",
      candidatesChecked: 0,
      qualifyingMatches: 0,
      matchesInserted: 0,
      errorCode,
    };
  }
}

const MatchItemRequestSchema = z.object({
  itemId: z.string().uuid("itemId must be a valid UUID"),
  source: z.string().max(40).optional(),
});

export interface MatchItemHandlerOptions {
  env?: Partial<SupabaseEnv>;
  threshold?: number;
  repoFactory?: (adminClient: SupabaseClient) => MatchingRepo;
}

export function resolveMatchItemServerEnv(
  overrides?: Partial<SupabaseEnv>,
): Partial<SupabaseEnv> | undefined {
  if (!overrides || Object.keys(overrides).length === 0) {
    return undefined;
  }
  return overrides;
}

export function createSupabaseMatchingRepo(adminClient: SupabaseClient): MatchingRepo {
  return {
    async fetchSourceItem(id: string): Promise<MatchSourceItemRow | null> {
      const { data, error } = await adminClient
        .from("items")
        .select("id, owner_id, type, title, note, location_text, status, ai")
        .eq("id", id)
        .maybeSingle();
      if (error) throw new Error("MATCH_DB_FETCH_FAILED");
      return data as MatchSourceItemRow | null;
    },

    async markMatchRunning(id: string): Promise<void> {
      const { error } = await adminClient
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
      const { data, error } = await adminClient.rpc("find_candidates", {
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
      const orderedRows = [...rows].sort((a, b) =>
        a.lost_item_id.localeCompare(b.lost_item_id) ||
        a.found_item_id.localeCompare(b.found_item_id)
      );
      // Atomically lock referenced items in ascending UUID order, skip pairs
      // whose items became resolved/expired/inactive concurrently, and insert
      // remaining rows with ON CONFLICT DO NOTHING.
      const { data, error } = await adminClient.rpc("insert_qualifying_matches", {
        p_matches: orderedRows,
      });
      if (error) throw new Error("MATCH_INSERT_FAILED");
      return {
        insertedIds: (data ?? []).map((r: { id: string } | string) =>
          typeof r === "string" ? r : r.id
        ),
      };
    },

    async markItemActive(id: string): Promise<boolean> {
      const { data, error } = await adminClient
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
      await adminClient
        .from("items")
        .update({
          match_status: "failed",
          match_error_code: errorCode,
        })
        .eq("id", id)
        .eq("status", "analyzed");
    },
  };
}

export function createMatchItemHandler(
  options: MatchItemHandlerOptions = {},
): (req: Request) => Promise<Response> {
  const resolvedEnv = resolveMatchItemServerEnv(options.env);

  return withSupabase(
    {
      auth: ["user", "secret"],
      ...(resolvedEnv ? { env: resolvedEnv } : {}),
    },
    async (req, ctx) => {
      if (req.method !== "POST") {
        return Response.json(
          { errorCode: "METHOD_NOT_ALLOWED", message: "Use POST." },
          { status: 405 },
        );
      }

      const startedAt = Date.now();
      let rawBody: unknown;
      try {
        rawBody = await req.json();
      } catch {
        return Response.json(
          { errorCode: "INVALID_JSON", message: "Malformed JSON body." },
          { status: 400 },
        );
      }

      const parsed = MatchItemRequestSchema.safeParse(rawBody);
      if (!parsed.success) {
        return Response.json(
          {
            errorCode: "INVALID_INPUT",
            message: parsed.error.issues[0]?.message ?? "Invalid request payload.",
          },
          { status: 400 },
        );
      }

      const { itemId, source } = parsed.data;
      const repo = (options.repoFactory ?? createSupabaseMatchingRepo)(ctx.supabaseAdmin);
      let prefetchedSource: MatchSourceItemRow | null | undefined;

      if (ctx.authMode === "user") {
        const userId = ctx.userClaims?.id?.trim() ?? "";
        const role = ctx.userClaims?.role;
        const isAnonymous = ctx.jwtClaims?.is_anonymous === true;
        if (!userId || isAnonymous || role !== "authenticated") {
          return Response.json(
            {
              errorCode: "UNAUTHORIZED",
              message: "Authenticated user session required.",
            },
            { status: 401 },
          );
        }

        try {
          prefetchedSource = await repo.fetchSourceItem(itemId);
        } catch {
          return Response.json(
            { errorCode: "MATCH_DB_FETCH_FAILED", message: "Could not load item." },
            { status: 500 },
          );
        }

        if (!prefetchedSource) {
          return Response.json(
            { errorCode: "ITEM_NOT_FOUND", message: "Item not found." },
            { status: 404 },
          );
        }

        if (prefetchedSource.owner_id !== userId) {
          return Response.json(
            {
              errorCode: "FORBIDDEN",
              message: "Only the item owner or internal service secret can run matching.",
            },
            { status: 403 },
          );
        }
      } else if (ctx.authMode !== "secret") {
        return Response.json(
          { errorCode: "UNAUTHORIZED", message: "Unsupported authentication mode." },
          { status: 401 },
        );
      }

      logInfo({
        event: "match_item_started",
        itemId,
        authMode: ctx.authMode,
        source: source ?? "direct",
      });

      const threshold = options.threshold ??
        resolveMatchThreshold(Deno.env.get("MATCH_SCORE_THRESHOLD"));

      const result = await runItemMatching({
        itemId,
        repo,
        prefetchedSource,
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

      return Response.json(result, { status: result.statusCode });
    },
  );
}
