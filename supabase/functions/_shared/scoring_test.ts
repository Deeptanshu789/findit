import { assertEquals } from "jsr:@std/assert@1.0.19";
import {
  computeCategoryAgreement,
  computeSafeOcrOverlap,
  computeTrigramSimilarity,
  scoreCandidatePair,
  type ScoringItemInput,
} from "./scoring.ts";

const lostBottle: ScoringItemInput = {
  id: "lost-1",
  type: "lost",
  title: "Black HydroFlask Water Bottle",
  note: "Left on 2nd floor study desk",
  locationText: "Central Library",
  category: "bottle",
  colors: ["black", "silver"],
  labels: ["Water bottle", "Drinkware", "Bottle"],
  ocrText: "HydroFlask 32oz",
};

Deno.test("exact title, category, color, label, and OCR match scores very high", () => {
  const exactFound: ScoringItemInput = {
    id: "found-1",
    type: "found",
    title: "Black HydroFlask Water Bottle",
    note: "Found on 2nd floor study desk",
    locationText: "Central Library",
    category: "bottle",
    colors: ["black", "silver"],
    labels: ["Water bottle", "Drinkware", "Bottle"],
    ocrText: "HydroFlask 32oz",
  };

  const res = scoreCandidatePair(lostBottle, exactFound);
  assertEquals(res.totalScore >= 0.9, true);
  assertEquals(res.components.categoryAgreement, 1.0);
  assertEquals(res.components.colorOverlap, 1.0);
  assertEquals(res.components.imageLabelOverlap, 1.0);
  assertEquals(res.reason.includes("same category (bottle)"), true);
});

Deno.test("partial title match with shared colors and labels produces solid score", () => {
  const partialFound: ScoringItemInput = {
    id: "found-2",
    type: "found",
    title: "Insulated Black Flask",
    note: "Library desk",
    category: "bottle",
    colors: ["black"],
    labels: ["Bottle", "Drinkware"],
    ocrText: "HydroFlask",
  };

  const res = scoreCandidatePair(lostBottle, partialFound);
  assertEquals(res.totalScore >= 0.5 && res.totalScore < 0.9, true);
  assertEquals(res.components.colorOverlap, 0.5);
});

Deno.test("trigram similarity tolerates typos in title", () => {
  const typoFound: ScoringItemInput = {
    id: "found-3",
    type: "found",
    title: "Blak HydroFlsk Watr Botle",
    note: "Study desk",
    category: "bottle",
    colors: ["black", "silver"],
    labels: ["Water bottle", "Bottle"],
    ocrText: null,
  };

  const tri = computeTrigramSimilarity(lostBottle.title, typoFound.title);
  assertEquals(tri >= 0.35, true);

  const res = scoreCandidatePair(lostBottle, typoFound);
  assertEquals(res.totalScore >= 0.55, true);
});

Deno.test("category disagreement gates total score low", () => {
  const mismatchedCategory: ScoringItemInput = {
    id: "found-4",
    type: "found",
    title: "Black HydroFlask Keychain",
    category: "keys",
    colors: ["black", "silver"],
    labels: ["Key", "Keychain"],
    ocrText: "HydroFlask",
  };

  assertEquals(computeCategoryAgreement("bottle", "keys"), 0.0);
  const res = scoreCandidatePair(lostBottle, mismatchedCategory);
  assertEquals(res.components.categoryAgreement, 0.0);
  assertEquals(res.totalScore < 0.25, true);
});

Deno.test("colour overlap differentiates matching vs non-matching colors", () => {
  const sameColor: ScoringItemInput = {
    id: "found-5a",
    type: "found",
    title: "Water Bottle",
    category: "bottle",
    colors: ["black", "silver"],
    labels: ["Bottle"],
  };
  const diffColor: ScoringItemInput = {
    id: "found-5b",
    type: "found",
    title: "Water Bottle",
    category: "bottle",
    colors: ["pink", "yellow"],
    labels: ["Bottle"],
  };

  const scoreSame = scoreCandidatePair(lostBottle, sameColor);
  const scoreDiff = scoreCandidatePair(lostBottle, diffColor);
  assertEquals(scoreSame.components.colorOverlap > scoreDiff.components.colorOverlap, true);
  assertEquals(scoreSame.totalScore > scoreDiff.totalScore, true);
});

Deno.test("empty OCR results do not break scoring or penalize textless matches", () => {
  const lostKeys: ScoringItemInput = {
    id: "lost-keys",
    type: "lost",
    title: "Silver Dorm Room Keys",
    category: "keys",
    colors: ["silver", "black"],
    labels: ["Key", "Keychain"],
    ocrText: null,
  };
  const foundKeys: ScoringItemInput = {
    id: "found-keys",
    type: "found",
    title: "Silver Dorm Room Keys",
    category: "keys",
    colors: ["silver", "black"],
    labels: ["Key", "Keychain"],
    ocrText: null,
  };

  const res = scoreCandidatePair(lostKeys, foundKeys);
  assertEquals(res.components.ocrKeywordOverlap, 0);
  assertEquals(res.totalScore >= 0.9, true);
});

Deno.test("safe OCR overlap ignores masked bullet digits", () => {
  const overlap = computeSafeOcrOverlap(
    "Student ID ••••••••34 Engineering",
    "Student ID ••••••••99 Engineering",
  );
  assertEquals(overlap, 1.0);

  const digitsOnlyMasked = computeSafeOcrOverlap("••••••••34", "••••••••34");
  assertEquals(digitsOnlyMasked, 0.0);
});

Deno.test("unrelated items score near zero", () => {
  const unrelated: ScoringItemInput = {
    id: "found-unrelated",
    type: "found",
    title: "Red Calculus Textbook",
    note: "Outside auditorium",
    category: "book",
    colors: ["red", "white"],
    labels: ["Book", "Publication"],
    ocrText: "Stewart Calculus",
  };

  const res = scoreCandidatePair(lostBottle, unrelated);
  assertEquals(res.totalScore <= 0.1, true);
});

Deno.test("DbLexicalHints integrates all 5 components without double-counting and never exposes OCR text in reason", () => {
  const source: ScoringItemInput = {
    id: "lost-id",
    type: "lost",
    title: "Campus Student Card",
    category: "id_card",
    colors: ["blue", "white"],
    labels: ["Identity document"],
    ocrText: "University ID ••••••42",
  };
  const candidate: ScoringItemInput = {
    id: "found-id",
    type: "found",
    title: "Student Card Found",
    category: "id_card",
    colors: ["blue"],
    labels: ["Identity document"],
    ocrText: "University ID ••••••42",
  };

  const res = scoreCandidatePair(source, candidate, {
    ftsScore: 0.7,
    trigramScore: 0.65,
    categoryScore: 1.0,
    colorScore: 0.5,
    labelScore: 1.0,
  });

  assertEquals(res.totalScore >= 0.75, true);
  assertEquals(res.components.ftsRelevance >= 0.7, true);
  assertEquals(res.components.categoryAgreement, 1.0);
  assertEquals(res.reason.includes("matching label text"), true);
  assertEquals(res.reason.includes("42"), false);
  assertEquals(res.reason.includes("•"), false);
});
