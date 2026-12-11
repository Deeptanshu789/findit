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
