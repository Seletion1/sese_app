import * as admin from "firebase-admin";
import { HttpsError } from "firebase-functions/v2/https";
import { guardedOnCall, requireAccountActive } from "./accountGuard";
import { writeOperationalAuditLog } from "./auditLogs";
import {
  DriverOnboardingConfig,
  getDriverOnboardingConfig,
} from "./driverOnboardingConfig";
import {
  fetchImageAsBase64,
  getUnifiedAiSettings,
  resolveGeminiApiKeyForService,
} from "./aiVerification";

const db = () => admin.firestore();

const MAX_RETRIES_BEFORE_ESCALATION = 2; // 3 total attempts (initial + 2 retries)
const PASS_CONFIDENCE_THRESHOLD = 0.8;
const HUB_REVIEW_TOPIC = "hub_review_alerts";

export type RiskFaceTriggerCode =
  | "device_switch"
  | "inactivity"
  | "unusual_zone"
  | "high_unpaid_balance"
  | "unusual_delivery_delay";

export interface RiskFaceCheckEvaluation {
  required: boolean;
  escalated: boolean;
  triggerCode: RiskFaceTriggerCode | null;
  reasonMessage: string;
  cooldownActive: boolean;
  failedAttempts: number;
  maxRetries: number;
}

export interface EvaluateRiskInputs {
  config: DriverOnboardingConfig;
  nowMs: number;
  deviceId: string;
  lastVerifiedDeviceId: string;
  lastActivityMs: number | null;
  lastFaceCheckPassedMs: number | null;
  faceCheckEscalated: boolean;
  failedAttempts: number;
  currentLat?: number | null;
  currentLng?: number | null;
  typicalZoneLat?: number | null;
  typicalZoneLng?: number | null;
  unpaidBalance?: number;
  activeDeliveryDelayMinutes?: number;
}

function toMillis(raw: unknown): number | null {
  if (raw == null) return null;
  if (typeof raw === "number" && Number.isFinite(raw)) return raw;
  if (typeof raw === "object" && "toMillis" in (raw as Record<string, unknown>)) {
    const fn = (raw as { toMillis?: () => number }).toMillis;
    if (typeof fn === "function") return fn.call(raw);
  }
  if (typeof raw === "string") {
    const parsed = Date.parse(raw);
    if (!Number.isNaN(parsed)) return parsed;
  }
  return null;
}

/** Haversine distance in kilometers between two lat/lng points. */
export function haversineKm(
  lat1: number,
  lng1: number,
  lat2: number,
  lng2: number
): number {
  const R = 6371;
  const toRad = (deg: number) => (deg * Math.PI) / 180;
  const dLat = toRad(lat2 - lat1);
  const dLng = toRad(lng2 - lng1);
  const a =
    Math.sin(dLat / 2) * Math.sin(dLat / 2) +
    Math.cos(toRad(lat1)) *
      Math.cos(toRad(lat2)) *
      Math.sin(dLng / 2) *
      Math.sin(dLng / 2);
  return R * 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a));
}

/**
 * Pure, deterministic risk-trigger evaluator (unit-testable).
 *
 * - Never permanently locks a driver to a physical device; legitimate phone
 *   swaps simply trigger a quick face check.
 * - Respects `cooldownHours` after a passed check so normal shifts stay
 *   frictionless.
 */
export function evaluateRiskFaceCheckTriggers(
  input: EvaluateRiskInputs
): RiskFaceCheckEvaluation {
  const { config, nowMs } = input;
  if (input.faceCheckEscalated) {
    return {
      required: true,
      escalated: true,
      triggerCode: "device_switch",
      reasonMessage:
        "Identity check is under SeseHub human review. New jobs and payouts are paused until cleared.",
      cooldownActive: false,
      failedAttempts: input.failedAttempts,
      maxRetries: MAX_RETRIES_BEFORE_ESCALATION,
    };
  }

  if (!config.enableRiskFaceCheck) {
    return {
      required: false,
      escalated: false,
      triggerCode: null,
      reasonMessage: "",
      cooldownActive: false,
      failedAttempts: input.failedAttempts,
      maxRetries: MAX_RETRIES_BEFORE_ESCALATION,
    };
  }

  // Cooldown guard: avoid repeated prompts during the same shift after passing.
  const cooldownMs = Math.max(1, config.cooldownHours) * 60 * 60 * 1000;
  const deviceSwitched =
    config.triggerOnDeviceSwitch &&
    Boolean(input.deviceId) &&
    Boolean(input.lastVerifiedDeviceId) &&
    input.deviceId !== input.lastVerifiedDeviceId;

  if (
    !deviceSwitched &&
    input.lastFaceCheckPassedMs != null &&
    nowMs - input.lastFaceCheckPassedMs < cooldownMs
  ) {
    return {
      required: false,
      escalated: false,
      triggerCode: null,
      reasonMessage: "",
      cooldownActive: true,
      failedAttempts: input.failedAttempts,
      maxRetries: MAX_RETRIES_BEFORE_ESCALATION,
    };
  }

  // 1. Device switch (legitimate phone swaps allowed via instant face check)
  if (deviceSwitched) {
    return {
      required: true,
      escalated: false,
      triggerCode: "device_switch",
      reasonMessage: "New device detected",
      cooldownActive: false,
      failedAttempts: input.failedAttempts,
      maxRetries: MAX_RETRIES_BEFORE_ESCALATION,
    };
  }

  // 2. Inactivity (returning after N+ days)
  if (config.triggerAfterInactiveDays > 0 && input.lastActivityMs != null) {
    const inactiveDays = Math.floor(
      (nowMs - input.lastActivityMs) / (24 * 60 * 60 * 1000)
    );
    if (inactiveDays >= config.triggerAfterInactiveDays) {
      return {
        required: true,
        escalated: false,
        triggerCode: "inactivity",
        reasonMessage: `Welcome back after ${inactiveDays} day${inactiveDays === 1 ? "" : "s"}`,
        cooldownActive: false,
        failedAttempts: input.failedAttempts,
        maxRetries: MAX_RETRIES_BEFORE_ESCALATION,
      };
    }
  }

  // 3. Unusual operating zone
  if (
    config.triggerOnUnusualZone &&
    typeof input.currentLat === "number" &&
    typeof input.currentLng === "number" &&
    typeof input.typicalZoneLat === "number" &&
    typeof input.typicalZoneLng === "number"
  ) {
    const distKm = haversineKm(
      input.currentLat,
      input.currentLng,
      input.typicalZoneLat,
      input.typicalZoneLng
    );
    if (distKm > config.unusualZoneRadiusKm) {
      return {
        required: true,
        escalated: false,
        triggerCode: "unusual_zone",
        reasonMessage: "Unusual operating zone detected",
        cooldownActive: false,
        failedAttempts: input.failedAttempts,
        maxRetries: MAX_RETRIES_BEFORE_ESCALATION,
      };
    }
  }

  // 4. High unpaid balance
  if (
    config.triggerOnHighUnpaidBalance &&
    typeof input.unpaidBalance === "number" &&
    input.unpaidBalance >= config.highUnpaidBalanceThreshold
  ) {
    return {
      required: true,
      escalated: false,
      triggerCode: "high_unpaid_balance",
      reasonMessage: "High unpaid balance security check",
      cooldownActive: false,
      failedAttempts: input.failedAttempts,
      maxRetries: MAX_RETRIES_BEFORE_ESCALATION,
    };
  }

  // 5. Unusual delivery delay
  if (
    config.triggerOnUnusualDeliveryDelay &&
    typeof input.activeDeliveryDelayMinutes === "number" &&
    input.activeDeliveryDelayMinutes >= config.unusualDeliveryDelayMinutes
  ) {
    return {
      required: true,
      escalated: false,
      triggerCode: "unusual_delivery_delay",
      reasonMessage: "Extended delivery time check",
      cooldownActive: false,
      failedAttempts: input.failedAttempts,
      maxRetries: MAX_RETRIES_BEFORE_ESCALATION,
    };
  }

  return {
    required: false,
    escalated: false,
    triggerCode: null,
    reasonMessage: "",
    cooldownActive: false,
    failedAttempts: input.failedAttempts,
    maxRetries: MAX_RETRIES_BEFORE_ESCALATION,
  };
}

/**
 * Callable: evaluateDriverFaceCheck
 * Evaluates risk triggers for the authenticated driver using existing
 * `drivers/{uid}`, `wallets/{uid}`, and `platformConfig/driverOnboardingConfig`.
 */
export const evaluateDriverFaceCheck = guardedOnCall<{
  deviceId?: string;
  latitude?: number;
  longitude?: number;
}>(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Authentication required.");
  }
  const uid = request.auth.uid;
  await requireAccountActive(uid, "driver");

  const data = request.data ?? {};
  const deviceId = String(data.deviceId ?? "").trim().slice(0, 128);
  const currentLat =
    typeof data.latitude === "number" && Number.isFinite(data.latitude)
      ? data.latitude
      : null;
  const currentLng =
    typeof data.longitude === "number" && Number.isFinite(data.longitude)
      ? data.longitude
      : null;

  const driverRef = db().collection("drivers").doc(uid);
  const userRef = db().collection("users").doc(uid);
  const walletRef = db().collection("wallets").doc(uid);

  const [config, driverSnap, userSnap, walletSnap] = await Promise.all([
    getDriverOnboardingConfig(),
    driverRef.get(),
    userRef.get(),
    walletRef.get(),
  ]);

  const u = (userSnap.exists ? (userSnap.data() ?? {}) : {}) as Record<string, unknown>;
  const d = (driverSnap.exists ? (driverSnap.data() ?? {}) : {}) as Record<string, unknown>;

  // Server-only review/test account exemption (non-writable by clients in firestore.rules)
  if (d.exemptFromFaceCheck === true || u.exemptFromFaceCheck === true) {
    return {
      required: false,
      exempt: true,
      escalated: false,
      triggerCode: null,
      reasonMessage: "",
      cooldownActive: false,
      failedAttempts: 0,
      maxRetries: MAX_RETRIES_BEFORE_ESCALATION,
    };
  }

  if (!driverSnap.exists) {
    return {
      required: false,
      escalated: false,
      triggerCode: null,
      reasonMessage: "",
      cooldownActive: false,
      failedAttempts: 0,
      maxRetries: MAX_RETRIES_BEFORE_ESCALATION,
    };
  }

  const w = (walletSnap.data() ?? {}) as Record<string, unknown>;

  // Only trigger face checks for drivers who already have a reference photo on file
  const refPhotoUrl = String(
    d.selfieUrl ?? d.photoUrl ?? d.idFrontUrl ?? ""
  ).trim();
  if (!refPhotoUrl) {
    return {
      required: false,
      escalated: false,
      triggerCode: null,
      reasonMessage: "",
      cooldownActive: false,
      failedAttempts: 0,
      maxRetries: MAX_RETRIES_BEFORE_ESCALATION,
    };
  }

  const lastVerifiedDeviceId = String(d.lastVerifiedDeviceId ?? "").trim();
  const typicalZone =
    d.typicalOperatingZone && typeof d.typicalOperatingZone === "object"
      ? (d.typicalOperatingZone as Record<string, unknown>)
      : null;
  const typicalZoneLat =
    typeof typicalZone?.lat === "number" ? typicalZone.lat : null;
  const typicalZoneLng =
    typeof typicalZone?.lng === "number" ? typicalZone.lng : null;

  const unpaidBalance =
    typeof w.unpaidCommissionNaira === "number"
      ? w.unpaidCommissionNaira
      : typeof d.unpaidCashBalance === "number"
        ? d.unpaidCashBalance
        : 0;

  const nowMs = Date.now();
  let activeDeliveryDelayMinutes = 0;
  try {
    const activeTripSnap = await db()
      .collection("trips")
      .where("driverId", "==", uid)
      .where("status", "in", ["DRIVER_ACCEPTED", "DRIVER_ARRIVING", "IN_PROGRESS"])
      .limit(1)
      .get();
    if (!activeTripSnap.empty) {
      const t = activeTripSnap.docs[0].data() as Record<string, unknown>;
      const startedMs =
        toMillis(t.tripStartedAt) ?? toMillis(t.startedAt) ?? toMillis(t.acceptedAt);
      const expectedMins =
        typeof t.durationMins === "number" && Number.isFinite(t.durationMins)
          ? t.durationMins
          : 30;
      if (startedMs != null) {
        const elapsedMins = Math.floor((nowMs - startedMs) / 60000);
        activeDeliveryDelayMinutes = Math.max(0, elapsedMins - expectedMins);
      }
    }
  } catch {
    // Non-fatal
  }

  const evaluation = evaluateRiskFaceCheckTriggers({
    config,
    nowMs,
    deviceId,
    lastVerifiedDeviceId,
    lastActivityMs: toMillis(d.lastActivityAt) ?? toMillis(d.updatedAt),
    lastFaceCheckPassedMs: toMillis(d.lastFaceCheckPassedAt),
    faceCheckEscalated: d.faceCheckEscalated === true,
    failedAttempts: Number(d.faceCheckFailedAttempts ?? 0),
    currentLat,
    currentLng,
    typicalZoneLat,
    typicalZoneLng,
    unpaidBalance,
    activeDeliveryDelayMinutes,
  });

  // Record baseline device & typical zone on first seen, and touch lastActivityAt
  const touchUpdates: Record<string, unknown> = {
    lastActivityAt: admin.firestore.FieldValue.serverTimestamp(),
  };
  if (deviceId && !lastVerifiedDeviceId) {
    touchUpdates.lastVerifiedDeviceId = deviceId;
  }
  if (
    currentLat != null &&
    currentLng != null &&
    typicalZoneLat == null &&
    typicalZoneLng == null
  ) {
    touchUpdates.typicalOperatingZone = { lat: currentLat, lng: currentLng };
  }
  if (evaluation.required && !evaluation.escalated) {
    touchUpdates.faceCheckRequired = true;
    touchUpdates.faceCheckTriggerReason = evaluation.reasonMessage;
  }
  await driverRef.set(touchUpdates, { merge: true });

  return evaluation;
});

async function compareFacesViaGemini(params: {
  referenceUrl: string;
  liveUrl: string;
}): Promise<{ matched: boolean; confidence: number; note: string }> {
  const [refImg, liveImg] = await Promise.all([
    fetchImageAsBase64(params.referenceUrl),
    fetchImageAsBase64(params.liveUrl),
  ]);
  if (!refImg || !liveImg) {
    return {
      matched: false,
      confidence: 0,
      note: "Could not read one of the face images. Please retake in better lighting.",
    };
  }

  const settings = await getUnifiedAiSettings();
  const apiKey = await resolveGeminiApiKeyForService("kyc");
  const modelName = settings.kycModelId || "gemini-2.5-flash-lite";

  let endpoint = "";
  const headers: Record<string, string> = { "Content-Type": "application/json" };
  if (apiKey) {
    endpoint = `https://generativelanguage.googleapis.com/v1beta/models/${encodeURIComponent(modelName)}:generateContent?key=${encodeURIComponent(apiKey)}`;
  } else if (settings.useVertexFallback) {
    const projectId =
      process.env.GCLOUD_PROJECT ||
      process.env.GCP_PROJECT ||
      admin.app().options.projectId ||
      "sese-ride";
    const credential = admin.app().options.credential;
    const tokenRes = credential ? await credential.getAccessToken() : null;
    if (!tokenRes?.access_token) {
      throw new Error("Vertex AI token unavailable for face check.");
    }
    headers["Authorization"] = `Bearer ${tokenRes.access_token}`;
    endpoint = `https://us-central1-aiplatform.googleapis.com/v1/projects/${encodeURIComponent(projectId)}/locations/us-central1/publishers/google/models/${encodeURIComponent(modelName)}:generateContent`;
  } else {
    throw new Error("Gemini API key not configured.");
  }

  const prompt = [
    "Compare the two images: Image 1 is the driver's verified profile/ID reference photo; Image 2 is a live selfie taken right now.",
    "Determine whether both photos show the SAME real person (not a photo of a screen/printout, not heavily obscured).",
    "Return ONLY valid JSON: {\"matched\": true|false, \"confidence\": 0.0..1.0, \"note\": \"short reason\"}",
  ].join("\n");

  const body = {
    contents: [
      {
        role: "user",
        parts: [
          { text: prompt },
          { text: "Image 1: Verified Reference Photo" },
          { inlineData: { mimeType: refImg.mimeType, data: refImg.base64Data } },
          { text: "Image 2: Live Face Check Selfie" },
          { inlineData: { mimeType: liveImg.mimeType, data: liveImg.base64Data } },
        ],
      },
    ],
    generationConfig: {
      temperature: 0.1,
      responseMimeType: "application/json",
    },
  };

  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 25000);
  try {
    const res = await fetch(endpoint, {
      method: "POST",
      headers,
      body: JSON.stringify(body),
      signal: controller.signal,
    });
    if (!res.ok) {
      throw new Error(`Gemini face check HTTP ${res.status}`);
    }
    const json = (await res.json()) as {
      candidates?: Array<{ content?: { parts?: Array<{ text?: string }> } }>;
    };
    const raw = (json.candidates?.[0]?.content?.parts?.[0]?.text ?? "")
      .trim()
      .replace(/^```json\s*/i, "")
      .replace(/^```\s*/i, "")
      .replace(/\s*```$/i, "");
    const parsed = JSON.parse(raw) as {
      matched?: boolean;
      confidence?: number;
      note?: string;
    };
    const conf =
      typeof parsed.confidence === "number" && Number.isFinite(parsed.confidence)
        ? Math.max(0, Math.min(1, parsed.confidence))
        : 0;
    return {
      matched: parsed.matched === true && conf >= PASS_CONFIDENCE_THRESHOLD,
      confidence: conf,
      note: String(parsed.note ?? "").trim(),
    };
  } finally {
    clearTimeout(timeout);
  }
}

/**
 * Callable: verifyDriverFaceCheck
 * Compares the driver's live selfie against their existing verified profile/ID
 * reference photo.
 * - Pass: clears the prompt immediately, records deviceId + cooldown timestamp.
 * - Fail (attempt 1-2): returns remaining retries for lighting/angle.
 * - Repeated fail (attempt 3+): pauses new jobs/payouts and flags SeseHub
 *   human review queue (never auto-bans permanently).
 */
export const verifyDriverFaceCheck = guardedOnCall<{
  livePhotoUrl: string;
  deviceId?: string;
  triggerCode?: string;
  triggerReason?: string;
}>(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Authentication required.");
  }
  const uid = request.auth.uid;
  await requireAccountActive(uid, "driver");

  const driverRef = db().collection("drivers").doc(uid);
  const userRef = db().collection("users").doc(uid);
  const [snap, userSnap] = await Promise.all([driverRef.get(), userRef.get()]);
  const d = (snap.exists ? (snap.data() ?? {}) : {}) as Record<string, unknown>;
  const u = (userSnap.exists ? (userSnap.data() ?? {}) : {}) as Record<string, unknown>;

  if (d.exemptFromFaceCheck === true || u.exemptFromFaceCheck === true) {
    return {
      required: false,
      exempt: true,
      passed: true,
      escalated: false,
      remainingRetries: MAX_RETRIES_BEFORE_ESCALATION,
      message: "Account is exempt from face verification.",
    };
  }

  const data = request.data ?? ({} as { livePhotoUrl: string });
  const livePhotoUrl = String(data.livePhotoUrl ?? "").trim();
  if (!livePhotoUrl.startsWith("https://") && !livePhotoUrl.startsWith("gs://")) {
    throw new HttpsError("invalid-argument", "A valid live selfie URL is required.");
  }

  const deviceId = String(data.deviceId ?? "").trim().slice(0, 128);
  const triggerReason =
    String(data.triggerReason ?? data.triggerCode ?? "Risk check").trim().slice(0, 160);

  if (!snap.exists) {
    throw new HttpsError("not-found", "Driver profile not found.");
  }
  const referenceUrl = String(
    d.selfieUrl ?? d.photoUrl ?? d.idFrontUrl ?? ""
  ).trim();
  if (!referenceUrl) {
    throw new HttpsError(
      "failed-precondition",
      "No verified reference photo on file yet."
    );
  }

  let result: { matched: boolean; confidence: number; note: string };
  try {
    result = await compareFacesViaGemini({ referenceUrl, liveUrl: livePhotoUrl });
  } catch (err) {
    console.warn(`[verifyDriverFaceCheck] Gemini comparison error (${uid}):`, err);
    result = {
      matched: false,
      confidence: 0,
      note: "Could not clearly verify your face. Please try again in good lighting.",
    };
  }

  const nowTs = admin.firestore.FieldValue.serverTimestamp();
  const prevHistory = Array.isArray(d.faceCheckHistory)
    ? (d.faceCheckHistory as Array<Record<string, unknown>>).slice(-19)
    : [];

  if (result.matched) {
    const entry = {
      status: "passed",
      triggerReason,
      deviceId,
      confidence: Number(result.confidence.toFixed(3)),
      timestampIso: new Date().toISOString(),
    };
    await driverRef.set(
      {
        ...(deviceId ? { lastVerifiedDeviceId: deviceId } : {}),
        lastFaceCheckPassedAt: nowTs,
        lastFaceCheckTrigger: triggerReason,
        lastActivityAt: nowTs,
        faceCheckRequired: false,
        faceCheckEscalated: false,
        faceCheckFailedAttempts: 0,
        faceCheckTriggerReason: "",
        faceCheckHistory: [...prevHistory, entry],
        updatedAt: nowTs,
      },
      { merge: true }
    );
    return {
      passed: true,
      escalated: false,
      remainingRetries: MAX_RETRIES_BEFORE_ESCALATION,
      message: "Face check passed. You're good to continue working!",
    };
  }

  const nextAttempts = Number(d.faceCheckFailedAttempts ?? 0) + 1;
  const shouldEscalate = nextAttempts > MAX_RETRIES_BEFORE_ESCALATION;
  const remainingRetries = Math.max(0, MAX_RETRIES_BEFORE_ESCALATION + 1 - nextAttempts);

  const entry = {
    status: shouldEscalate ? "escalated" : "retry",
    triggerReason,
    deviceId,
    confidence: Number(result.confidence.toFixed(3)),
    note: result.note,
    livePhotoUrl,
    timestampIso: new Date().toISOString(),
  };

  const updatePayload: Record<string, unknown> = {
    faceCheckFailedAttempts: nextAttempts,
    faceCheckHistory: [...prevHistory, entry],
    faceCheckLastPhotoUrl: livePhotoUrl,
    updatedAt: nowTs,
  };

  if (shouldEscalate) {
    updatePayload.faceCheckEscalated = true;
    updatePayload.faceCheckRequired = true;
    updatePayload.complianceBlocked = true;
    updatePayload.complianceBlockedReason =
      `Quick Face Check (${triggerReason}) could not be verified after ${nextAttempts} attempts — queued for SeseHub human review.`;
    updatePayload.isPendingReview = true;
  }

  await driverRef.set(updatePayload, { merge: true });

  if (shouldEscalate) {
    await writeOperationalAuditLog({
      actorUid: "ai_risk_face_check",
      actorEmail: "ai_auto_verifier@sesetech.com",
      action: "face_check_escalated",
      targetCollection: "drivers",
      targetDocId: uid,
      reason: `Face check escalated after ${nextAttempts} attempts (${triggerReason}): ${result.note || "Mismatch/low confidence"}`,
    });

    try {
      const driverName = String(d.fullName ?? `${d.firstName ?? ""} ${d.lastName ?? ""}`).trim() || uid;
      await admin.messaging().send({
        topic: HUB_REVIEW_TOPIC,
        notification: {
          title: "Driver Face Check Flagged",
          body: `${driverName} failed Quick Face Check (${triggerReason}). New jobs paused pending review.`,
        },
        data: {
          type: "face_check_escalated",
          targetTab: "approvals",
          docId: uid,
        },
      });
    } catch (err) {
      console.warn(`[verifyDriverFaceCheck] Hub alert push failed (${uid}):`, err);
    }
  }

  return {
    passed: false,
    escalated: shouldEscalate,
    remainingRetries,
    message: shouldEscalate
      ? "We couldn't confirm your face after repeated attempts. New jobs and payouts are paused while SeseHub reviews your account."
      : result.note ||
        "Face not clearly matched. Move to good lighting, look straight at the camera, and try again.",
  };
});
