import { assertEquals } from "jsr:@std/assert@1.0.19";
import { exportJWK, generateKeyPair, SignJWT } from "npm:jose@6.3.1";
import {
  buildQualifyingMatches,
  createMatchItemHandler,
  type FindCandidateRow,
  type MatchingRepo,
  type MatchInsertPayload,
  type MatchSourceItemRow,
  resolveMatchItemServerEnv,
  runItemMatching,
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

Deno.test("createMatchItemHandler enforces @supabase/server ['user', 'secret'] auth & owner checks", async () => {
  const { publicKey, privateKey } = await generateKeyPair("ES256");
  const { privateKey: wrongPrivateKey } = await generateKeyPair("ES256");
  const jwk = await exportJWK(publicKey);
  jwk.kid = "test-kid-1";
  jwk.alg = "ES256";
  jwk.use = "sig";

  const secretKey = ["sb", "secret", "test_internal_0123456789"].join("_");
  const publishableKey = ["sb", "publishable", "test_public_0123456789"].join("_");
  const aliceId = "11111111-1111-1111-1111-111111111111";
  const bobId = "22222222-2222-2222-2222-222222222222";
  const itemId = "aaaaaaaa-1111-1111-1111-111111111111";

  async function mintJwt(params: {
    sub: string;
    role?: string | null;
    isAnonymous?: boolean;
    expSeconds?: number;
    key?: Parameters<SignJWT["sign"]>[0];
  }): Promise<string> {
    const jwt = new SignJWT({
      ...(params.role === null ? {} : { role: params.role ?? "authenticated" }),
      ...(params.isAnonymous !== undefined ? { is_anonymous: params.isAnonymous } : {}),
    })
      .setProtectedHeader({ alg: "ES256", kid: "test-kid-1" })
      .setSubject(params.sub)
      .setIssuedAt()
      .setExpirationTime(
        Math.floor(Date.now() / 1000) + (params.expSeconds ?? 300),
      );
    return await jwt.sign(params.key ?? privateKey);
  }

  let runCalls = 0;
  let itemStatus = "analyzed";
  const handler = createMatchItemHandler({
    env: {
      url: "http://127.0.0.1:54321",
      publishableKeys: { default: publishableKey },
      secretKeys: { default: secretKey },
      jwks: { keys: [jwk] },
    },
    repoFactory: () => {
      itemStatus = "analyzed";
      return {
        fetchSourceItem: (id) =>
          Promise.resolve(
            id === itemId
              ? {
                id: itemId,
                owner_id: aliceId,
                type: "lost",
                title: "Black HydroFlask Bottle",
                note: "Lost in library",
                location_text: "Science Library",
                status: itemStatus,
                ai: {
                  category: "bottle",
                  colors: ["black"],
                  labels: [{ label: "Bottle", confidence: 0.9 }],
                },
              }
              : null,
          ),
        markMatchRunning: () => {
          runCalls++;
          return Promise.resolve();
        },
        findCandidates: () =>
          Promise.resolve([
            makeCandidate({ item_id: "found-99", owner_id: bobId }),
          ]),
        insertMatchesIgnoreConflicts: () => Promise.resolve({ insertedIds: ["match-99"] }),
        markItemActive: () => {
          itemStatus = "active";
          return Promise.resolve(true);
        },
        markMatchFailed: () => Promise.resolve(),
      };
    },
  });

  function postReq(headers: Record<string, string>, targetItemId = itemId): Request {
    return new Request("http://127.0.0.1:54321/functions/v1/match-item", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        ...headers,
      },
      body: JSON.stringify({ itemId: targetItemId, source: "test" }),
    });
  }

  // 1. Secret apikey-only request succeeds (without Authorization Bearer)
  runCalls = 0;
  const secretOnlyRes = await handler(postReq({ apikey: secretKey }));
  assertEquals(secretOnlyRes.status, 200);
  const secretBody = await secretOnlyRes.json();
  assertEquals(secretBody.ok, true);
  assertEquals(secretBody.status, "active");
  assertEquals(secretBody.matchesInserted, 1);
  assertEquals(runCalls, 1);

  // 2. Owner JWT succeeds
  runCalls = 0;
  const aliceJwt = await mintJwt({ sub: aliceId });
  const ownerRes = await handler(
    postReq({
      apikey: publishableKey,
      Authorization: `Bearer ${aliceJwt}`,
    }),
  );
  assertEquals(ownerRes.status, 200);
  const ownerBody = await ownerRes.json();
  assertEquals(ownerBody.ok, true);
  assertEquals(ownerBody.status, "active");
  assertEquals(runCalls, 1);

  // 3. Non-owner JWT is rejected with 403 and never invokes matching
  runCalls = 0;
  const bobJwt = await mintJwt({ sub: bobId });
  const nonOwnerRes = await handler(
    postReq({
      apikey: publishableKey,
      Authorization: `Bearer ${bobJwt}`,
    }),
  );
  assertEquals(nonOwnerRes.status, 403);
  const nonOwnerBody = await nonOwnerRes.json();
  assertEquals(nonOwnerBody.errorCode, "FORBIDDEN");
  assertEquals(runCalls, 0);

  // 4a. Unauthenticated request (no credentials) is rejected with 401
  const unauthRes = await handler(postReq({}));
  assertEquals(unauthRes.status, 401);

  // 4b. Publishable-only request (apikey only) is rejected with 401
  const pubOnlyRes = await handler(postReq({ apikey: publishableKey }));
  assertEquals(pubOnlyRes.status, 401);

  // 4c. Publishable key in both apikey and Authorization is rejected with 401
  const pubBothRes = await handler(
    postReq({
      apikey: publishableKey,
      Authorization: `Bearer ${publishableKey}`,
    }),
  );
  assertEquals(pubBothRes.status, 401);

  // 4d. Anonymous user JWT is rejected with 401
  const anonUserJwt = await mintJwt({ sub: bobId, isAnonymous: true });
  const anonJwtRes = await handler(
    postReq({
      apikey: publishableKey,
      Authorization: `Bearer ${anonUserJwt}`,
    }),
  );
  assertEquals(anonJwtRes.status, 401);

  // 4e. Anon role JWT is rejected with 401
  const anonRoleJwt = await mintJwt({ sub: bobId, role: "anon" });
  const anonRoleRes = await handler(
    postReq({
      apikey: publishableKey,
      Authorization: `Bearer ${anonRoleJwt}`,
    }),
  );
  assertEquals(anonRoleRes.status, 401);

  // 4f. Validly signed JWT with missing role claim is rejected with 401 (fail-closed)
  const missingRoleJwt = await mintJwt({ sub: aliceId, role: null });
  const missingRoleRes = await handler(
    postReq({
      apikey: publishableKey,
      Authorization: `Bearer ${missingRoleJwt}`,
    }),
  );
  assertEquals(missingRoleRes.status, 401);
  assertEquals(runCalls, 0);

  // 5a. Invalid JWT token string (even with valid publishable key) is rejected with 401
  const badJwtRes = await handler(
    postReq({
      apikey: publishableKey,
      Authorization: "Bearer not.a.valid.jwt",
    }),
  );
  assertEquals(badJwtRes.status, 401);

  // 5b. Wrong signing key JWT is rejected with 401
  const wrongSigJwt = await mintJwt({ sub: aliceId, key: wrongPrivateKey });
  const wrongSigRes = await handler(
    postReq({
      apikey: publishableKey,
      Authorization: `Bearer ${wrongSigJwt}`,
    }),
  );
  assertEquals(wrongSigRes.status, 401);

  // 5c. Expired JWT is rejected with 401
  const expiredJwt = await mintJwt({ sub: aliceId, expSeconds: -60 });
  const expiredRes = await handler(
    postReq({
      apikey: publishableKey,
      Authorization: `Bearer ${expiredJwt}`,
    }),
  );
  assertEquals(expiredRes.status, 401);

  // 5d. Invalid secret apikey is rejected with 401
  const badSecretRes = await handler(
    postReq({ apikey: ["sb", "secret", "wrong_key_0123456789"].join("_") }),
  );
  assertEquals(badSecretRes.status, 401);

  // 5e. Secret key sent in Authorization: Bearer without apikey is rejected with 401
  const secretInBearerRes = await handler(
    postReq({ Authorization: `Bearer ${secretKey}` }),
  );
  assertEquals(secretInBearerRes.status, 401);
  assertEquals(runCalls, 0);
});

Deno.test("resolveMatchItemServerEnv never maps legacy env vars and uses native @supabase/server env", async () => {
  const trackedKeys = [
    "SUPABASE_URL",
    "SUPABASE_PUBLISHABLE_KEY",
    "SUPABASE_PUBLISHABLE_KEYS",
    "SUPABASE_SECRET_KEY",
    "SUPABASE_SECRET_KEYS",
    "SUPABASE_JWKS",
    "SUPABASE_ANON_KEY",
    "SUPABASE_SERVICE_ROLE_KEY",
  ] as const;
  const saved: Record<string, string | undefined> = {};
  for (const k of trackedKeys) {
    saved[k] = Deno.env.get(k);
    Deno.env.delete(k);
  }

  try {
    // Legacy keys alone must not produce modern publishableKeys / secretKeys overrides.
    Deno.env.set("SUPABASE_ANON_KEY", "legacy-anon-jwt");
    Deno.env.set("SUPABASE_SERVICE_ROLE_KEY", "legacy-service-jwt");
    assertEquals(resolveMatchItemServerEnv(), undefined);
    assertEquals(resolveMatchItemServerEnv({}), undefined);

    // Provision native @supabase/server@1.10.0 plural/JWKS environment variables.
    const { publicKey, privateKey } = await generateKeyPair("ES256");
    const jwk = await exportJWK(publicKey);
    jwk.kid = "env-kid-1";
    jwk.alg = "ES256";
    jwk.use = "sig";

    const modernSecret = ["sb", "secret", "native_env_key_0123456789"].join("_");
    const modernPublishable = ["sb", "publishable", "native_env_key_0123456789"].join("_");
    const aliceId = "11111111-1111-1111-1111-111111111111";
    const bobId = "22222222-2222-2222-2222-222222222222";
    const itemId = "aaaaaaaa-1111-1111-1111-111111111111";

    Deno.env.set("SUPABASE_URL", "http://127.0.0.1:54321");
    Deno.env.set("SUPABASE_SECRET_KEYS", JSON.stringify({ default: modernSecret }));
    Deno.env.set("SUPABASE_PUBLISHABLE_KEYS", JSON.stringify({ default: modernPublishable }));
    Deno.env.set("SUPABASE_JWKS", JSON.stringify({ keys: [jwk] }));

    assertEquals(resolveMatchItemServerEnv(), undefined);

    let itemStatus = "analyzed";
    const handler = createMatchItemHandler({
      repoFactory: () => {
        itemStatus = "analyzed";
        return {
          fetchSourceItem: () =>
            Promise.resolve({
              id: itemId,
              owner_id: aliceId,
              type: "lost",
              title: "Black HydroFlask Bottle",
              note: "Lost in library",
              location_text: "Science Library",
              status: itemStatus,
              ai: { category: "bottle", colors: ["black"], labels: [{ label: "Bottle" }] },
            }),
          markMatchRunning: () => Promise.resolve(),
          findCandidates: () => Promise.resolve([]),
          insertMatchesIgnoreConflicts: () => Promise.resolve({ insertedIds: [] }),
          markItemActive: () => {
            itemStatus = "active";
            return Promise.resolve(true);
          },
          markMatchFailed: () => Promise.resolve(),
        };
      },
    });

    const postReq = (headers: Record<string, string>) =>
      new Request("http://127.0.0.1:54321/functions/v1/match-item", {
        method: "POST",
        headers: { "Content-Type": "application/json", ...headers },
        body: JSON.stringify({ itemId, source: "env-test" }),
      });

    // Secret key from SUPABASE_SECRET_KEYS succeeds.
    const secretRes = await handler(postReq({ apikey: modernSecret }));
    assertEquals(secretRes.status, 200);

    // Owner JWT verified against SUPABASE_JWKS succeeds.
    const ownerJwt = await new SignJWT({ role: "authenticated" })
      .setProtectedHeader({ alg: "ES256", kid: "env-kid-1" })
      .setSubject(aliceId)
      .setIssuedAt()
      .setExpirationTime(Math.floor(Date.now() / 1000) + 300)
      .sign(privateKey);
    const ownerRes = await handler(
      postReq({ apikey: modernPublishable, Authorization: `Bearer ${ownerJwt}` }),
    );
    assertEquals(ownerRes.status, 200);

    // Non-owner JWT is rejected with 403.
    const nonOwnerJwt = await new SignJWT({ role: "authenticated" })
      .setProtectedHeader({ alg: "ES256", kid: "env-kid-1" })
      .setSubject(bobId)
      .setIssuedAt()
      .setExpirationTime(Math.floor(Date.now() / 1000) + 300)
      .sign(privateKey);
    const nonOwnerRes = await handler(
      postReq({ apikey: modernPublishable, Authorization: `Bearer ${nonOwnerJwt}` }),
    );
    assertEquals(nonOwnerRes.status, 403);

    // Legacy SUPABASE_SERVICE_ROLE_KEY / SUPABASE_ANON_KEY values are rejected.
    const legacyServiceRes = await handler(postReq({ apikey: "legacy-service-jwt" }));
    assertEquals(legacyServiceRes.status, 401);

    const legacyAnonRes = await handler(postReq({ apikey: "legacy-anon-jwt" }));
    assertEquals(legacyAnonRes.status, 401);
  } finally {
    for (const k of trackedKeys) {
      if (saved[k] === undefined) Deno.env.delete(k);
      else Deno.env.set(k, saved[k]);
    }
  }
});
