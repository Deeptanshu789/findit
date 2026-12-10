import { assertEquals, assertThrows } from "jsr:@std/assert@1.0.19";
import {
  ClientAnalysisInputSchema,
  detectImageMimeType,
  extractSafeSearchKeywords,
  MAX_CLIENT_LABELS,
  validateAndBuildAiMetadata,
} from "./item_metadata.ts";

Deno.test("ClientAnalysisInputSchema validates labels and rejects out-of-range confidence", () => {
  const valid = ClientAnalysisInputSchema.parse({
    labels: [
      { label: "Water bottle", confidence: 0.92 },
      { label: "Drinkware\nplastic", confidence: 0.78 },
    ],
    dominantColors: ["BLACK", "silver"],
    suggestedCategory: "bottle",
  });

  assertEquals(valid.labels.length, 2);
  assertEquals(valid.labels[1].label, "Drinkware plastic");
  assertEquals(valid.dominantColors, ["black", "silver"]);

  assertThrows(() =>
    ClientAnalysisInputSchema.parse({
      labels: [{ label: "Bottle", confidence: 1.5 }],
      dominantColors: [],
    })
  );
});

Deno.test("validateAndBuildAiMetadata caps labels at 10, filters colors, and never invents brands", () => {
  const manyLabels = Array.from({ length: 15 }, (_, idx) => ({
    label: `Label ${idx}`,
    confidence: 0.5 + idx * 0.02,
  }));

  const result = validateAndBuildAiMetadata({
    clientAnalysis: {
      labels: manyLabels,
      dominantColors: ["navy", "silver", "neon-unicorn", "navy"],
      suggestedCategory: "other",
      userCategory: "other",
    },
    itemTitle: "Blue Insulated Bottle",
    itemNote: "Lost near gym",
    itemLocationText: "Sports Complex",
    ocr: {
      ocrText: "HydroFlask ID ••••••42",
      containsId: true,
      ocrStatus: "success",
      outcomeCode: "OCR_OK",
      provider: "ocr_space",
      engine: 2,
      processingTimeMs: 250,
    },
  });

  assertEquals(result.labels.length, MAX_CLIENT_LABELS);
  assertEquals(result.labels[0].label, "Label 14");
  assertEquals(result.colors, ["navy", "silver"]);
  assertEquals(result.brand, null);
  assertEquals(result.category, "bottle");
  assertEquals(result.visionProvider, "mlkit_on_device");
  assertEquals(result.ocrProvider, "ocr_space");
  assertEquals(result.ocrEngine, 2);
  assertEquals(result.searchKeywords.includes("42"), false);
  assertEquals(result.searchKeywords.includes("hydroflask"), true);
});

Deno.test("validateAndBuildAiMetadata provides sensible fallback when no labels are detected", () => {
  const result = validateAndBuildAiMetadata({
    clientAnalysis: undefined,
    itemTitle: "Silver Keychain",
    itemNote: "Two small keys",
    itemLocationText: "Hall B",
    ocr: {
      ocrText: null,
      containsId: false,
      ocrStatus: "empty",
      outcomeCode: "OCR_EMPTY_RESULT",
      provider: "ocr_space",
      engine: 2,
      processingTimeMs: 120,
    },
  });

  assertEquals(result.category, "keys");
  assertEquals(result.labels.length, 0);
  assertEquals(result.brand, null);
  assertEquals(result.description.includes("No visual labels detected"), true);
  assertEquals(result.ocrStatus, "empty");
});

Deno.test("extractSafeSearchKeywords strips masked bullet digits and deduplicates tokens", () => {
  const keywords = extractSafeSearchKeywords({
    title: "Campus ID Card",
    note: "Found in Library",
    locationText: "Library",
    category: "id_card",
    colors: ["blue"],
    labels: [{ label: "Identity card", confidence: 0.8 }],
    ocrText: "Student ID ••••••••99 Engineering",
  });

  assertEquals(keywords.includes("99"), false);
  assertEquals(keywords.includes("engineering"), true);
  assertEquals(keywords.includes("library"), true);
});

Deno.test("detectImageMimeType falls back cleanly by file extension", () => {
  assertEquals(detectImageMimeType("a/b.png"), "image/png");
  assertEquals(detectImageMimeType("a/b.webp"), "image/webp");
  assertEquals(detectImageMimeType("a/b.jpg", "image/jpeg"), "image/jpeg");
});
