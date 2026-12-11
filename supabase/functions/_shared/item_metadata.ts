import { z } from "npm:zod@3.25.76";
import type { OcrSpaceExtractionResult } from "./ocr_space.ts";

export const ITEM_CATEGORIES = [
  "phone",
  "laptop",
  "wallet",
  "id_card",
  "keys",
  "bottle",
  "bag",
  "book",
  "headphones",
  "clothing",
  "other",
] as const;

export type ItemCategory = (typeof ITEM_CATEGORIES)[number];

export const MAX_CLIENT_LABELS = 10;
export const MAX_CLIENT_COLORS = 5;

export const ALLOWED_DOMINANT_COLORS = new Set([
  "black",
  "white",
  "gray",
  "silver",
  "red",
  "orange",
  "yellow",
  "green",
  "blue",
  "navy",
  "purple",
  "pink",
  "brown",
  "gold",
  "beige",
]);

function normalizeTextToken(raw: string): string {
  return raw
    .replace(/[\r\n\t]+/g, " ")
    .replace(/\s+/g, " ")
    .trim();
}

export const ClientImageLabelSchema = z.object({
  label: z.string().transform(normalizeTextToken).pipe(z.string().min(1).max(40)),
  confidence: z.number().finite().min(0).max(1),
});

export type ClientImageLabel = z.infer<typeof ClientImageLabelSchema>;

export const ClientAnalysisInputSchema = z.object({
  labels: z.array(ClientImageLabelSchema).max(25).default([]),
  dominantColors: z.array(z.string().transform((c) => normalizeTextToken(c).toLowerCase()))
    .max(12)
    .default([]),
  suggestedCategory: z.string().trim().toLowerCase().optional(),
  userCategory: z.string().trim().toLowerCase().optional(),
  confidenceThreshold: z.number().finite().min(0).max(1).optional(),
});

export type ClientAnalysisInput = z.infer<typeof ClientAnalysisInputSchema>;

export interface StoredAiOutput {
  isValidItem: boolean;
  category: ItemCategory;
  colors: string[];
  brand: null;
  features: string[];
  labels: ClientImageLabel[];
  description: string;
  ocrText: string | null;
  containsId: boolean;
  ocrProvider: "ocr_space";
  ocrEngine: 2;
  ocrStatus: "success" | "partial" | "empty";
  ocrOutcomeCode: "OCR_OK" | "OCR_PARTIAL" | "OCR_EMPTY_RESULT";
  visionProvider: "mlkit_on_device";
  searchKeywords: string[];
}

export function detectImageMimeType(path: string, blobType?: string): string {
  const normalized = (blobType ?? "").toLowerCase();
  if (
    normalized === "image/jpeg" ||
    normalized === "image/png" ||
    normalized === "image/webp"
  ) {
    return normalized;
  }
  const lower = path.toLowerCase();
  if (lower.endsWith(".png")) return "image/png";
  if (lower.endsWith(".webp")) return "image/webp";
  return "image/jpeg";
}

const CATEGORY_KEYWORD_MAP: ReadonlyArray<{ category: ItemCategory; keywords: string[] }> = [
  {
    category: "id_card",
    keywords: ["id card", "student id", "identity card", "badge", "campus card", "lanyard"],
  },
  {
    category: "phone",
    keywords: [
      "mobile phone",
      "cellphone",
      "smartphone",
      "iphone",
      "phone",
      "telephone",
      "telephony",
    ],
  },
  {
    category: "laptop",
    keywords: [
      "laptop",
      "notebook computer",
      "macbook",
      "chromebook",
      "computer",
      "tablet",
      "ipad",
      "keyboard",
    ],
  },
  {
    category: "wallet",
    keywords: ["wallet", "purse", "cardholder", "coin purse", "billfold", "leather wallet"],
  },
  {
    category: "keys",
    keywords: ["key", "keys", "keychain", "keyring", "car key", "padlock", "fob"],
  },
  {
    category: "bottle",
    keywords: [
      "water bottle",
      "bottle",
      "flask",
      "hydroflask",
      "thermos",
      "tumbler",
      "drinkware",
      "canteen",
    ],
  },
  {
    category: "bag",
    keywords: [
      "backpack",
      "handbag",
      "bag",
      "luggage",
      "duffel",
      "tote",
      "satchel",
      "briefcase",
      "messenger bag",
    ],
  },
  {
    category: "book",
    keywords: [
      "book",
      "textbook",
      "notebook",
      "binder",
      "journal",
      "novel",
      "publication",
      "paperback",
      "hardcover",
    ],
  },
  {
    category: "headphones",
    keywords: [
      "headphones",
      "earphones",
      "earbuds",
      "airpods",
      "headset",
      "audio equipment",
    ],
  },
  {
    category: "clothing",
    keywords: [
      "clothing",
      "jacket",
      "hoodie",
      "sweater",
      "shirt",
      "coat",
      "cap",
      "hat",
      "scarf",
      "glove",
      "outerwear",
      "footwear",
      "shoe",
      "glasses",
      "sunglasses",
    ],
  },
];

export function mapLabelsAndTextToCategory(params: {
  userCategory?: string;
  suggestedCategory?: string;
  labels: ClientImageLabel[];
  title: string;
  note: string;
  ocrText?: string | null;
}): ItemCategory {
  const isValidKnown = (raw?: string): raw is ItemCategory =>
    Boolean(raw && (ITEM_CATEGORIES as readonly string[]).includes(raw));

  if (isValidKnown(params.userCategory) && params.userCategory !== "other") {
    return params.userCategory;
  }

  // Prefer explicit text keywords in title/OCR/labels before falling back to generic suggestions.
  const combinedHaystack = [
    params.title,
    params.note,
    params.ocrText ?? "",
    ...params.labels.map((l) => l.label),
  ]
    .join(" ")
    .toLowerCase();

  for (const rule of CATEGORY_KEYWORD_MAP) {
    if (rule.keywords.some((kw) => combinedHaystack.includes(kw))) {
      return rule.category;
    }
  }

  if (isValidKnown(params.suggestedCategory)) {
    return params.suggestedCategory;
  }

  return "other";
}

export function extractSafeSearchKeywords(params: {
  title: string;
  note: string;
  locationText: string;
  category: ItemCategory;
  colors: string[];
  labels: ClientImageLabel[];
  ocrText: string | null;
}): string[] {
  const safeOcr = (params.ocrText ?? "")
    .replace(/•+\d*/g, " ")
    .trim();

  const rawText = [
    params.title,
    params.note,
    params.locationText,
    params.category,
    ...params.colors,
    ...params.labels.map((l) => l.label),
    safeOcr,
  ]
    .join(" ")
    .toLowerCase();

  const tokens = rawText.split(/[^a-z0-9]+/).filter((t) => t.length >= 2);
  return Array.from(new Set(tokens)).slice(0, 40);
}

export function validateAndBuildAiMetadata(params: {
  clientAnalysis?: ClientAnalysisInput | null;
  itemTitle: string;
  itemNote: string;
  itemLocationText: string;
  ocr: OcrSpaceExtractionResult;
}): StoredAiOutput {
  const raw = params.clientAnalysis ?? {
    labels: [],
    dominantColors: [],
  };

  const seenLabels = new Set<string>();
  const normalizedLabels: ClientImageLabel[] = [];

  for (
    const entry of [...raw.labels].sort((a, b) => b.confidence - a.confidence)
  ) {
    const key = entry.label.toLowerCase();
    if (seenLabels.has(key)) continue;
    seenLabels.add(key);
    normalizedLabels.push({
      label: entry.label,
      confidence: Math.round(entry.confidence * 1000) / 1000,
    });
    if (normalizedLabels.length >= MAX_CLIENT_LABELS) break;
  }

  const normalizedColors: string[] = [];
  const seenColors = new Set<string>();
  for (const color of raw.dominantColors) {
    const clean = color.trim().toLowerCase();
    if (!clean || seenColors.has(clean)) continue;
    if (!ALLOWED_DOMINANT_COLORS.has(clean)) continue;
    seenColors.add(clean);
    normalizedColors.push(clean);
    if (normalizedColors.length >= MAX_CLIENT_COLORS) break;
  }

  const category = mapLabelsAndTextToCategory({
    userCategory: raw.userCategory,
    suggestedCategory: raw.suggestedCategory,
    labels: normalizedLabels,
    title: params.itemTitle,
    note: params.itemLocationText
      ? `${params.itemNote} ${params.itemLocationText}`
      : params.itemNote,
    ocrText: params.ocr.ocrText,
  });

  const features = normalizedLabels.slice(0, 5).map((l) => l.label);

  // Never invent brand names or speculative descriptions beyond detected labels.
  const description = normalizedLabels.length > 0
    ? `On-device labels: ${normalizedLabels.slice(0, 5).map((l) => l.label).join(", ")}`
    : "No visual labels detected; matching uses title, notes, colors, and OCR text.";

  const searchKeywords = extractSafeSearchKeywords({
    title: params.itemTitle,
    note: params.itemNote,
    locationText: params.itemLocationText,
    category,
    colors: normalizedColors,
    labels: normalizedLabels,
    ocrText: params.ocr.ocrText,
  });

  return {
    isValidItem: true,
    category,
    colors: normalizedColors,
    brand: null,
    features,
    labels: normalizedLabels,
    description,
    ocrText: params.ocr.ocrText,
    containsId: params.ocr.containsId,
    ocrProvider: params.ocr.provider,
    ocrEngine: params.ocr.engine,
    ocrStatus: params.ocr.ocrStatus,
    ocrOutcomeCode: params.ocr.outcomeCode,
    visionProvider: "mlkit_on_device",
    searchKeywords,
  };
}
