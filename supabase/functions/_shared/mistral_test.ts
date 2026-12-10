import { assertEquals, assertRejects, assertThrows } from "jsr:@std/assert@1.0.19";
import {
  analyzeImageWithMistralVision,
  buildEmbeddingText,
  buildMistralHeaders,
  createMistralEmbedding,
  EXPECTED_EMBEDDING_DIM,
  extractOcrWithMistral,
  fetchMistralWithRetry,
  MistralError,
  normalizeMistralApiKey,
  sanitizeOcrText,
  uint8ArrayToBase64,
  VisionAnalysisSchema,
} from "./mistral.ts";

Deno.test("sanitizeOcrText masks student ID and long digit sequences", () => {
  const result = sanitizeOcrText("# Student ID\nRoll No: 2024001234\nDept: CSE");
  assertEquals(result.containsId, true);
  assertEquals(result.ocrText, "Student ID Roll No: ••••••••34 Dept: CSE");
});

Deno.test("sanitizeOcrText keeps non-ID text intact and trims to 500 chars", () => {
  const longText = "HydroFlask Insulated ".repeat(40);
  const result = sanitizeOcrText(`![img-0.jpeg](img-0.jpeg)\n${longText}`);
  assertEquals(result.containsId, false);
  assertEquals((result.ocrText ?? "").length <= 500, true);
  assertEquals((result.ocrText ?? "").includes("img-0.jpeg"), false);
});

Deno.test("VisionAnalysisSchema caps description to 40 words and rejects invalid category", () => {
  const words50 = Array.from({ length: 50 }, (_, i) => `word${i}`).join(" ");
  const parsed = VisionAnalysisSchema.parse({
    isValidItem: true,
    category: "bottle",
    colors: ["black", "silver"],
    brand: "HydroFlask",
    features: ["matte finish", "handle"],
    description: words50,
  });
  assertEquals(parsed.description.split(" ").length, 40);

  let threw = false;
  try {
    VisionAnalysisSchema.parse({
      isValidItem: true,
      category: "invalid_category",
      colors: [],
      features: [],
      description: "test",
    });
  } catch {
    threw = true;
  }
  assertEquals(threw, true);
});

Deno.test("buildEmbeddingText omits masked bullet tokens", () => {
  const text = buildEmbeddingText({
    isValidItem: true,
    category: "id_card",
    colors: ["blue", "white"],
    brand: null,
    features: ["lanyard slot"],
    description: "Campus identity card",
    ocrText: "Campus ID ••••••••34 Engineering",
    containsId: true,
  });
  assertEquals(text.includes("••••••••34"), false);
  assertEquals(text.includes("Engineering"), true);
});

Deno.test("uint8ArrayToBase64 encodes bytes cleanly", () => {
  const bytes = new TextEncoder().encode("findit");
  assertEquals(uint8ArrayToBase64(bytes), "ZmluZGl0");
});

Deno.test("analyzeImageWithMistralVision repairs invalid JSON on second attempt", async () => {
  let calls = 0;
  const mockFetch: typeof fetch = () => {
    calls++;
    const content = calls === 1 ? "not valid json" : JSON.stringify({
      isValidItem: true,
      category: "wallet",
      colors: ["brown"],
      brand: "Fossil",
      features: ["leather"],
      description: "Brown leather bifold wallet.",
    });
    return Promise.resolve(
      new Response(
        JSON.stringify({ choices: [{ message: { content } }] }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      ),
    );
  };

  const result = await analyzeImageWithMistralVision(
    "data:image/jpeg;base64,AAAA",
    "test-key",
    "mistral-small-latest",
    { fetchImpl: mockFetch, sleepImpl: () => Promise.resolve() },
  );

  assertEquals(calls, 2);
  assertEquals(result.category, "wallet");
  assertEquals(result.brand, "Fossil");
});

Deno.test("extractOcrWithMistral retries transient 503 and returns masked OCR", async () => {
  let calls = 0;
  const mockFetch: typeof fetch = () => {
    calls++;
    if (calls < 3) {
      return Promise.resolve(new Response("busy", { status: 503 }));
    }
    return Promise.resolve(
      new Response(
        JSON.stringify({
          pages: [{ markdown: "University Card\nID: 9988776655" }],
        }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      ),
    );
  };

  const res = await extractOcrWithMistral(
    "data:image/jpeg;base64,AAAA",
    "test-key",
    "mistral-ocr-latest",
    { fetchImpl: mockFetch, sleepImpl: () => Promise.resolve(), baseDelayMs: 1 },
  );

  assertEquals(calls, 3);
  assertEquals(res.containsId, true);
  assertEquals(res.ocrText, "University Card ID: ••••••••55");
});

Deno.test("createMistralEmbedding validates exact 1024 vector dimension", async () => {
  const validVec = Array.from({ length: EXPECTED_EMBEDDING_DIM }, () => 0.01);
  const okFetch: typeof fetch = () =>
    Promise.resolve(
      new Response(JSON.stringify({ data: [{ embedding: validVec }] }), { status: 200 }),
    );
  const vec = await createMistralEmbedding("bottle", "test-key", "mistral-embed", {
    fetchImpl: okFetch,
  });
  assertEquals(vec.length, EXPECTED_EMBEDDING_DIM);

  const badFetch: typeof fetch = () =>
    Promise.resolve(
      new Response(JSON.stringify({ data: [{ embedding: [0.1, 0.2] }] }), { status: 200 }),
    );
  await assertRejects(
    () =>
      createMistralEmbedding("bottle", "test-key", "mistral-embed", {
        fetchImpl: badFetch,
      }),
    MistralError,
    "Expected 1024-dim embedding",
  );
});

Deno.test("normalizeMistralApiKey rejects missing, empty, or whitespace-only keys", () => {
  for (const blank of ["", "   ", "\r\n\t "]) {
    const err = assertThrows(
      () => normalizeMistralApiKey(blank),
      MistralError,
    );
    assertEquals(err.errorCode, "MISSING_MISTRAL_KEY");
    assertEquals(err.statusCode, 500);
  }
});

Deno.test("normalizeMistralApiKey trims leading/trailing whitespace and rejects internal control chars", () => {
  assertEquals(normalizeMistralApiKey("  mistral_abc123\r\n "), "mistral_abc123");

  for (
    const invalid of [
      "abc\ndef",
      "abc\rdef",
      "abc\x00def",
      "abc\tdef",
      "abc def",
      "abc•def",
    ]
  ) {
    const err = assertThrows(
      () => normalizeMistralApiKey(invalid),
      MistralError,
    );
    assertEquals(err.errorCode, "INVALID_MISTRAL_KEY");
    assertEquals(err.statusCode, 500);
    assertEquals(err.message.includes(invalid), false);
  }
});

Deno.test("buildMistralHeaders constructs valid Headers and trims key before fetch", () => {
  const headers = buildMistralHeaders("  sk_test_trimmed\n");
  assertEquals(headers instanceof Headers, true);
  assertEquals(headers.get("Content-Type"), "application/json");
  assertEquals(headers.get("Authorization"), "Bearer sk_test_trimmed");
});

Deno.test("fetchMistralWithRetry distinguishes header TypeError from genuine network errors", async () => {
  let headerCalls = 0;
  const headerErrFetch: typeof fetch = () => {
    headerCalls++;
    return Promise.reject(new TypeError("failed to parse header value"));
  };

  const headerErr = await assertRejects(
    () =>
      fetchMistralWithRetry(
        "https://api.mistral.ai/v1/chat/completions",
        "test-key",
        {},
        "MISTRAL_VISION",
        {
          fetchImpl: headerErrFetch,
          sleepImpl: () => Promise.resolve(),
        },
      ),
    MistralError,
  );
  assertEquals(headerCalls, 1);
  assertEquals(headerErr.errorCode, "MISTRAL_VISION_INVALID_REQUEST");
  assertEquals(headerErr.statusCode, 500);

  let netCalls = 0;
  const netErrFetch: typeof fetch = () => {
    netCalls++;
    return Promise.reject(new Error("connection reset by peer"));
  };

  const netErr = await assertRejects(
    () =>
      fetchMistralWithRetry(
        "https://api.mistral.ai/v1/chat/completions",
        "test-key",
        {},
        "MISTRAL_VISION",
        {
          fetchImpl: netErrFetch,
          sleepImpl: () => Promise.resolve(),
          maxAttempts: 3,
        },
      ),
    MistralError,
  );
  assertEquals(netCalls, 3);
  assertEquals(netErr.errorCode, "MISTRAL_VISION_NETWORK");
  assertEquals(netErr.statusCode, 503);
});

Deno.test("Vision, OCR, and embedding requests all send trimmed Bearer Headers", async () => {
  const seenHeaders: Array<{ url: string; auth: string | null; contentType: string | null }> = [];
  const validVec = Array.from({ length: EXPECTED_EMBEDDING_DIM }, () => 0.02);

  const recordingFetch: typeof fetch = (input, init) => {
    const url = typeof input === "string" ? input : input.toString();
    const headers = new Headers(init?.headers);
    seenHeaders.push({
      url,
      auth: headers.get("Authorization"),
      contentType: headers.get("Content-Type"),
    });

    if (url.endsWith("/chat/completions")) {
      return Promise.resolve(
        new Response(
          JSON.stringify({
            choices: [{
              message: {
                content: JSON.stringify({
                  isValidItem: true,
                  category: "keys",
                  colors: ["silver"],
                  brand: null,
                  features: ["keychain"],
                  description: "Silver house keys on ring.",
                }),
              },
            }],
          }),
          { status: 200 },
        ),
      );
    }
    if (url.endsWith("/ocr")) {
      return Promise.resolve(
        new Response(JSON.stringify({ pages: [{ markdown: "Room 204" }] }), { status: 200 }),
      );
    }
    return Promise.resolve(
      new Response(JSON.stringify({ data: [{ embedding: validVec }] }), { status: 200 }),
    );
  };

  const dirtyKey = "  test-key\r\n";
  await analyzeImageWithMistralVision(
    "data:image/jpeg;base64,AAAA",
    dirtyKey,
    "mistral-small-latest",
    { fetchImpl: recordingFetch },
  );
  await extractOcrWithMistral(
    "data:image/jpeg;base64,AAAA",
    dirtyKey,
    "mistral-ocr-latest",
    { fetchImpl: recordingFetch },
  );
  await createMistralEmbedding("keys silver", dirtyKey, "mistral-embed", {
    fetchImpl: recordingFetch,
  });

  assertEquals(seenHeaders.length, 3);
  for (const entry of seenHeaders) {
    assertEquals(entry.auth, "Bearer test-key");
    assertEquals(entry.contentType, "application/json");
  }
});
