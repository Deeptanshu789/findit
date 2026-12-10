import { assertEquals, assertRejects, assertThrows } from "jsr:@std/assert@1.0.19";
import {
  buildOcrSpaceFormData,
  buildOcrSpaceHeaders,
  extractOcrWithOcrSpace,
  normalizeOcrSpaceApiKey,
  OCR_SPACE_ENDPOINT,
  OCR_SPACE_MAX_IMAGE_BYTES,
  OcrSpaceError,
  parseOcrSpaceResponse,
  runIsolatedOcrStage,
  sanitizeOcrText,
  shouldSkipItemAnalysis,
} from "./ocr_space.ts";

const SAMPLE_BYTES = new Uint8Array([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10]);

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

Deno.test("normalizeOcrSpaceApiKey rejects missing, empty, or control-character keys", () => {
  for (const blank of ["", "   ", "\r\n\t "]) {
    const err = assertThrows(() => normalizeOcrSpaceApiKey(blank), OcrSpaceError);
    assertEquals(err.errorCode, "OCR_SPACE_NOT_CONFIGURED");
    assertEquals(err.statusCode, 500);
  }

  for (const invalid of ["key\nline", "key\rbreak", "key space", "key•nonascii"]) {
    const err = assertThrows(() => normalizeOcrSpaceApiKey(invalid), OcrSpaceError);
    assertEquals(err.errorCode, "OCR_SPACE_INVALID_KEY");
    assertEquals(err.statusCode, 500);
    assertEquals(err.message.includes(invalid), false);
  }

  assertEquals(normalizeOcrSpaceApiKey("  k_test_valid\r\n "), "k_test_valid");
});

Deno.test("buildOcrSpaceHeaders sets apikey header and never puts key in URL", () => {
  const headers = buildOcrSpaceHeaders("  k_ocr_secret_123 \n");
  assertEquals(headers.get("apikey"), "k_ocr_secret_123");
  assertEquals(OCR_SPACE_ENDPOINT.includes("apikey"), false);
  assertEquals(OCR_SPACE_ENDPOINT, "https://api.ocr.space/parse/image");
});

Deno.test("buildOcrSpaceFormData enforces Engine 2, required params, and 900 KB max", async () => {
  const form = buildOcrSpaceFormData(SAMPLE_BYTES, "image/jpeg", "photo.jpg");
  assertEquals(form.get("OCREngine"), "2");
  assertEquals(form.get("language"), "auto");
  assertEquals(form.get("detectOrientation"), "true");
  assertEquals(form.get("isOverlayRequired"), "false");

  const uploaded = form.get("file");
  assertEquals(uploaded instanceof File, true);
  if (uploaded instanceof File) {
    assertEquals(uploaded.name, "photo.jpg");
    assertEquals(uploaded.type, "image/jpeg");
    const buf = new Uint8Array(await uploaded.arrayBuffer());
    assertEquals(buf.length, SAMPLE_BYTES.length);
  }

  const oversized = new Uint8Array(OCR_SPACE_MAX_IMAGE_BYTES + 1);
  const err = assertThrows(
    () => buildOcrSpaceFormData(oversized, "image/jpeg", "huge.jpg"),
    OcrSpaceError,
  );
  assertEquals(err.errorCode, "OCR_IMAGE_TOO_LARGE");
  assertEquals(err.statusCode, 413);
});

Deno.test("extractOcrWithOcrSpace sends multipart POST with apikey header and Engine 2 exclusively", async () => {
  let capturedUrl = "";
  let capturedMethod = "";
  let capturedApiKeyHeader: string | null = null;
  let capturedEngine: FormDataEntryValue | null = null;
  let capturedLanguage: FormDataEntryValue | null = null;
  let capturedOrientation: FormDataEntryValue | null = null;
  let capturedOverlay: FormDataEntryValue | null = null;
  let capturedFilePresent = false;

  const mockFetch: typeof fetch = (input, init) => {
    capturedUrl = typeof input === "string" ? input : input.toString();
    capturedMethod = init?.method ?? "GET";
    capturedApiKeyHeader = new Headers(init?.headers).get("apikey");
    if (init?.body instanceof FormData) {
      capturedEngine = init.body.get("OCREngine");
      capturedLanguage = init.body.get("language");
      capturedOrientation = init.body.get("detectOrientation");
      capturedOverlay = init.body.get("isOverlayRequired");
      capturedFilePresent = init.body.get("file") instanceof File;
    }

    return Promise.resolve(
      new Response(
        JSON.stringify({
          ParsedResults: [
            {
              FileParseExitCode: 1,
              ParsedText: "Library Locker\nStudent ID 2025123456",
            },
          ],
          OCRExitCode: 1,
          IsErroredOnProcessing: false,
          ProcessingTimeInMilliseconds: "312",
        }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      ),
    );
  };

  const result = await extractOcrWithOcrSpace(
    SAMPLE_BYTES,
    "image/jpeg",
    "  free_key_999\n",
    { fetchImpl: mockFetch, filename: "card.jpg" },
  );

  assertEquals(capturedUrl, "https://api.ocr.space/parse/image");
  assertEquals(capturedUrl.includes("free_key_999"), false);
  assertEquals(capturedMethod, "POST");
  assertEquals(capturedApiKeyHeader, "free_key_999");
  assertEquals(capturedEngine, "2");
  assertEquals(capturedLanguage, "auto");
  assertEquals(capturedOrientation, "true");
  assertEquals(capturedOverlay, "false");
  assertEquals(capturedFilePresent, true);

  assertEquals(result.provider, "ocr_space");
  assertEquals(result.engine, 2);
  assertEquals(result.ocrStatus, "success");
  assertEquals(result.outcomeCode, "OCR_OK");
  assertEquals(result.containsId, true);
  assertEquals(result.ocrText, "Library Locker Student ID ••••••••56");
  assertEquals(result.processingTimeMs, 312);
});

Deno.test("parseOcrSpaceResponse joins multiple successful ParsedResults and handles partial OCRExitCode 2", () => {
  const multi = parseOcrSpaceResponse({
    OCRExitCode: 1,
    IsErroredOnProcessing: false,
    ParsedResults: [
      { FileParseExitCode: 1, ParsedText: "Nalgene" },
      { FileParseExitCode: 1, ParsedText: "32 oz BPA Free" },
    ],
  });
  assertEquals(multi.ocrStatus, "success");
  assertEquals(multi.ocrText, "Nalgene 32 oz BPA Free");

  const partial = parseOcrSpaceResponse({
    OCRExitCode: 2,
    IsErroredOnProcessing: true,
    ParsedResults: [
      { FileParseExitCode: 1, ParsedText: "Casio fx-991EX" },
      { FileParseExitCode: -10, ParsedText: "", ErrorMessage: "Secondary block unreadable" },
    ],
  });
  assertEquals(partial.ocrStatus, "partial");
  assertEquals(partial.outcomeCode, "OCR_PARTIAL");
  assertEquals(partial.ocrText, "Casio fx-991EX");
});

Deno.test("parseOcrSpaceResponse distinguishes empty OCR result from provider failures", () => {
  const empty = parseOcrSpaceResponse({
    OCRExitCode: 1,
    IsErroredOnProcessing: false,
    ParsedResults: [{ FileParseExitCode: 1, ParsedText: "   \r\n  " }],
  });
  assertEquals(empty.ocrStatus, "empty");
  assertEquals(empty.outcomeCode, "OCR_EMPTY_RESULT");
  assertEquals(empty.ocrText, null);
  assertEquals(empty.containsId, false);
});

Deno.test("parseOcrSpaceResponse rejects OCRExitCode 3 and 4 and FileParseExitCode failures", () => {
  const exit3 = assertThrows(
    () =>
      parseOcrSpaceResponse({
        OCRExitCode: 3,
        IsErroredOnProcessing: true,
        ErrorMessage: ["Unable to recognize characters"],
        ParsedResults: [{ FileParseExitCode: -10, ErrorMessage: "OCR Engine Parse Error" }],
      }),
    OcrSpaceError,
  );
  assertEquals(exit3.errorCode, "OCR_SPACE_PROCESSING_FAILED");

  const exit4 = assertThrows(
    () =>
      parseOcrSpaceResponse({
        OCRExitCode: 4,
        IsErroredOnProcessing: true,
        ErrorMessage: "Fatal server parsing exception",
      }),
    OcrSpaceError,
  );
  assertEquals(exit4.errorCode, "OCR_SPACE_PROCESSING_FAILED");

  const fileTimeout = assertThrows(
    () =>
      parseOcrSpaceResponse({
        OCRExitCode: 3,
        IsErroredOnProcessing: true,
        ParsedResults: [{ FileParseExitCode: -20, ErrorMessage: "OCR Timeout" }],
      }),
    OcrSpaceError,
  );
  assertEquals(fileTimeout.errorCode, "OCR_SPACE_TIMEOUT");

  const validation = assertThrows(
    () =>
      parseOcrSpaceResponse({
        OCRExitCode: 4,
        IsErroredOnProcessing: true,
        ParsedResults: [{ FileParseExitCode: -30, ErrorMessage: "Unsupported file format" }],
      }),
    OcrSpaceError,
  );
  assertEquals(validation.errorCode, "OCR_SPACE_PROCESSING_FAILED");

  const unknown = assertThrows(
    () =>
      parseOcrSpaceResponse({
        OCRExitCode: 4,
        IsErroredOnProcessing: true,
        ParsedResults: [{ FileParseExitCode: -99, ErrorMessage: "Unknown error" }],
      }),
    OcrSpaceError,
  );
  assertEquals(unknown.errorCode, "OCR_SPACE_PROCESSING_FAILED");
});

Deno.test("extractOcrWithOcrSpace never retries invalid API key, quota errors, or oversized images", async () => {
  let calls = 0;
  const invalidKeyHttpFetch: typeof fetch = () => {
    calls++;
    return Promise.resolve(new Response("Unauthorized", { status: 403 }));
  };

  const err403 = await assertRejects(
    () =>
      extractOcrWithOcrSpace(SAMPLE_BYTES, "image/jpeg", "bad-key", {
        fetchImpl: invalidKeyHttpFetch,
        sleepImpl: () => Promise.resolve(),
      }),
    OcrSpaceError,
  );
  assertEquals(calls, 1);
  assertEquals(err403.errorCode, "OCR_SPACE_INVALID_KEY");

  let jsonKeyCalls = 0;
  const invalidKeyJsonFetch: typeof fetch = () => {
    jsonKeyCalls++;
    return Promise.resolve(
      new Response(
        JSON.stringify({
          OCRExitCode: 4,
          IsErroredOnProcessing: true,
          ErrorMessage: "The API key is invalid",
        }),
        { status: 200 },
      ),
    );
  };
  const errKeyJson = await assertRejects(
    () =>
      extractOcrWithOcrSpace(SAMPLE_BYTES, "image/jpeg", "bad-key", {
        fetchImpl: invalidKeyJsonFetch,
        sleepImpl: () => Promise.resolve(),
      }),
    OcrSpaceError,
  );
  assertEquals(jsonKeyCalls, 1);
  assertEquals(errKeyJson.errorCode, "OCR_SPACE_INVALID_KEY");

  let quotaCalls = 0;
  const quotaFetch: typeof fetch = () => {
    quotaCalls++;
    return Promise.resolve(
      new Response(
        JSON.stringify({
          OCRExitCode: 4,
          IsErroredOnProcessing: true,
          ErrorMessage: "Maximum monthly limit of 25000 requests reached",
        }),
        { status: 200 },
      ),
    );
  };
  const errQuota = await assertRejects(
    () =>
      extractOcrWithOcrSpace(SAMPLE_BYTES, "image/jpeg", "valid-key", {
        fetchImpl: quotaFetch,
        sleepImpl: () => Promise.resolve(),
      }),
    OcrSpaceError,
  );
  assertEquals(quotaCalls, 1);
  assertEquals(errQuota.errorCode, "OCR_SPACE_QUOTA_EXCEEDED");

  let oversizedFetchCalls = 0;
  const oversizedErr = await assertRejects(
    () =>
      extractOcrWithOcrSpace(
        new Uint8Array(OCR_SPACE_MAX_IMAGE_BYTES + 10),
        "image/jpeg",
        "valid-key",
        {
          fetchImpl: () => {
            oversizedFetchCalls++;
            return Promise.resolve(new Response("{}"));
          },
        },
      ),
    OcrSpaceError,
  );
  assertEquals(oversizedFetchCalls, 0);
  assertEquals(oversizedErr.errorCode, "OCR_IMAGE_TOO_LARGE");
});

Deno.test("extractOcrWithOcrSpace retries 429, 5xx, network errors, and timeouts cleanly", async () => {
  let rateCalls = 0;
  const rateFetch: typeof fetch = () => {
    rateCalls++;
    if (rateCalls === 1) {
      return Promise.resolve(new Response("rate limited", { status: 429 }));
    }
    return Promise.resolve(
      new Response(
        JSON.stringify({
          OCRExitCode: 1,
          IsErroredOnProcessing: false,
          ParsedResults: [{ FileParseExitCode: 1, ParsedText: "Lenovo" }],
        }),
        { status: 200 },
      ),
    );
  };
  const recovered = await extractOcrWithOcrSpace(SAMPLE_BYTES, "image/jpeg", "valid-key", {
    fetchImpl: rateFetch,
    sleepImpl: () => Promise.resolve(),
    maxAttempts: 3,
  });
  assertEquals(rateCalls, 2);
  assertEquals(recovered.ocrText, "Lenovo");

  let rateExhaustCalls = 0;
  const err429 = await assertRejects(
    () =>
      extractOcrWithOcrSpace(SAMPLE_BYTES, "image/jpeg", "valid-key", {
        fetchImpl: () => {
          rateExhaustCalls++;
          return Promise.resolve(new Response("slow down", { status: 429 }));
        },
        sleepImpl: () => Promise.resolve(),
        maxAttempts: 2,
      }),
    OcrSpaceError,
  );
  assertEquals(rateExhaustCalls, 2);
  assertEquals(err429.errorCode, "OCR_SPACE_RATE_LIMITED");

  let err5xxCalls = 0;
  const err5xx = await assertRejects(
    () =>
      extractOcrWithOcrSpace(SAMPLE_BYTES, "image/jpeg", "valid-key", {
        fetchImpl: () => {
          err5xxCalls++;
          return Promise.resolve(new Response("bad gateway", { status: 502 }));
        },
        sleepImpl: () => Promise.resolve(),
        maxAttempts: 3,
      }),
    OcrSpaceError,
  );
  assertEquals(err5xxCalls, 3);
  assertEquals(err5xx.errorCode, "OCR_SPACE_NETWORK");

  let netCalls = 0;
  const errNet = await assertRejects(
    () =>
      extractOcrWithOcrSpace(SAMPLE_BYTES, "image/jpeg", "valid-key", {
        fetchImpl: () => {
          netCalls++;
          return Promise.reject(new Error("ECONNRESET"));
        },
        sleepImpl: () => Promise.resolve(),
        maxAttempts: 2,
      }),
    OcrSpaceError,
  );
  assertEquals(netCalls, 2);
  assertEquals(errNet.errorCode, "OCR_SPACE_NETWORK");

  let timeoutCalls = 0;
  const errTimeout = await assertRejects(
    () =>
      extractOcrWithOcrSpace(SAMPLE_BYTES, "image/jpeg", "valid-key", {
        fetchImpl: () => {
          timeoutCalls++;
          return Promise.reject(new DOMException("The signal has been aborted", "AbortError"));
        },
        sleepImpl: () => Promise.resolve(),
        maxAttempts: 2,
      }),
    OcrSpaceError,
  );
  assertEquals(timeoutCalls, 2);
  assertEquals(errTimeout.errorCode, "OCR_SPACE_TIMEOUT");
});

Deno.test("isolated OCR stage enforces idempotency on repeated item analysis without Mistral", async () => {
  assertEquals(shouldSkipItemAnalysis("active"), true);
  assertEquals(shouldSkipItemAnalysis("analyzed"), true);
  assertEquals(shouldSkipItemAnalysis("resolved"), true);
  assertEquals(shouldSkipItemAnalysis("rejected"), true);
  assertEquals(shouldSkipItemAnalysis("expired"), true);
  assertEquals(shouldSkipItemAnalysis("processing"), false);
  assertEquals(shouldSkipItemAnalysis("failed"), false);

  let downloadCalls = 0;
  let fetchCalls = 0;

  const skipped = await runIsolatedOcrStage({
    itemId: "00000000-0000-0000-0000-000000000001",
    status: "active",
    imagePath: "user-1/item-1.jpg",
    downloadImage: () => {
      downloadCalls++;
      return Promise.resolve({ bytes: SAMPLE_BYTES, mimeType: "image/jpeg" });
    },
    apiKey: "valid-key",
    requestOpts: {
      fetchImpl: () => {
        fetchCalls++;
        return Promise.resolve(new Response("{}"));
      },
    },
  });
  assertEquals(skipped.alreadyProcessed, true);
  assertEquals(downloadCalls, 0);
  assertEquals(fetchCalls, 0);

  const processed = await runIsolatedOcrStage({
    itemId: "00000000-0000-0000-0000-000000000002",
    status: "processing",
    imagePath: "user-1/item-2.jpg",
    downloadImage: () => {
      downloadCalls++;
      return Promise.resolve({ bytes: SAMPLE_BYTES, mimeType: "image/jpeg" });
    },
    apiKey: "valid-key",
    requestOpts: {
      fetchImpl: () => {
        fetchCalls++;
        return Promise.resolve(
          new Response(
            JSON.stringify({
              OCRExitCode: 1,
              IsErroredOnProcessing: false,
              ParsedResults: [{ FileParseExitCode: 1, ParsedText: "Roll No 2024556677" }],
            }),
            { status: 200 },
          ),
        );
      },
    },
  });
  assertEquals(processed.alreadyProcessed, false);
  assertEquals(downloadCalls, 1);
  assertEquals(fetchCalls, 1);
  assertEquals(processed.ocr?.containsId, true);
  assertEquals(processed.ocr?.ocrText, "Roll No ••••••••77");
});
