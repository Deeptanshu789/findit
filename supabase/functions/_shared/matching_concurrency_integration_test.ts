import { assertEquals, assertThrows } from "jsr:@std/assert@1.0.19";
import { createClient, type SupabaseClient } from "npm:@supabase/supabase-js@2.120.0";
// @ts-types="npm:@types/pg@8.15.6"
import pg from "npm:pg@8.16.3";
import { createMatchItemHandler } from "./matching.ts";

const ALLOWED_LOOPBACK_HOSTS = new Set(["127.0.0.1", "localhost", "::1"]);
const LOCAL_ONLY_MESSAGE =
  "this integration test only supports local Supabase loopback hosts (127.0.0.1, localhost, ::1) and refuses hosted/remote endpoints such as *.supabase.co.";

function stripWrappingQuotes(value: string | undefined): string {
  if (!value) return "";
  return value.trim().replace(/^(['"])(.*)\1$/, "$2").trim();
}

function normalizeUrlHostname(hostname: string): string {
  const lower = hostname.trim().toLowerCase();
  return lower.startsWith("[") && lower.endsWith("]") ? lower.slice(1, -1) : lower;
}

function validateLocalLoopbackUrl(params: {
  rawUrl: string | undefined;
  envName: string;
  allowedProtocols: readonly string[];
}): string {
  const trimmed = stripWrappingQuotes(params.rawUrl);
  if (!trimmed) {
    throw new Error(`${params.envName} is missing or empty: ${LOCAL_ONLY_MESSAGE}`);
  }

  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    throw new Error(`${params.envName} is malformed (${trimmed}): ${LOCAL_ONLY_MESSAGE}`);
  }

  if (!params.allowedProtocols.includes(parsed.protocol)) {
    throw new Error(
      `${params.envName} uses unsupported protocol "${parsed.protocol}": ${LOCAL_ONLY_MESSAGE}`,
    );
  }

  const normalizedHost = normalizeUrlHostname(parsed.hostname);
  if (!normalizedHost || !ALLOWED_LOOPBACK_HOSTS.has(normalizedHost)) {
    throw new Error(
      `${params.envName} host "${
        parsed.hostname || "(empty)"
      }" is not permitted: ${LOCAL_ONLY_MESSAGE}`,
    );
  }

  const queryHost = parsed.searchParams.get("host");
  if (queryHost !== null) {
    const normalizedQueryHost = normalizeUrlHostname(queryHost);
    if (!normalizedQueryHost || !ALLOWED_LOOPBACK_HOSTS.has(normalizedQueryHost)) {
      throw new Error(
        `${params.envName} host query override "${queryHost}" is not permitted: ${LOCAL_ONLY_MESSAGE}`,
      );
    }
  }

  return trimmed;
}

export function validateLocalSupabaseUrl(
  rawUrl: string | undefined,
  envName = "SUPABASE_URL",
): string {
  return validateLocalLoopbackUrl({
    rawUrl,
    envName,
    allowedProtocols: ["http:", "https:"],
  });
}

export function validateLocalDatabaseUrl(
  rawUrl: string | undefined,
  envName = "SUPABASE_DB_URL",
): string {
  return validateLocalLoopbackUrl({
    rawUrl,
    envName,
    allowedProtocols: ["postgres:", "postgresql:"],
  });
}

function ensureSupabaseEnvFromStatusAliases(): void {
  const apiUrl = stripWrappingQuotes(Deno.env.get("API_URL"));
  if (Deno.env.get("SUPABASE_URL") === undefined && apiUrl) {
    Deno.env.set("SUPABASE_URL", apiUrl);
  }

  const dbUrl = stripWrappingQuotes(Deno.env.get("DB_URL"));
  if (Deno.env.get("SUPABASE_DB_URL") === undefined && dbUrl) {
    Deno.env.set("SUPABASE_DB_URL", dbUrl);
  }

  const publishableKey = stripWrappingQuotes(Deno.env.get("PUBLISHABLE_KEY"));
  if (
    Deno.env.get("SUPABASE_PUBLISHABLE_KEYS") === undefined &&
    Deno.env.get("SUPABASE_PUBLISHABLE_KEY") === undefined &&
    publishableKey
  ) {
    Deno.env.set(
      "SUPABASE_PUBLISHABLE_KEYS",
      JSON.stringify({ default: publishableKey }),
    );
  }

  const secretKey = stripWrappingQuotes(Deno.env.get("SECRET_KEY"));
  if (
    Deno.env.get("SUPABASE_SECRET_KEYS") === undefined &&
    Deno.env.get("SUPABASE_SECRET_KEY") === undefined &&
    secretKey
  ) {
    Deno.env.set("SUPABASE_SECRET_KEYS", JSON.stringify({ default: secretKey }));
  }
}

function parseDefaultKey(
  pluralEnv: string | undefined,
  singularEnv: string | undefined,
): string {
  if (pluralEnv && pluralEnv.trim()) {
    const parsed = JSON.parse(pluralEnv) as Record<string, string>;
    const first = parsed.default ?? Object.values(parsed)[0];
    if (first && first.trim()) return first.trim();
  }
  if (singularEnv && singularEnv.trim()) return singularEnv.trim();
  return "";
}

export function getLiveSupabaseConfig(
  getEnv?: (key: string) => string | undefined,
): {
  url: string;
  dbUrl: string;
  secretKey: string;
  publishableKey: string;
} {
  if (!getEnv) {
    ensureSupabaseEnvFromStatusAliases();
  }
  const readEnv = getEnv ?? ((key: string) => Deno.env.get(key));

  const rawUrl = readEnv("SUPABASE_URL") !== undefined
    ? readEnv("SUPABASE_URL")
    : readEnv("API_URL");
  const rawDbUrl = readEnv("SUPABASE_DB_URL") !== undefined
    ? readEnv("SUPABASE_DB_URL")
    : readEnv("DB_URL");

  const url = validateLocalSupabaseUrl(rawUrl, "SUPABASE_URL");
  const dbUrl = validateLocalDatabaseUrl(rawDbUrl, "SUPABASE_DB_URL");

  const secretKey = parseDefaultKey(
    readEnv("SUPABASE_SECRET_KEYS"),
    readEnv("SUPABASE_SECRET_KEY") ?? readEnv("SECRET_KEY"),
  );
  const publishableKey = parseDefaultKey(
    readEnv("SUPABASE_PUBLISHABLE_KEYS"),
    readEnv("SUPABASE_PUBLISHABLE_KEY") ?? readEnv("PUBLISHABLE_KEY"),
  );

  if (!secretKey || !publishableKey) {
    throw new Error(
      "SUPABASE_SECRET_KEYS/KEY and SUPABASE_PUBLISHABLE_KEYS/KEY must be set to run live DB concurrency tests.",
    );
  }

  return { url, dbUrl, secretKey, publishableKey };
}

async function seedAnalyzedPair(params: {
  admin: SupabaseClient;
  aliceId: string;
  bobId: string;
  lostId: string;
  foundId: string;
  titleBase: string;
  category: string;
  colors: string[];
  label: string;
  tag: string;
}) {
  const { admin, aliceId, bobId, lostId, foundId, titleBase, category, colors, label, tag } =
    params;

  const { error: insertErr } = await admin.from("items").insert([
    {
      id: lostId,
      owner_id: aliceId,
      type: "lost",
      title: `${titleBase} ${tag}`,
      note: `Lost on campus ${tag}`,
      location_text: "Science Library",
      image_path: `${aliceId}/${lostId}.jpg`,
      status: "processing",
    },
    {
      id: foundId,
      owner_id: bobId,
      type: "found",
      title: `${titleBase} ${tag}`,
      note: `Found on campus ${tag}`,
      location_text: "Science Library",
      image_path: `${bobId}/${foundId}.jpg`,
      status: "processing",
    },
  ]);
  if (insertErr) throw new Error(`Seed items insert failed: ${insertErr.message}`);

  // Transition both items to 'analyzed' before any matching handler executes.
  const { error: updateErr1 } = await admin
    .from("items")
    .update({
      status: "analyzed",
      ai: {
        isValidItem: true,
        category,
        colors,
        labels: [{ label, confidence: 0.94 }],
        ocrText: tag,
      },
    })
    .eq("id", lostId);
  if (updateErr1) throw new Error(`Update lost analyzed failed: ${updateErr1.message}`);

  const { error: updateErr2 } = await admin
    .from("items")
    .update({
      status: "analyzed",
      ai: {
        isValidItem: true,
        category,
        colors,
        labels: [{ label, confidence: 0.92 }],
        ocrText: tag,
      },
    })
    .eq("id", foundId);
  if (updateErr2) throw new Error(`Update found analyzed failed: ${updateErr2.message}`);

  const { data: preRows, error: preErr } = await admin
    .from("items")
    .select("id, status")
    .in("id", [lostId, foundId]);
  if (preErr) throw new Error(`Pre-check query failed: ${preErr.message}`);
  assertEquals(preRows?.length, 2);
  for (const row of preRows ?? []) {
    assertEquals(row.status, "analyzed");
  }
}

Deno.test("simultaneous LOST and FOUND matching creates exactly 1 match, 2 notifications, and activates both items", async () => {
  const { url, secretKey, publishableKey } = getLiveSupabaseConfig();
  const admin = createClient(url, secretKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const anon = createClient(url, publishableKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  const runSuffix = crypto.randomUUID().slice(0, 8);
  const aliceEmail = `alice-race-${runSuffix}@campus.edu`;
  const bobEmail = `bob-race-${runSuffix}@campus.edu`;
  const testPassword = `TestPass-${runSuffix}-!9`;

  const createdUserIds: string[] = [];

  try {
    const { data: aliceUser, error: aliceErr } = await admin.auth.admin.createUser({
      email: aliceEmail,
      password: testPassword,
      email_confirm: true,
      user_metadata: { display_name: "Alice Race" },
    });
    if (aliceErr || !aliceUser.user) {
      throw new Error(`Alice creation failed: ${aliceErr?.message}`);
    }
    const aliceId = aliceUser.user.id;
    createdUserIds.push(aliceId);

    const { data: bobUser, error: bobErr } = await admin.auth.admin.createUser({
      email: bobEmail,
      password: testPassword,
      email_confirm: true,
      user_metadata: { display_name: "Bob Race" },
    });
    if (bobErr || !bobUser.user) {
      throw new Error(`Bob creation failed: ${bobErr?.message}`);
    }
    const bobId = bobUser.user.id;
    createdUserIds.push(bobId);

    const { data: aliceSession, error: aliceSignInErr } = await anon.auth.signInWithPassword({
      email: aliceEmail,
      password: testPassword,
    });
    if (aliceSignInErr || !aliceSession.session) {
      throw new Error(`Alice sign-in failed: ${aliceSignInErr?.message}`);
    }

    const { data: bobSession, error: bobSignInErr } = await anon.auth.signInWithPassword({
      email: bobEmail,
      password: testPassword,
    });
    if (bobSignInErr || !bobSession.session) {
      throw new Error(`Bob sign-in failed: ${bobSignInErr?.message}`);
    }

    // Real production handler (no repoFactory mock, native env resolution).
    const handler = createMatchItemHandler();

    // Scenario A: Concurrent secret-authenticated requests (lost first, found second)
    const lostIdA = crypto.randomUUID();
    const foundIdA = crypto.randomUUID();
    await seedAnalyzedPair({
      admin,
      aliceId,
      bobId,
      lostId: lostIdA,
      foundId: foundIdA,
      titleBase: "Black HydroFlask Bottle",
      category: "bottle",
      colors: ["black", "silver"],
      label: "Bottle",
      tag: `race-a-${runSuffix}`,
    });

    const [resLostA, resFoundA] = await Promise.all([
      handler(
        new Request(`${url}/functions/v1/match-item`, {
          method: "POST",
          headers: { "Content-Type": "application/json", apikey: secretKey },
          body: JSON.stringify({ itemId: lostIdA, source: "concurrency_test_a_lost" }),
        }),
      ),
      handler(
        new Request(`${url}/functions/v1/match-item`, {
          method: "POST",
          headers: { "Content-Type": "application/json", apikey: secretKey },
          body: JSON.stringify({ itemId: foundIdA, source: "concurrency_test_a_found" }),
        }),
      ),
    ]);

    assertEquals(resLostA.status, 200);
    assertEquals(resFoundA.status, 200);
    const bodyLostA = await resLostA.json();
    const bodyFoundA = await resFoundA.json();
    assertEquals(bodyLostA.ok, true);
    assertEquals(bodyFoundA.ok, true);
    assertEquals(bodyLostA.status, "active");
    assertEquals(bodyFoundA.status, "active");
    assertEquals(bodyLostA.matchesInserted + bodyFoundA.matchesInserted, 1);

    const { data: itemsAfterA, error: itemsAfterAErr } = await admin
      .from("items")
      .select("id, status, match_status")
      .in("id", [lostIdA, foundIdA]);
    if (itemsAfterAErr) throw new Error(itemsAfterAErr.message);
    assertEquals(itemsAfterA?.length, 2);
    for (const row of itemsAfterA ?? []) {
      assertEquals(row.status, "active");
      assertEquals(row.match_status, "completed");
    }

    const { data: matchesA, error: matchesAErr } = await admin
      .from("matches")
      .select("id, lost_item_id, found_item_id")
      .or(
        `and(lost_item_id.eq.${lostIdA},found_item_id.eq.${foundIdA}),and(lost_item_id.eq.${foundIdA},found_item_id.eq.${lostIdA})`,
      );
    if (matchesAErr) throw new Error(matchesAErr.message);
    assertEquals(matchesA?.length, 1);
    assertEquals(matchesA?.[0].lost_item_id, lostIdA);
    assertEquals(matchesA?.[0].found_item_id, foundIdA);

    const { data: notifsA, error: notifsAErr } = await admin
      .from("notifications")
      .select("id, user_id")
      .eq("match_id", matchesA![0].id);
    if (notifsAErr) throw new Error(notifsAErr.message);
    assertEquals(notifsA?.length, 2);
    assertEquals(new Set((notifsA ?? []).map((n) => n.user_id)), new Set([aliceId, bobId]));

    // Scenario B: Concurrent owner-JWT authenticated requests (found first, lost second)
    const lostIdB = crypto.randomUUID();
    const foundIdB = crypto.randomUUID();
    await seedAnalyzedPair({
      admin,
      aliceId,
      bobId,
      lostId: lostIdB,
      foundId: foundIdB,
      titleBase: "Brown Leather Wallet",
      category: "wallet",
      colors: ["brown"],
      label: "Wallet",
      tag: `race-b-${runSuffix}`,
    });

    const [resFoundB, resLostB] = await Promise.all([
      handler(
        new Request(`${url}/functions/v1/match-item`, {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            apikey: publishableKey,
            Authorization: `Bearer ${bobSession.session.access_token}`,
          },
          body: JSON.stringify({ itemId: foundIdB, source: "concurrency_test_b_found" }),
        }),
      ),
      handler(
        new Request(`${url}/functions/v1/match-item`, {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            apikey: publishableKey,
            Authorization: `Bearer ${aliceSession.session.access_token}`,
          },
          body: JSON.stringify({ itemId: lostIdB, source: "concurrency_test_b_lost" }),
        }),
      ),
    ]);

    assertEquals(resFoundB.status, 200);
    assertEquals(resLostB.status, 200);
    const bodyFoundB = await resFoundB.json();
    const bodyLostB = await resLostB.json();
    assertEquals(bodyFoundB.ok, true);
    assertEquals(bodyLostB.ok, true);
    assertEquals(bodyFoundB.status, "active");
    assertEquals(bodyLostB.status, "active");
    assertEquals(bodyFoundB.matchesInserted + bodyLostB.matchesInserted, 1);

    const { data: itemsAfterB, error: itemsAfterBErr } = await admin
      .from("items")
      .select("id, status, match_status")
      .in("id", [lostIdB, foundIdB]);
    if (itemsAfterBErr) throw new Error(itemsAfterBErr.message);
    assertEquals(itemsAfterB?.length, 2);
    for (const row of itemsAfterB ?? []) {
      assertEquals(row.status, "active");
      assertEquals(row.match_status, "completed");
    }

    const { data: matchesB, error: matchesBErr } = await admin
      .from("matches")
      .select("id, lost_item_id, found_item_id")
      .or(
        `and(lost_item_id.eq.${lostIdB},found_item_id.eq.${foundIdB}),and(lost_item_id.eq.${foundIdB},found_item_id.eq.${lostIdB})`,
      );
    if (matchesBErr) throw new Error(matchesBErr.message);
    assertEquals(matchesB?.length, 1);
    assertEquals(matchesB?.[0].lost_item_id, lostIdB);
    assertEquals(matchesB?.[0].found_item_id, foundIdB);

    const { data: notifsB, error: notifsBErr } = await admin
      .from("notifications")
      .select("id, user_id")
      .eq("match_id", matchesB![0].id);
    if (notifsBErr) throw new Error(notifsBErr.message);
    assertEquals(notifsB?.length, 2);
    assertEquals(new Set((notifsB ?? []).map((n) => n.user_id)), new Set([aliceId, bobId]));
  } finally {
    for (const userId of createdUserIds) {
      const delRes = await fetch(`${url}/auth/v1/admin/users/${userId}`, {
        method: "DELETE",
        headers: {
          apikey: secretKey,
          Authorization: `Bearer ${secretKey}`,
        },
      });
      await delRes.body?.cancel();
    }
  }
});

Deno.test("local URL validator accepts loopback URLs and rejects hosted, remote, missing, or malformed URLs", () => {
  // Accepted loopback Supabase URLs
  assertEquals(
    validateLocalSupabaseUrl("http://127.0.0.1:54321"),
    "http://127.0.0.1:54321",
  );
  assertEquals(
    validateLocalSupabaseUrl("http://localhost:54321"),
    "http://localhost:54321",
  );
  assertEquals(
    validateLocalSupabaseUrl("http://[::1]:54321"),
    "http://[::1]:54321",
  );

  // Accepted loopback Postgres URLs
  assertEquals(
    validateLocalDatabaseUrl("postgresql://postgres@127.0.0.1:54322/postgres"),
    "postgresql://postgres@127.0.0.1:54322/postgres",
  );
  assertEquals(
    validateLocalDatabaseUrl("postgres://postgres@localhost:54322/postgres"),
    "postgres://postgres@localhost:54322/postgres",
  );
  assertEquals(
    validateLocalDatabaseUrl("postgresql://postgres@[::1]:54322/postgres"),
    "postgresql://postgres@[::1]:54322/postgres",
  );

  // Hosted Supabase URLs and non-loopback HTTP hosts are rejected with a clear message
  for (
    const badSupabaseUrl of [
      "https://jvlkeqlnumyynsdggoxs.supabase.co",
      "https://example.supabase.co",
      "http://localhost.evil.com:54321",
      "http://127.0.0.1@evil.supabase.co",
      "http://192.168.1.25:54321",
      "http://0.0.0.0:54321",
    ]
  ) {
    assertThrows(
      () => validateLocalSupabaseUrl(badSupabaseUrl),
      Error,
      "only supports local Supabase",
    );
  }

  // Remote PostgreSQL URLs and query host overrides are rejected
  for (
    const badDbUrl of [
      "postgresql://postgres@db.jvlkeqlnumyynsdggoxs.supabase.co:5432/postgres",
      "postgres://postgres@remote-db.internal:5432/postgres",
      "postgresql://postgres@10.0.0.12:5432/postgres",
      "postgresql://postgres@127.0.0.1:54322/postgres?host=db.example.supabase.co",
    ]
  ) {
    assertThrows(
      () => validateLocalDatabaseUrl(badDbUrl),
      Error,
      "only supports local Supabase",
    );
  }

  // Missing, empty, wrong-protocol, or malformed URLs are rejected
  for (
    const invalidUrl of [
      undefined,
      "",
      "   ",
      "not-a-url",
      "127.0.0.1:54321",
      "ftp://127.0.0.1:54321",
    ]
  ) {
    assertThrows(
      () => validateLocalSupabaseUrl(invalidUrl),
      Error,
      "only supports local Supabase",
    );
    assertThrows(
      () => validateLocalDatabaseUrl(invalidUrl),
      Error,
      "only supports local Supabase",
    );
  }
  assertThrows(
    () => validateLocalDatabaseUrl("http://127.0.0.1:54322/postgres"),
    Error,
    "only supports local Supabase",
  );

  // getLiveSupabaseConfig validates both URLs and never falls back to local aliases if primary is remote/invalid
  const validConfig = getLiveSupabaseConfig((key) =>
    ({
      SUPABASE_URL: "http://127.0.0.1:54321",
      SUPABASE_DB_URL: "postgresql://postgres@localhost:54322/postgres",
      SUPABASE_PUBLISHABLE_KEY: "sb_publishable_local_test",
      SUPABASE_SECRET_KEY: "sb_secret_local_test",
    })[key]
  );
  assertEquals(validConfig.url, "http://127.0.0.1:54321");
  assertEquals(validConfig.dbUrl, "postgresql://postgres@localhost:54322/postgres");

  assertThrows(
    () =>
      getLiveSupabaseConfig((key) =>
        ({
          SUPABASE_URL: "https://example.supabase.co",
          API_URL: "http://127.0.0.1:54321",
          SUPABASE_DB_URL: "postgresql://postgres@127.0.0.1:54322/postgres",
          SUPABASE_PUBLISHABLE_KEY: "sb_publishable_local_test",
          SUPABASE_SECRET_KEY: "sb_secret_local_test",
        })[key]
      ),
    Error,
    "only supports local Supabase",
  );

  assertThrows(
    () =>
      getLiveSupabaseConfig((key) =>
        ({
          SUPABASE_URL: "http://127.0.0.1:54321",
          SUPABASE_DB_URL: "postgresql://postgres@db.example.supabase.co:5432/postgres",
          DB_URL: "postgresql://postgres@127.0.0.1:54322/postgres",
          SUPABASE_PUBLISHABLE_KEY: "sb_publishable_local_test",
          SUPABASE_SECRET_KEY: "sb_secret_local_test",
        })[key]
      ),
    Error,
    "only supports local Supabase",
  );
});

Deno.test("overlapping retry_failed_item_matching executions skip locked rows and never double-enqueue", async () => {
  const { url, dbUrl, secretKey } = getLiveSupabaseConfig();

  const admin = createClient(url, secretKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const pg1 = new pg.Client({ connectionString: dbUrl });
  const pg2 = new pg.Client({ connectionString: dbUrl });
  await Promise.all([pg1.connect(), pg2.connect()]);

  const runSuffix = crypto.randomUUID().slice(0, 8);
  const ownerEmail = `retry-lock-${runSuffix}@campus.edu`;
  const createdUserIds: string[] = [];
  const createdVaultNames: string[] = [];

  const createdItemIds: string[] = [];

  try {
    // Ensure Vault has project_url and service_role_key for real pg_net queueing during this test.
    const existingVaultRes = await pg1.query<{ name: string }>(
      "SELECT name FROM vault.secrets WHERE name IN ('project_url', 'service_role_key')",
    );
    const existingNames = new Set(existingVaultRes.rows.map((r) => r.name));
    if (!existingNames.has("project_url")) {
      await pg1.query("SELECT vault.create_secret($1, 'project_url')", [url]);
      createdVaultNames.push("project_url");
    }
    if (!existingNames.has("service_role_key")) {
      await pg1.query("SELECT vault.create_secret($1, 'service_role_key')", [secretKey]);
      createdVaultNames.push("service_role_key");
    }

    const { data: ownerUser, error: ownerErr } = await admin.auth.admin.createUser({
      email: ownerEmail,
      password: `TestPass-${runSuffix}-!9`,
      email_confirm: true,
      user_metadata: { display_name: "Retry Owner" },
    });
    if (ownerErr || !ownerUser.user) {
      throw new Error(`Owner creation failed: ${ownerErr?.message}`);
    }
    const ownerId = ownerUser.user.id;
    createdUserIds.push(ownerId);

    // 1. Deterministic held-lock overlap: pg1 holds transaction open after retry_failed_item_matching
    //    while pg2 concurrently runs retry_failed_item_matching and must skip the locked row.
    const itemIdA = crypto.randomUUID();
    createdItemIds.push(itemIdA);
    const { error: insErrA } = await admin.from("items").insert({
      id: itemIdA,
      owner_id: ownerId,
      type: "lost",
      title: `Retry Lock Test A ${runSuffix}`,
      note: "Testing SKIP LOCKED overlap",
      location_text: "Library",
      image_path: `${ownerId}/${itemIdA}.jpg`,
      status: "processing",
    });
    if (insErrA) throw new Error(insErrA.message);

    // Transition to 'analyzed' (trigger runs with match_attempts = 1), then mark as failed so retry picks it up.
    await pg1.query(
      `UPDATE public.items
       SET status = 'analyzed',
           ai = '{"isValidItem":true,"category":"bottle","colors":["black"]}'::jsonb
       WHERE id = $1`,
      [itemIdA],
    );
    await pg1.query(
      `UPDATE public.items
       SET match_status = 'failed',
           match_error_code = 'MATCH_HTTP_500'
       WHERE id = $1`,
      [itemIdA],
    );

    await pg1.query("BEGIN");
    await pg1.query("SET LOCAL ROLE service_role");
    const retry1Res = await pg1.query<{ retried: number }>(
      "SELECT public.retry_failed_item_matching('0 seconds'::interval, 5, 20) AS retried",
    );
    assertEquals(retry1Res.rows[0]?.retried, 1);

    // Verify pg1's transaction-scoped enqueue matches items.match_request_id (1 row in net.http_request_queue) before commit.
    const queueCountInTx = await pg1.query<{ cnt: number }>(
      `SELECT count(*)::int AS cnt
       FROM net.http_request_queue q
       JOIN public.items i ON i.match_request_id = q.id
       WHERE i.id = $1`,
      [itemIdA],
    );
    assertEquals(queueCountInTx.rows[0]?.cnt, 1);

    // Concurrently, before pg1 commits, pg2 executes retry_failed_item_matching and must skip the locked row.
    await pg2.query("BEGIN");
    await pg2.query("SET LOCAL ROLE service_role");
    const retry2Res = await pg2.query<{ retried: number }>(
      "SELECT public.retry_failed_item_matching('0 seconds'::interval, 5, 20) AS retried",
    );
    assertEquals(retry2Res.rows[0]?.retried, 0);

    await pg2.query("COMMIT");
    await pg1.query("COMMIT");

    const afterA = await pg1.query<{
      status: string;
      match_status: string;
      match_attempts: number;
    }>(
      "SELECT status, match_status, match_attempts FROM public.items WHERE id = $1",
      [itemIdA],
    );
    assertEquals(afterA.rows[0]?.status, "analyzed");
    assertEquals(afterA.rows[0]?.match_status, "queued");
    assertEquals(afterA.rows[0]?.match_attempts, 2); // 1 initial + 1 retry (never 3)

    // Mark itemIdA active so it is no longer an eligible retry candidate for sub-test 2.
    await pg1.query(
      `UPDATE public.items
       SET status = 'active',
           match_status = 'completed'
       WHERE id = $1`,
      [itemIdA],
    );

    // 2. True parallel execution race: two simultaneous connections invoke retry_failed_item_matching.
    const itemIdB = crypto.randomUUID();
    createdItemIds.push(itemIdB);
    const { error: insErrB } = await admin.from("items").insert({
      id: itemIdB,
      owner_id: ownerId,
      type: "found",
      title: `Retry Lock Test B ${runSuffix}`,
      note: "Testing parallel Promise.all retry race",
      location_text: "Library",
      image_path: `${ownerId}/${itemIdB}.jpg`,
      status: "processing",
    });
    if (insErrB) throw new Error(insErrB.message);

    await pg1.query(
      `UPDATE public.items
       SET status = 'analyzed',
           ai = '{"isValidItem":true,"category":"bottle","colors":["black"]}'::jsonb
       WHERE id = $1`,
      [itemIdB],
    );
    await pg1.query(
      `UPDATE public.items
       SET match_status = 'failed',
           match_error_code = 'MATCH_HTTP_500'
       WHERE id = $1`,
      [itemIdB],
    );

    const runRetryOnConn = async (client: pg.Client): Promise<number> => {
      await client.query("BEGIN");
      await client.query("SET LOCAL ROLE service_role");
      const res = await client.query<{ retried: number }>(
        "SELECT public.retry_failed_item_matching('30 seconds'::interval, 5, 20) AS retried",
      );
      await client.query("COMMIT");
      return res.rows[0]?.retried ?? 0;
    };

    const [parallelA, parallelB] = await Promise.all([
      runRetryOnConn(pg1),
      runRetryOnConn(pg2),
    ]);
    assertEquals(parallelA + parallelB, 1);

    const afterB = await pg1.query<{
      status: string;
      match_status: string;
      match_attempts: number;
    }>(
      "SELECT status, match_status, match_attempts FROM public.items WHERE id = $1",
      [itemIdB],
    );
    assertEquals(afterB.rows[0]?.status, "analyzed");
    assertEquals(afterB.rows[0]?.match_status, "queued");
    assertEquals(afterB.rows[0]?.match_attempts, 2); // 1 initial + 1 retry (never 3)
  } finally {
    await Promise.all([
      pg1.query("ROLLBACK").catch(() => {}),
      pg2.query("ROLLBACK").catch(() => {}),
    ]);
    if (createdVaultNames.length > 0) {
      await pg1.query("DELETE FROM vault.secrets WHERE name = ANY($1::text[])", [
        createdVaultNames,
      ]);
    }
    if (createdItemIds.length > 0) {
      await pg1.query(
        "DELETE FROM net.http_request_queue WHERE convert_from(body, 'utf8')::jsonb->>'itemId' = ANY($1::text[])",
        [createdItemIds],
      );
    }
    await Promise.all([pg1.end(), pg2.end()]);
    for (const userId of createdUserIds) {
      const delRes = await fetch(`${url}/auth/v1/admin/users/${userId}`, {
        method: "DELETE",
        headers: {
          apikey: secretKey,
          Authorization: `Bearer ${secretKey}`,
        },
      });
      await delRes.body?.cancel();
    }
  }
});

Deno.test("concurrent resolve_match RPC handles conflicting confirmations, duplicate confirmations, and unauthorized users", async () => {
  const { url, secretKey, publishableKey } = getLiveSupabaseConfig();

  const admin = createClient(url, secretKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const anon = createClient(url, publishableKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  const runSuffix = crypto.randomUUID().slice(0, 8);
  const password = `ResolvePass-${runSuffix}-!9`;
  const createdUserIds: string[] = [];

  const createAuthedUser = async (label: string) => {
    const email = `${label}-${runSuffix}@campus.edu`;
    const { data: created, error: createErr } = await admin.auth.admin.createUser({
      email,
      password,
      email_confirm: true,
      user_metadata: { display_name: label },
    });
    if (createErr || !created.user) {
      throw new Error(`${label} creation failed: ${createErr?.message}`);
    }
    createdUserIds.push(created.user.id);

    const userClient = createClient(url, publishableKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const { data: sessionData, error: signInErr } = await userClient.auth.signInWithPassword({
      email,
      password,
    });
    if (signInErr || !sessionData.session) {
      throw new Error(`${label} sign-in failed: ${signInErr?.message}`);
    }
    return { userId: created.user.id, client: userClient };
  };

  try {
    const alice = await createAuthedUser("alice-res");
    const bob = await createAuthedUser("bob-res");
    const charlie = await createAuthedUser("charlie-res");
    const eve = await createAuthedUser("eve-res");

    // 1. Conflicting confirmation race: Bob (M1: L1<->F1) vs Charlie (M2: L1<->F2)
    const l1Id = crypto.randomUUID();
    const f1Id = crypto.randomUUID();
    const f2Id = crypto.randomUUID();

    const { error: itemErr1 } = await admin.from("items").insert([
      {
        id: l1Id,
        owner_id: alice.userId,
        type: "lost",
        title: `Blue Flask ${runSuffix}`,
        note: "Lost in library",
        location_text: "Library",
        image_path: `${alice.userId}/${l1Id}.jpg`,
        status: "active",
      },
      {
        id: f1Id,
        owner_id: bob.userId,
        type: "found",
        title: `Blue Flask Bob ${runSuffix}`,
        note: "Found in library",
        location_text: "Library",
        image_path: `${bob.userId}/${f1Id}.jpg`,
        status: "active",
      },
      {
        id: f2Id,
        owner_id: charlie.userId,
        type: "found",
        title: `Blue Flask Charlie ${runSuffix}`,
        note: "Found near cafe",
        location_text: "Cafe",
        image_path: `${charlie.userId}/${f2Id}.jpg`,
        status: "active",
      },
    ]);
    if (itemErr1) throw new Error(`Seed items failed: ${itemErr1.message}`);

    const m1Id = crypto.randomUUID();
    const m2Id = crypto.randomUUID();
    const { error: matchErr1 } = await admin.from("matches").insert([
      {
        id: m1Id,
        lost_item_id: l1Id,
        found_item_id: f1Id,
        score: 0.88,
        reason: "Color and title match",
        status: "pending",
        participants: [alice.userId, bob.userId],
      },
      {
        id: m2Id,
        lost_item_id: l1Id,
        found_item_id: f2Id,
        score: 0.77,
        reason: "Color match",
        status: "pending",
        participants: [alice.userId, charlie.userId],
      },
    ]);
    if (matchErr1) throw new Error(`Seed matches failed: ${matchErr1.message}`);

    // Unauthorized Eve & anon client cannot confirm M1
    const [eveRes, anonRes] = await Promise.all([
      eve.client.rpc("resolve_match", { p_match_id: m1Id, p_decision: "confirmed" }),
      anon.rpc("resolve_match", { p_match_id: m1Id, p_decision: "confirmed" }),
    ]);
    assertEquals(Boolean(eveRes.error), true);
    assertEquals(eveRes.error?.message.includes("MATCH_FORBIDDEN"), true);
    assertEquals(Boolean(anonRes.error), true);

    // Parallel conflicting confirmations by Bob (M1) and Charlie (M2)
    const [bobRes, charlieRes] = await Promise.all([
      bob.client.rpc("resolve_match", { p_match_id: m1Id, p_decision: "confirmed" }),
      charlie.client.rpc("resolve_match", { p_match_id: m2Id, p_decision: "confirmed" }),
    ]);

    const bobOk = !bobRes.error;
    const charlieOk = !charlieRes.error;
    assertEquals(Number(bobOk) + Number(charlieOk), 1);

    const winnerMatchId = bobOk ? m1Id : m2Id;
    const loserMatchId = bobOk ? m2Id : m1Id;
    const winnerFoundId = bobOk ? f1Id : f2Id;
    const unmatchedFoundId = bobOk ? f2Id : f1Id;
    const loserErr = bobOk ? charlieRes.error : bobRes.error;
    assertEquals(loserErr?.message.includes("MATCH_ALREADY_REJECTED"), true);

    const { data: matchStates, error: matchQueryErr } = await admin
      .from("matches")
      .select("id, status")
      .in("id", [m1Id, m2Id]);
    if (matchQueryErr) throw new Error(matchQueryErr.message);
    const matchStatusById = new Map(
      (matchStates ?? []).map((r: { id: string; status: string }) => [r.id, r.status]),
    );
    assertEquals(matchStatusById.get(winnerMatchId), "confirmed");
    assertEquals(matchStatusById.get(loserMatchId), "rejected");

    const { data: itemStates, error: itemQueryErr } = await admin
      .from("items")
      .select("id, status")
      .in("id", [l1Id, f1Id, f2Id]);
    if (itemQueryErr) throw new Error(itemQueryErr.message);
    const itemStatusById = new Map(
      (itemStates ?? []).map((r: { id: string; status: string }) => [r.id, r.status]),
    );
    assertEquals(itemStatusById.get(l1Id), "resolved");
    assertEquals(itemStatusById.get(winnerFoundId), "resolved");
    assertEquals(itemStatusById.get(unmatchedFoundId), "active");

    // 2. Parallel duplicate confirmation race on the same match M3 by Alice and Bob
    const l2Id = crypto.randomUUID();
    const f3Id = crypto.randomUUID();
    const m3Id = crypto.randomUUID();
    const { error: itemErr2 } = await admin.from("items").insert([
      {
        id: l2Id,
        owner_id: alice.userId,
        type: "lost",
        title: `Wallet ${runSuffix}`,
        note: "Lost wallet",
        location_text: "Union",
        image_path: `${alice.userId}/${l2Id}.jpg`,
        status: "active",
      },
      {
        id: f3Id,
        owner_id: bob.userId,
        type: "found",
        title: `Wallet Found ${runSuffix}`,
        note: "Found wallet",
        location_text: "Union",
        image_path: `${bob.userId}/${f3Id}.jpg`,
        status: "active",
      },
    ]);
    if (itemErr2) throw new Error(itemErr2.message);

    const { error: matchErr2 } = await admin.from("matches").insert({
      id: m3Id,
      lost_item_id: l2Id,
      found_item_id: f3Id,
      score: 0.91,
      reason: "Wallet match",
      status: "pending",
      participants: [alice.userId, bob.userId],
    });
    if (matchErr2) throw new Error(matchErr2.message);

    const [dupA, dupB] = await Promise.all([
      alice.client.rpc("resolve_match", { p_match_id: m3Id, p_decision: "confirmed" }),
      bob.client.rpc("resolve_match", { p_match_id: m3Id, p_decision: "confirmed" }),
    ]);
    assertEquals(dupA.error, null);
    assertEquals(dupB.error, null);
    const alreadyFlags = [
      Boolean((dupA.data as { already_resolved?: boolean })?.already_resolved),
      Boolean((dupB.data as { already_resolved?: boolean })?.already_resolved),
    ].sort();
    assertEquals(alreadyFlags, [false, true]);

    const { data: m3ConfirmNotifs, error: notifErr } = await admin
      .from("notifications")
      .select("id")
      .eq("match_id", m3Id)
      .eq("kind", "match_confirmed");
    if (notifErr) throw new Error(notifErr.message);
    assertEquals((m3ConfirmNotifs ?? []).length, 1);
  } finally {
    for (const userId of createdUserIds) {
      const delRes = await fetch(`${url}/auth/v1/admin/users/${userId}`, {
        method: "DELETE",
        headers: {
          apikey: secretKey,
          Authorization: `Bearer ${secretKey}`,
        },
      });
      await delRes.body?.cancel();
    }
  }
});

Deno.test("concurrent match-item and resolve_match prevent pending matches or notifications on resolved items", async () => {
  const { url, dbUrl, secretKey, publishableKey } = getLiveSupabaseConfig();

  const admin = createClient(url, secretKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const pg1 = new pg.Client({ connectionString: dbUrl });
  const pg2 = new pg.Client({ connectionString: dbUrl });
  await Promise.all([pg1.connect(), pg2.connect()]);

  const runSuffix = crypto.randomUUID().slice(0, 8);
  const password = `ToctouPass-${runSuffix}-!9`;
  const createdUserIds: string[] = [];

  const createAuthedUser = async (label: string) => {
    const email = `${label}-${runSuffix}@campus.edu`;
    const { data: created, error: createErr } = await admin.auth.admin.createUser({
      email,
      password,
      email_confirm: true,
      user_metadata: { display_name: label },
    });
    if (createErr || !created.user) {
      throw new Error(`${label} creation failed: ${createErr?.message}`);
    }
    createdUserIds.push(created.user.id);

    const userClient = createClient(url, publishableKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    });
    const { data: sessionData, error: signInErr } = await userClient.auth.signInWithPassword({
      email,
      password,
    });
    if (signInErr || !sessionData.session) {
      throw new Error(`${label} sign-in failed: ${signInErr?.message}`);
    }
    return { userId: created.user.id, client: userClient };
  };

  try {
    const alice = await createAuthedUser("alice-toctou");
    const bob = await createAuthedUser("bob-toctou");
    const charlie = await createAuthedUser("charlie-toctou");
    const dave = await createAuthedUser("dave-toctou");

    // Part 1: Deterministic held-lock TOCTOU overlap between resolve_match (pg1)
    // and insert_qualifying_matches (pg2) on overlapping item L1 + sibling item L2.
    const l1Id = crypto.randomUUID();
    const f1Id = crypto.randomUUID();
    const f2Id = crypto.randomUUID();
    const l2Id = crypto.randomUUID();
    const m1Id = crypto.randomUUID();
    const tag1 = `toctou-det-${runSuffix}`;

    const aiBottle = {
      isValidItem: true,
      category: "bottle",
      colors: ["blue"],
      labels: [{ label: "Bottle", confidence: 0.94 }],
      ocrText: tag1,
    };

    const { error: insErr1 } = await admin.from("items").insert([
      {
        id: l1Id,
        owner_id: alice.userId,
        type: "lost",
        title: `Blue HydroFlask ${tag1}`,
        note: "Lost in library",
        location_text: "Science Library",
        image_path: `${alice.userId}/${l1Id}.jpg`,
        status: "active",
        ai: aiBottle,
      },
      {
        id: f1Id,
        owner_id: bob.userId,
        type: "found",
        title: `Blue HydroFlask ${tag1}`,
        note: "Found in library",
        location_text: "Science Library",
        image_path: `${bob.userId}/${f1Id}.jpg`,
        status: "active",
        ai: aiBottle,
      },
      {
        id: l2Id,
        owner_id: dave.userId,
        type: "lost",
        title: `Blue HydroFlask Sibling ${tag1}`,
        note: "Lost in union",
        location_text: "Student Union",
        image_path: `${dave.userId}/${l2Id}.jpg`,
        status: "active",
        ai: aiBottle,
      },
      {
        id: f2Id,
        owner_id: charlie.userId,
        type: "found",
        title: `Blue HydroFlask Found ${tag1}`,
        note: "Found near cafe",
        location_text: "Science Library",
        image_path: `${charlie.userId}/${f2Id}.jpg`,
        status: "analyzed",
        ai: aiBottle,
      },
    ]);
    if (insErr1) throw new Error(`Part 1 items insert failed: ${insErr1.message}`);

    const { error: matchSeedErr1 } = await admin.from("matches").insert({
      id: m1Id,
      lost_item_id: l1Id,
      found_item_id: f1Id,
      score: 0.9,
      reason: "Color and title match",
      status: "pending",
      participants: [alice.userId, bob.userId],
    });
    if (matchSeedErr1) throw new Error(`Part 1 match seed failed: ${matchSeedErr1.message}`);

    await pg1.query("BEGIN");
    await pg1.query("SELECT set_config('request.jwt.claims', $1, true)", [
      JSON.stringify({ sub: alice.userId, role: "authenticated" }),
    ]);
    await pg1.query("SELECT set_config('request.jwt.claim.sub', $1, true)", [alice.userId]);
    await pg1.query("SET LOCAL ROLE authenticated");
    await pg1.query("SELECT public.resolve_match($1, 'confirmed')", [m1Id]);

    const batchPayload = JSON.stringify([
      {
        lost_item_id: l1Id,
        found_item_id: f2Id,
        score: 0.89,
        reason: "Stale candidate resolved in parallel",
        status: "pending",
        participants: [alice.userId, charlie.userId],
      },
      {
        lost_item_id: l2Id,
        found_item_id: f2Id,
        score: 0.86,
        reason: "Still-active sibling candidate",
        status: "pending",
        participants: [dave.userId, charlie.userId],
      },
    ]);

    const pg2InsertPromise = (async () => {
      await pg2.query("BEGIN");
      await pg2.query("SET LOCAL ROLE service_role");
      const res = await pg2.query<{ id: string }>(
        "SELECT id FROM public.insert_qualifying_matches($1::jsonb)",
        [batchPayload],
      );
      await pg2.query("COMMIT");
      return res.rows.map((r) => r.id);
    })();

    // Let pg2 hit the item lock held by pg1, then commit pg1.
    await new Promise((resolve) => setTimeout(resolve, 60));
    await pg1.query("COMMIT");

    const insertedIdsPart1 = await pg2InsertPromise;
    assertEquals(insertedIdsPart1.length, 1);

    const { data: staleMatchesPart1, error: staleErr1 } = await admin
      .from("matches")
      .select("id")
      .eq("lost_item_id", l1Id)
      .eq("found_item_id", f2Id);
    if (staleErr1) throw new Error(staleErr1.message);
    assertEquals(staleMatchesPart1?.length, 0);

    const { data: validMatchPart1, error: validErr1 } = await admin
      .from("matches")
      .select("id, status")
      .eq("id", insertedIdsPart1[0])
      .single();
    if (validErr1) throw new Error(validErr1.message);
    assertEquals(validMatchPart1?.status, "pending");

    const { data: validNotifsPart1, error: validNotifErr1 } = await admin
      .from("notifications")
      .select("user_id, kind")
      .eq("match_id", insertedIdsPart1[0])
      .eq("kind", "match_created");
    if (validNotifErr1) throw new Error(validNotifErr1.message);
    assertEquals(
      new Set((validNotifsPart1 ?? []).map((n) => n.user_id)),
      new Set([dave.userId, charlie.userId]),
    );

    // Part 2: Parallel HTTP match-item handler vs resolve_match RPC race.
    const l3Id = crypto.randomUUID();
    const f3Id = crypto.randomUUID();
    const l4Id = crypto.randomUUID();
    const f4Id = crypto.randomUUID();
    const m2Id = crypto.randomUUID();
    const tag2 = `toctou-live-${runSuffix}`;

    const aiWallet = {
      isValidItem: true,
      category: "wallet",
      colors: ["brown"],
      labels: [{ label: "Wallet", confidence: 0.94 }],
      ocrText: tag2,
    };

    const { error: insErr2 } = await admin.from("items").insert([
      {
        id: l3Id,
        owner_id: alice.userId,
        type: "lost",
        title: `Brown Leather Wallet ${tag2}`,
        note: "Lost in union",
        location_text: "Union",
        image_path: `${alice.userId}/${l3Id}.jpg`,
        status: "active",
        ai: aiWallet,
      },
      {
        id: f3Id,
        owner_id: bob.userId,
        type: "found",
        title: `Brown Leather Wallet ${tag2}`,
        note: "Found in union",
        location_text: "Union",
        image_path: `${bob.userId}/${f3Id}.jpg`,
        status: "active",
        ai: aiWallet,
      },
      {
        id: l4Id,
        owner_id: dave.userId,
        type: "lost",
        title: `Brown Leather Wallet Sibling ${tag2}`,
        note: "Lost in gym",
        location_text: "Gym",
        image_path: `${dave.userId}/${l4Id}.jpg`,
        status: "active",
        ai: aiWallet,
      },
      {
        id: f4Id,
        owner_id: charlie.userId,
        type: "found",
        title: `Brown Leather Wallet Found ${tag2}`,
        note: "Found near desk",
        location_text: "Union",
        image_path: `${charlie.userId}/${f4Id}.jpg`,
        status: "analyzed",
        ai: aiWallet,
      },
    ]);
    if (insErr2) throw new Error(`Part 2 items insert failed: ${insErr2.message}`);

    const { error: matchSeedErr2 } = await admin.from("matches").insert({
      id: m2Id,
      lost_item_id: l3Id,
      found_item_id: f3Id,
      score: 0.91,
      reason: "Wallet match",
      status: "pending",
      participants: [alice.userId, bob.userId],
    });
    if (matchSeedErr2) throw new Error(`Part 2 match seed failed: ${matchSeedErr2.message}`);

    const handler = createMatchItemHandler();
    const [matchRes, resolveRes] = await Promise.all([
      handler(
        new Request(`${url}/functions/v1/match-item`, {
          method: "POST",
          headers: { "Content-Type": "application/json", apikey: secretKey },
          body: JSON.stringify({ itemId: f4Id, source: "toctou_race_test" }),
        }),
      ),
      alice.client.rpc("resolve_match", { p_match_id: m2Id, p_decision: "confirmed" }),
    ]);

    assertEquals(matchRes.status, 200);
    const matchBody = await matchRes.json();
    assertEquals(matchBody.ok, true);
    assertEquals(matchBody.status, "active");
    assertEquals(resolveRes.error, null);

    // No pending matches may exist referencing resolved item l3Id after the race.
    const { data: pendingOnResolvedL3, error: pendingErr } = await admin
      .from("matches")
      .select("id, status")
      .eq("lost_item_id", l3Id)
      .eq("status", "pending");
    if (pendingErr) throw new Error(pendingErr.message);
    assertEquals(pendingOnResolvedL3?.length, 0);

    // Sibling active candidate l4Id <-> f4Id was still matched cleanly.
    const { data: siblingMatch, error: siblingErr } = await admin
      .from("matches")
      .select("id, status")
      .eq("lost_item_id", l4Id)
      .eq("found_item_id", f4Id);
    if (siblingErr) throw new Error(siblingErr.message);
    assertEquals(siblingMatch?.length, 1);
    assertEquals(siblingMatch?.[0].status, "pending");
  } finally {
    await Promise.all([
      pg1.query("ROLLBACK").catch(() => {}),
      pg2.query("ROLLBACK").catch(() => {}),
    ]);
    await Promise.all([pg1.end(), pg2.end()]);
    for (const userId of createdUserIds) {
      const delRes = await fetch(`${url}/auth/v1/admin/users/${userId}`, {
        method: "DELETE",
        headers: {
          apikey: secretKey,
          Authorization: `Bearer ${secretKey}`,
        },
      });
      await delRes.body?.cancel();
    }
  }
});
