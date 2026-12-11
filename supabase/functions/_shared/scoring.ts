import type { ItemCategory } from "./item_metadata.ts";

export const DEFAULT_MATCH_SCORE_THRESHOLD = 0.55;

export function resolveMatchThreshold(raw?: string | number | null): number {
  if (raw === undefined || raw === null || raw === "") {
    return DEFAULT_MATCH_SCORE_THRESHOLD;
  }
  const parsed = typeof raw === "number" ? raw : Number(raw);
  if (!Number.isFinite(parsed)) {
    return DEFAULT_MATCH_SCORE_THRESHOLD;
  }
  return Math.max(0.1, Math.min(0.95, parsed));
}

export interface ScoringItemInput {
  id: string;
  type: "lost" | "found";
  title: string;
  note?: string;
  locationText?: string;
  category: ItemCategory | string;
  colors: string[];
  labels: string[];
  ocrText?: string | null;
}

export interface ScoreComponents {
  ftsRelevance: number;
  trigramSimilarity: number;
  imageLabelOverlap: number;
  categoryAgreement: number;
  colorOverlap: number;
  ocrKeywordOverlap: number;
}

export interface MatchScoreResult {
  /** Deterministic similarity ranking score in [0, 1] (not a calibrated probability). */
  totalScore: number;
  components: ScoreComponents;
  reason: string;
}

const STOP_WORDS = new Set([
  "the",
  "a",
  "an",
  "and",
  "or",
  "in",
  "on",
  "at",
  "near",
  "by",
  "to",
  "of",
  "for",
  "with",
  "my",
  "i",
  "item",
  "lost",
  "found",
]);

function clamp01(value: number): number {
  if (!Number.isFinite(value)) return 0;
  return Math.max(0, Math.min(1, value));
}

export function tokenizeSafeText(text: string): string[] {
  const withoutMasks = text.replace(/•+\d*/g, " ").toLowerCase();
  const rawTokens = withoutMasks.split(/[^a-z0-9]+/).filter((t) => t.length >= 2);
  const meaningful = rawTokens.filter((t) => !STOP_WORDS.has(t));
  return Array.from(new Set(meaningful.length > 0 ? meaningful : rawTokens));
}

/**
 * Computes normalized lexical token overlap (F1/Dice blend) in [0, 1]
 * matching PostgreSQL FTS term overlap semantics without semantic embeddings.
 */
export function computeFtsRelevance(tokensA: string[], tokensB: string[]): number {
  if (tokensA.length === 0 || tokensB.length === 0) return 0;
  const setA = new Set(tokensA);
  const setB = new Set(tokensB);
  let overlap = 0;
  for (const token of setA) {
    if (setB.has(token)) overlap++;
  }
  if (overlap === 0) return 0;
  const dice = (2 * overlap) / (setA.size + setB.size);
  return clamp01(dice);
}

function buildTrigrams(input: string): Set<string> {
  const normalized = input.toLowerCase().replace(/\s+/g, " ").trim();
  if (!normalized) return new Set();
  const padded = `  ${normalized} `;
  const trigrams = new Set<string>();
  for (let i = 0; i <= padded.length - 3; i++) {
    trigrams.add(padded.slice(i, i + 3));
  }
  return trigrams;
}

/**
 * Computes character 3-gram Jaccard similarity in [0, 1] for typo-resilient title matching.
 */
export function computeTrigramSimilarity(a: string, b: string): number {
  const triA = buildTrigrams(a);
  const triB = buildTrigrams(b);
  if (triA.size === 0 || triB.size === 0) return 0;

  let intersection = 0;
  for (const tri of triA) {
    if (triB.has(tri)) intersection++;
  }
  const union = triA.size + triB.size - intersection;
  if (union === 0) return 0;
  return clamp01(intersection / union);
}

export function computeSetJaccard(a: string[], b: string[]): number {
  const setA = new Set(a.map((x) => x.trim().toLowerCase()).filter(Boolean));
  const setB = new Set(b.map((x) => x.trim().toLowerCase()).filter(Boolean));
  if (setA.size === 0 || setB.size === 0) return 0;

  let intersection = 0;
  for (const item of setA) {
    if (setB.has(item)) intersection++;
  }
  const union = setA.size + setB.size - intersection;
  if (union === 0) return 0;
  return clamp01(intersection / union);
}

export function computeCategoryAgreement(catA: string, catB: string): number {
  const a = (catA || "other").toLowerCase();
  const b = (catB || "other").toLowerCase();
  if (a === b) return 1.0;
  if (a === "other" || b === "other") return 0.35;
  if ((a === "wallet" && b === "id_card") || (a === "id_card" && b === "wallet")) {
    return 0.5;
  }
  return 0.0;
}

export function computeSafeOcrOverlap(
  ocrA?: string | null,
  ocrB?: string | null,
): number {
  const tokensA = tokenizeSafeText(ocrA ?? "");
  const tokensB = tokenizeSafeText(ocrB ?? "");
  return computeFtsRelevance(tokensA, tokensB);
}

export function buildExplainableMatchReason(params: {
  source: ScoringItemInput;
  candidate: ScoringItemInput;
  components: ScoreComponents;
}): string {
  const { source, candidate, components } = params;
  const parts: string[] = [];

  if (components.categoryAgreement >= 1.0) {
    parts.push(`same category (${source.category})`);
  } else if (components.categoryAgreement > 0) {
    parts.push(`compatible categories (${source.category}/${candidate.category})`);
  }

  if (components.trigramSimilarity >= 0.45 || components.ftsRelevance >= 0.45) {
    parts.push("matching title/keywords");
  }

  const sharedColors = source.colors
    .map((c) => c.toLowerCase())
    .filter((c) => candidate.colors.map((x) => x.toLowerCase()).includes(c));
  if (sharedColors.length > 0) {
    parts.push(`shared colors (${Array.from(new Set(sharedColors)).slice(0, 3).join(", ")})`);
  }

  const sharedLabels = source.labels
    .map((l) => l.toLowerCase())
    .filter((l) => candidate.labels.map((x) => x.toLowerCase()).includes(l));
  if (sharedLabels.length > 0) {
    parts.push(
      `matching image labels (${Array.from(new Set(sharedLabels)).slice(0, 3).join(", ")})`,
    );
  }

  // Never include raw or masked OCR strings in user-facing match reasons.
  if (components.ocrKeywordOverlap > 0.2) {
    parts.push("matching label text");
  }

  if (parts.length === 0) {
    return "Matched on overall lexical similarity and item attributes.";
  }

  const summary = `Matched on ${parts.join(", ")}.`;
  const formatted = summary.charAt(0).toUpperCase() + summary.slice(1);
  return formatted.slice(0, 500);
}

/**
 * Individual component hints from Postgres `find_candidates`.
 * Intentionally excludes pre-weighted `lexical_score` to avoid double-counting.
 */
export interface DbLexicalHints {
  ftsScore?: number;
  trigramScore?: number;
  categoryScore?: number;
  colorScore?: number;
  labelScore?: number;
}

export function scoreCandidatePair(
  source: ScoringItemInput,
  candidate: ScoringItemInput,
  dbHints?: DbLexicalHints,
): MatchScoreResult {
  const sourceTokens = tokenizeSafeText([
    source.title,
    source.note ?? "",
    source.locationText ?? "",
    ...source.labels,
    source.ocrText ?? "",
  ].join(" "));
  const candidateTokens = tokenizeSafeText([
    candidate.title,
    candidate.note ?? "",
    candidate.locationText ?? "",
    ...candidate.labels,
    candidate.ocrText ?? "",
  ].join(" "));

  const localFts = computeFtsRelevance(sourceTokens, candidateTokens);
  const ftsRelevance = dbHints?.ftsScore !== undefined
    ? clamp01(Math.max(localFts, dbHints.ftsScore))
    : localFts;

  const localTrigram = Math.max(
    computeTrigramSimilarity(source.title, candidate.title),
    computeTrigramSimilarity(
      `${source.title} ${source.note ?? ""}`.trim(),
      `${candidate.title} ${candidate.note ?? ""}`.trim(),
    ),
  );
  const trigramSimilarity = dbHints?.trigramScore !== undefined
    ? clamp01(Math.max(localTrigram, dbHints.trigramScore))
    : localTrigram;

  const localLabels = computeSetJaccard(source.labels, candidate.labels);
  const imageLabelOverlap = dbHints?.labelScore !== undefined
    ? clamp01(Math.max(localLabels, dbHints.labelScore))
    : localLabels;

  const localCategory = computeCategoryAgreement(source.category, candidate.category);
  const categoryAgreement = dbHints?.categoryScore !== undefined
    ? clamp01(Math.max(localCategory, dbHints.categoryScore))
    : localCategory;

  const localColors = computeSetJaccard(source.colors, candidate.colors);
  const colorOverlap = dbHints?.colorScore !== undefined
    ? clamp01(Math.max(localColors, dbHints.colorScore))
    : localColors;

  const ocrKeywordOverlap = computeSafeOcrOverlap(source.ocrText, candidate.ocrText);

  const components: ScoreComponents = {
    ftsRelevance,
    trigramSimilarity,
    imageLabelOverlap,
    categoryAgreement,
    colorOverlap,
    ocrKeywordOverlap,
  };

  // Strict category disagreement caps total score low so unrelated items never pass threshold.
  if (categoryAgreement === 0) {
    const gated = clamp01(0.15 * ftsRelevance + 0.1 * trigramSimilarity);
    return {
      totalScore: Math.round(gated * 1000) / 1000,
      components,
      reason: buildExplainableMatchReason({ source, candidate, components }),
    };
  }

  const hasOcrText = tokenizeSafeText(source.ocrText ?? "").length > 0 ||
    tokenizeSafeText(candidate.ocrText ?? "").length > 0;

  // Base weights: FTS 0.25, Trigram 0.20, Labels 0.20, Category 0.15, Color 0.10, OCR 0.10.
  // When neither item has OCR text, normalize over the 5 active signals (0.90) so
  // textless items are not penalized for lacking printed labels.
  const rawScore = 0.25 * ftsRelevance +
    0.20 * trigramSimilarity +
    0.20 * imageLabelOverlap +
    0.15 * categoryAgreement +
    0.10 * colorOverlap +
    (hasOcrText ? 0.10 * ocrKeywordOverlap : 0);

  const divisor = hasOcrText ? 1.0 : 0.90;
  const totalScore = Math.round(clamp01(rawScore / divisor) * 1000) / 1000;

  return {
    totalScore,
    components,
    reason: buildExplainableMatchReason({ source, candidate, components }),
  };
}
