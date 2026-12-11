import { assertEquals } from "jsr:@std/assert@1.0.19";
import {
  buildQualifyingMatches,
  type FindCandidateRow,
  type MatchingRepo,
  type MatchInsertPayload,
  type MatchSourceItemRow,
  runItemMatching,
  verifyMatchItemAuth,
} from "./matching.ts";
import { DEFAULT_MATCH_SCORE_THRESHOLD, resolveMatchThreshold } from "./scoring.ts";

function makeCandidate(overrides: Partial<FindCandidateRow> = {}): FindCandidateRow {
  return {
    item_id: "found-1",
    owner_id: "user-found",
    type: "found",
    title: "Black HydroFlask Water Bottle",
    note: "Near library desk",
    location_text: "Science Library",
    image_path: "user-found/found-1.jpg",
    ai: {
      category: "bottle",
      colors: ["black", "silver"],
      labels: [{ label: "Water bottle", confidence: 0.92 }, { label: "Bottle", confidence: 0.9 }],
      ocrText: "HydroFlask ID ••••••89",
    },
    created_at: "2026-12-11T01:00:00Z",
    fts_score: 0.72,
    trigram_score: 0.68,
    category_score: 1.0,
    color_score: 1.0,
    label_score: 0.85,
    lexical_score: 0.99, // Must be ignored to avoid double-counting
    ...overrides,
  };
}

Deno.test("buildQualifyingMatches excludes same-owner items and preserves LOST/FOUND orientation", () => {
  const lostSource: MatchSourceItemRow = {
    id: "lost-1",
    owner_id: "alice",
    type: "lost",
    title: "Black HydroFlask Water Bottle",
    note: "Lost in library",
    location_text: "Science Library",
    status: "analyzed",
    ai: {
      category: "bottle",
      colors: ["black", "silver"],
      labels: [{ label: "Bottle", confidence: 0.9 }],
      ocrText: "HydroFlask ID ••••••34",
    },
  };

  const candidates = [
    makeCandidate({ item_id: "same-owner-found", owner_id: "alice" }),
    makeCandidate({ item_id: "other-owner-found", owner_id: "bob" }),
  ];

  const matches = buildQualifyingMatches({ source: lostSource, candidates });
  assertEquals(matches.length, 1);
  assertEquals(matches[0].lost_item_id, "lost-1");
  assertEquals(matches[0].found_item_id, "other-owner-found");
  assertEquals(matches[0].participants, ["alice", "bob"]);
  assertEquals(matches[0].reason.includes("•"), false);
  assertEquals(matches[0].reason.includes("34"), false);
  assertEquals(matches[0].reason.includes("89"), false);

  // Reverse orientation: FOUND source -> LOST candidate
  const foundSource: MatchSourceItemRow = {
    id: "found-9",
    owner_id: "bob",
    type: "found",
    title: "Black HydroFlask Water Bottle",
    note: "Found near desk",
    location_text: "Science Library",
    status: "analyzed",
    ai: {
      category: "bottle",
      colors: ["black", "silver"],
      labels: [{ label: "Bottle", confidence: 0.9 }],
      ocrText: "HydroFlask",
    },
  };

  const lostCandidates = [
    makeCandidate({ item_id: "lost-9", owner_id: "alice", type: "lost" }),
  ];
  const reverseMatches = buildQualifyingMatches({
    source: foundSource,
    candidates: lostCandidates,
  });
  assertEquals(reverseMatches.length, 1);
  assertEquals(reverseMatches[0].lost_item_id, "lost-9");
  assertEquals(reverseMatches[0].found_item_id, "found-9");
  assertEquals(reverseMatches[0].participants, ["alice", "bob"]);
});

Deno.test("buildQualifyingMatches filters weak matches below 0.55 threshold and ignores lexical_score", () => {
  const source: MatchSourceItemRow = {
    id: "lost-1",
    owner_id: "alice",
    type: "lost",
    title: "Blue Leather Wallet",
    note: "Zipper pocket",
    location_text: "Cafeteria",
    status: "analyzed",
    ai: {
      category: "wallet",
      colors: ["blue"],
      labels: [{ label: "Wallet", confidence: 0.9 }],
    },
  };

  const weakCandidate = makeCandidate({
    item_id: "found-weak",
    owner_id: "bob",
    title: "Red Nylon Pouch",
    note: "Gym locker",
    ai: {
      category: "other",
      colors: ["red"],
      labels: [{ label: "Bag", confidence: 0.6 }],
    },
    fts_score: 0.05,
    trigram_score: 0.1,
    category_score: 0.35,
    color_score: 0.0,
    label_score: 0.0,
    lexical_score: 0.99, // High bogus lexical_score must not inflate totalScore
  });

  assertEquals(DEFAULT_MATCH_SCORE_THRESHOLD, 0.55);
  assertEquals(resolveMatchThreshold(null), 0.55);
  assertEquals(resolveMatchThreshold("0.65"), 0.65);

  const matches = buildQualifyingMatches({
    source,
    candidates: [weakCandidate],
    threshold: DEFAULT_MATCH_SCORE_THRESHOLD,
  });
  assertEquals(matches.length, 0);
});

Deno.test("runItemMatching preserves existing confirmed/rejected matches across concurrent/repeated calls", async () => {
  let itemStatus = "analyzed";
  let matchStatus = "pending";
  const persistedMatches = new Map<
    string,
    { id: string; status: string; score: number }
  >([
    [
      "lost-1:found-existing-confirmed",
      { id: "match-confirmed", status: "confirmed", score: 0.88 },
    ],
  ]);
  let notificationCount = 0;

  const repo: MatchingRepo = {
    fetchSourceItem: () =>
      Promise.resolve({
        id: "lost-1",
        owner_id: "alice",
        type: "lost",
        title: "Black HydroFlask Bottle",
        note: "Library",
        location_text: "Science Library",
        status: itemStatus,
        ai: {
          category: "bottle",
          colors: ["black"],
          labels: [{ label: "Bottle", confidence: 0.9 }],
        },
      }),
    markMatchRunning: () => {
      matchStatus = "running";
      return Promise.resolve();
    },
    findCandidates: () =>
      Promise.resolve([
        makeCandidate({ item_id: "found-existing-confirmed", owner_id: "bob" }),
        makeCandidate({ item_id: "found-new", owner_id: "carol" }),
      ]),
    insertMatchesIgnoreConflicts: (rows: MatchInsertPayload[]) => {
      const insertedIds: string[] = [];
      for (const row of rows) {
        const key = `${row.lost_item_id}:${row.found_item_id}`;
        if (!persistedMatches.has(key)) {
          const newId = `match-${persistedMatches.size + 1}`;
          persistedMatches.set(key, {
            id: newId,
            status: row.status,
            score: row.score,
          });
          insertedIds.push(newId);
          notificationCount += 2; // Simulates atomic AFTER INSERT trigger
        }
      }
      return Promise.resolve({ insertedIds });
    },
    markItemActive: () => {
      if (itemStatus !== "analyzed") return Promise.resolve(false);
      itemStatus = "active";
      matchStatus = "completed";
      return Promise.resolve(true);
    },
    markMatchFailed: () => Promise.resolve(),
  };

  // Concurrent invocations while status === 'analyzed'
  const [first, second] = await Promise.all([
    runItemMatching({ itemId: "lost-1", repo }),
    runItemMatching({ itemId: "lost-1", repo }),
  ]);

  assertEquals(first.ok, true);
  assertEquals(second.ok, true);
  assertEquals(itemStatus, "active");
  assertEquals(matchStatus, "completed");
  // Existing confirmed match was preserved untouched!
  assertEquals(persistedMatches.get("lost-1:found-existing-confirmed")?.status, "confirmed");
  // Only 1 new match inserted -> exactly 2 notifications created across both concurrent calls
  assertEquals(persistedMatches.size, 2);
  assertEquals(notificationCount, 2);

  // Third repeated invocation after active is an idempotent no-op
  const third = await runItemMatching({ itemId: "lost-1", repo });
  assertEquals(third.ok, true);
  assertEquals(third.alreadyActive, true);
  assertEquals(notificationCount, 2);
});

Deno.test("runItemMatching preserves analyzed status on failure and succeeds cleanly on retry", async () => {
  let itemStatus = "analyzed";
  let matchStatus = "pending";
  let matchErrorCode: string | null = null;
  let shouldFailRpc = true;
  const persistedKeys = new Set<string>();

  const repo: MatchingRepo = {
    fetchSourceItem: () =>
      Promise.resolve({
        id: "lost-retry",
        owner_id: "alice",
        type: "lost",
        title: "Black HydroFlask Bottle",
        note: "Library",
        location_text: "Science Library",
        status: itemStatus,
        ai: {
          category: "bottle",
          colors: ["black"],
          labels: [{ label: "Bottle", confidence: 0.9 }],
        },
      }),
    markMatchRunning: () => {
      matchStatus = "running";
      return Promise.resolve();
    },
    findCandidates: () => {
      if (shouldFailRpc) {
        return Promise.reject(new Error("MATCH_RPC_FAILED"));
      }
      return Promise.resolve([makeCandidate({ item_id: "found-retry", owner_id: "bob" })]);
    },
    insertMatchesIgnoreConflicts: (rows) => {
      const insertedIds: string[] = [];
      for (const row of rows) {
        const key = `${row.lost_item_id}:${row.found_item_id}`;
        if (!persistedKeys.has(key)) {
          persistedKeys.add(key);
          insertedIds.push(key);
        }
      }
      return Promise.resolve({ insertedIds });
    },
    markItemActive: () => {
      itemStatus = "active";
      matchStatus = "completed";
      matchErrorCode = null;
      return Promise.resolve(true);
    },
    markMatchFailed: (_id, code) => {
      matchStatus = "failed";
      matchErrorCode = code;
      return Promise.resolve();
    },
  };

  const failedRun = await runItemMatching({ itemId: "lost-retry", repo });
  assertEquals(failedRun.ok, false);
  assertEquals(failedRun.statusCode, 500);
  assertEquals(itemStatus, "analyzed");
  assertEquals(matchStatus, "failed");
  assertEquals(matchErrorCode, "MATCH_RPC_FAILED");

  // Retry succeeds and promotes analyzed -> active without duplicates
  shouldFailRpc = false;
  const retryRun = await runItemMatching({ itemId: "lost-retry", repo });
  assertEquals(retryRun.ok, true);
  assertEquals(retryRun.matchesInserted, 1);
  assertEquals(itemStatus, "active");
  assertEquals(matchStatus, "completed");
  assertEquals(matchErrorCode, null);
});

Deno.test("verifyMatchItemAuth rejects unauthenticated/anon/non-owner callers and accepts service & owner", async () => {
  const serviceKey = "super-secret-service-role-key-123456";

  // 1. Unauthenticated caller -> 401
  const unauth = await verifyMatchItemAuth({
    apikeyHeader: null,
    authHeader: null,
    itemId: "item-1",
    serviceRoleKey: serviceKey,
    verifyUserJwt: () => Promise.resolve(null),
    fetchItemOwner: () => Promise.resolve("alice"),
  });
  assertEquals(unauth.authorized, false);
  if (!unauth.authorized) assertEquals(unauth.statusCode, 401);

  // 2. Anon key only (not matching service key) -> 401
  const anonOnly = await verifyMatchItemAuth({
    apikeyHeader: "sb_publishable_public_anon_key",
    authHeader: "Bearer sb_publishable_public_anon_key",
    itemId: "item-1",
    serviceRoleKey: serviceKey,
    verifyUserJwt: () => Promise.resolve(null),
    fetchItemOwner: () => Promise.resolve("alice"),
  });
  assertEquals(anonOnly.authorized, false);
  if (!anonOnly.authorized) assertEquals(anonOnly.statusCode, 401);

  // 3. Service-to-service apikey -> authorized as service
  const serviceOk = await verifyMatchItemAuth({
    apikeyHeader: serviceKey,
    authHeader: `Bearer ${serviceKey}`,
    itemId: "item-1",
    serviceRoleKey: serviceKey,
    verifyUserJwt: () => Promise.resolve(null),
    fetchItemOwner: () => Promise.resolve("alice"),
  });
  assertEquals(serviceOk, { authorized: true, mode: "service" });

  // 4. Non-owner user JWT -> 403
  const nonOwner = await verifyMatchItemAuth({
    apikeyHeader: "sb_publishable_public_anon_key",
    authHeader: "Bearer valid-bob-jwt",
    itemId: "item-1",
    serviceRoleKey: serviceKey,
    verifyUserJwt: () => Promise.resolve("bob"),
    fetchItemOwner: () => Promise.resolve("alice"),
  });
  assertEquals(nonOwner.authorized, false);
  if (!nonOwner.authorized) assertEquals(nonOwner.statusCode, 403);

  // 5. Owner user JWT -> authorized as owner
  const ownerOk = await verifyMatchItemAuth({
    apikeyHeader: "sb_publishable_public_anon_key",
    authHeader: "Bearer valid-alice-jwt",
    itemId: "item-1",
    serviceRoleKey: serviceKey,
    verifyUserJwt: () => Promise.resolve("alice"),
    fetchItemOwner: () => Promise.resolve("alice"),
  });
  assertEquals(ownerOk, { authorized: true, mode: "owner", userId: "alice" });
});
