import {
  DEFAULT_MATCH_SCORE_THRESHOLD,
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
  threshold?: number;
  maxMatches?: number;
  candidateLimit?: number;
}): Promise<RunMatchingResult> {
  const { itemId, repo } = params;
  const source = await repo.fetchSourceItem(itemId);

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

export function timingSafeEqualStrings(a: string, b: string): boolean {
  const enc = new TextEncoder();
  const bytesA = enc.encode(a);
  const bytesB = enc.encode(b);
  const maxLen = Math.max(bytesA.length, bytesB.length);
  let diff = bytesA.length ^ bytesB.length;
  for (let i = 0; i < maxLen; i++) {
    diff |= (bytesA[i] ?? 0) ^ (bytesB[i] ?? 0);
  }
  return diff === 0 && bytesA.length > 0;
}

export function hasControlCharacters(value: string): boolean {
  for (let i = 0; i < value.length; i++) {
    const code = value.charCodeAt(i);
    if (code <= 0x1f || code === 0x7f) return true;
  }
  return false;
}

export type AuthCheckOutcome =
  | { authorized: true; mode: "service" }
  | { authorized: true; mode: "owner"; userId: string }
  | { authorized: false; statusCode: 401 | 403 | 404; errorCode: string; message: string };

/**
 * Handler-level authentication for match-item:
 * - Service-to-service (pg_net / cron): requires `apikey` or `Authorization: Bearer`
 *   matching SUPABASE_SERVICE_ROLE_KEY (or MATCH_ITEM_INTERNAL_SECRET) in constant time.
 * - Authenticated user retry: requires valid user JWT (`auth.getUser`) AND `item.owner_id === user.id`.
 * - Rejects unauthenticated callers and anon-only tokens with 401.
 */
export async function verifyMatchItemAuth(params: {
  apikeyHeader: string | null;
  authHeader: string | null;
  itemId: string;
  serviceRoleKey: string;
  internalSecret?: string;
  verifyUserJwt: (token: string) => Promise<string | null>;
  fetchItemOwner: (itemId: string) => Promise<string | null>;
}): Promise<AuthCheckOutcome> {
  const apiKey = (params.apikeyHeader ?? "").trim();
  const authRaw = (params.authHeader ?? "").trim();
  const bearer = /^Bearer\s+\S+$/i.test(authRaw) ? authRaw.replace(/^Bearer\s+/i, "").trim() : "";

  if ((apiKey && hasControlCharacters(apiKey)) || (bearer && hasControlCharacters(bearer))) {
    return {
      authorized: false,
      statusCode: 401,
      errorCode: "UNAUTHORIZED",
      message: "Malformed authentication header.",
    };
  }

  const validSecrets = [params.serviceRoleKey, params.internalSecret ?? ""]
    .map((s) => s.trim())
    .filter((s) => s.length > 0);

  for (const secret of validSecrets) {
    if (
      (apiKey && timingSafeEqualStrings(apiKey, secret)) ||
      (bearer && timingSafeEqualStrings(bearer, secret))
    ) {
      return { authorized: true, mode: "service" };
    }
  }

  if (!bearer) {
    return {
      authorized: false,
      statusCode: 401,
      errorCode: "UNAUTHORIZED",
      message: "Missing service secret or bearer token.",
    };
  }

  const userId = await params.verifyUserJwt(bearer);
  if (!userId) {
    return {
      authorized: false,
      statusCode: 401,
      errorCode: "UNAUTHORIZED",
      message: "Invalid session token.",
    };
  }

  const ownerId = await params.fetchItemOwner(params.itemId);
  if (!ownerId) {
    return {
      authorized: false,
      statusCode: 404,
      errorCode: "ITEM_NOT_FOUND",
      message: "Item not found.",
    };
  }

  if (ownerId !== userId) {
    return {
      authorized: false,
      statusCode: 403,
      errorCode: "FORBIDDEN",
      message: "Only the item owner or service role can run matching for this item.",
    };
  }

  return { authorized: true, mode: "owner", userId };
}
