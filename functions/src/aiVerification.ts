import * as admin from "firebase-admin";
import * as crypto from "crypto";
import { onDocumentWritten } from "firebase-functions/v2/firestore";
import { hubAdminOnCall } from "./accountGuard";
import { writeOperationalAuditLog } from "./auditLogs";
import { maskFirst4Last4 } from "./email";
import { assertHubStaffOrAdmin } from "./verification";

const db = () => admin.firestore();

// =============================================================================
// TYPES & DEFAULTS
// =============================================================================

export type AiVerificationDecision = "AUTO_APPROVE" | "ESCALATE_TO_HUMAN";
export type SubmissionKind =
  | "initial_kyc"
  | "profile_update"
  | "document_renewal";

export interface AiVerificationConfig {
  autoApproveEnabled: boolean;
  confidenceThreshold: number; // default 0.90
  checkConfidenceThreshold: number; // default 0.85
  model: string; // default "gemini-2.5-flash"
  useVertexFallback: boolean;
}

export const DEFAULT_AI_VERIFICATION_CONFIG: AiVerificationConfig = {
  autoApproveEnabled: true,
  confidenceThreshold: 0.9,
  checkConfidenceThreshold: 0.85,
  model: "gemini-2.5-flash",
  useVertexFallback: true,
};

export interface AiCheckItem {
  passed: boolean;
  confidence: number;
  note: string;
}

export interface AiExpiryCheckItem {
  passed: boolean;
  confidence?: number;
  detectedExpiryDate?: string; // YYYY-MM-DD
  note: string;
}

export interface AiVerificationChecks {
  faceMatch: AiCheckItem;
  nameMatch: AiCheckItem;
  dobAndNinMatch: AiCheckItem;
  vehicleAndPlateMatch: AiCheckItem;
  documentLegibilityAndAuthenticity: AiCheckItem;
  notExpired: AiExpiryCheckItem;
}

export interface AiModelRawOutput {
  decision?: string;
  overallConfidence?: number;
  checks?: Partial<AiVerificationChecks>;
  humanReviewReasons?: unknown;
}

export interface AiReviewReport {
  status: "auto_approved" | "needs_human_review";
  decision: AiVerificationDecision;
  submissionKind: SubmissionKind;
  overallConfidence: number;
  checks: AiVerificationChecks;
  humanReviewReasons: string[];
  aiReviewSummary: string;
  model: string;
  submissionHash: string;
  analyzedAt?: FirebaseFirestore.FieldValue | FirebaseFirestore.Timestamp | string;
}

export interface DetectedSubmission {
  kind: SubmissionKind;
  collection: "users" | "drivers";
  uid: string;
  submissionHash: string;
  fields: Record<string, string>;
  imageEntries: Array<{ label: string; url: string; required: boolean }>;
  submittedExpiryDates: Array<{ label: string; isoDate: string }>;
  renewalKeys?: string[];
}

const VEHICLE_SLOT_LABELS: Record<string, string> = {
  vehicle_license: "Vehicle License",
  insurance: "Insurance",
  roadworthiness: "Roadworthiness",
  hackney_permit: "Hackney Permit",
};

// =============================================================================
// PURE HELPERS & HARD SAFETY GUARDRAILS (UNIT-TESTABLE)
// =============================================================================

function sha256Hex(input: string): string {
  return crypto.createHash("sha256").update(input, "utf8").digest("hex");
}

function isValidRawApiKey(val: unknown): val is string {
  return (
    typeof val === "string" &&
    val.trim().length >= 10 &&
    !val.includes("•")
  );
}

export function normalizeIsoDate(raw: unknown): string {
  const s = String(raw ?? "").trim();
  if (!s) return "";
  const isoMatch = s.match(/^(\d{4}-\d{2}-\d{2})/);
  if (isoMatch) return isoMatch[1];
  const parsed = new Date(s);
  if (Number.isNaN(parsed.getTime())) return "";
  return parsed.toISOString().slice(0, 10);
}

export function isDateExpiredOrToday(isoDate: string, todayIso: string): boolean {
  const norm = normalizeIsoDate(isoDate);
  if (!norm) return false;
  return norm <= todayIso;
}

function clampConfidence(v: unknown): number {
  const n = typeof v === "number" ? v : Number(v);
  if (!Number.isFinite(n)) return 0;
  return Math.max(0, Math.min(1, Number(n.toFixed(4))));
}

function normalizeCheckItem(raw: unknown): AiCheckItem {
  const obj = (raw && typeof raw === "object" ? raw : {}) as Record<string, unknown>;
  return {
    passed: obj.passed === true,
    confidence: clampConfidence(obj.confidence),
    note: String(obj.note ?? "").trim(),
  };
}

function normalizeExpiryCheckItem(raw: unknown): AiExpiryCheckItem {
  const obj = (raw && typeof raw === "object" ? raw : {}) as Record<string, unknown>;
  const detectedExpiryDate = normalizeIsoDate(obj.detectedExpiryDate);
  return {
    passed: obj.passed === true,
    confidence:
      obj.confidence !== undefined ? clampConfidence(obj.confidence) : undefined,
    ...(detectedExpiryDate ? { detectedExpiryDate } : {}),
    note: String(obj.note ?? "").trim(),
  };
}

/**
 * Detects whether a `users/{uid}` or `drivers/{uid}` document has an active
 * pending verification, staged profile update, or document renewal requiring
 * AI first-pass evaluation.
 */
export function detectPendingSubmission(
  collection: "users" | "drivers",
  uid: string,
  data: Record<string, unknown>,
  vehicleDocs: Array<Record<string, unknown>> = []
): DetectedSubmission | null {
  if (!data || typeof data !== "object") return null;

  const kyc =
    data.kycData && typeof data.kycData === "object"
      ? (data.kycData as Record<string, unknown>)
      : {};

  // 1. Staged Profile Update (already-approved account editing fields)
  const pendingUpdatesObj =
    data.pendingProfileUpdates && typeof data.pendingProfileUpdates === "object"
      ? (data.pendingProfileUpdates as Record<string, unknown>)
      : data.pendingProfileChanges && typeof data.pendingProfileChanges === "object"
        ? (data.pendingProfileChanges as Record<string, unknown>)
        : null;

  const hasPendingProfileUpdate =
    (data.isPendingProfileUpdate === true ||
      (data.hasPendingProfileUpdate === true &&
        String(data.pendingUpdateStatus ?? "pending_review").toLowerCase() ===
          "pending_review")) &&
    pendingUpdatesObj !== null &&
    Object.keys(pendingUpdatesObj).length > 0;

  // 2. Document Renewal (drivers/{uid})
  const pendingRenewalsMap =
    data.pendingDocumentRenewals && typeof data.pendingDocumentRenewals === "object"
      ? (data.pendingDocumentRenewals as Record<string, Record<string, unknown>>)
      : {};
  const pendingRenewalKeys = Object.entries(pendingRenewalsMap)
    .filter(
      ([, entry]) =>
        entry &&
        typeof entry === "object" &&
        String(entry.status ?? "pending_review").toLowerCase() === "pending_review"
    )
    .map(([k]) => k)
    .sort();

  const hasPendingDocRenewal =
    collection === "drivers" &&
    (pendingRenewalKeys.length > 0 ||
      String(data.documentRenewalStatus ?? "").toLowerCase() === "pending_review");

  // 3. Initial / Resubmitted KYC
  const verificationStatus = String(data.verificationStatus ?? "").toLowerCase();
  const customerStatus = String(data.customerVerificationStatus ?? "").toLowerCase();
  const profileStatus = String(data.profileStatus ?? "").toLowerCase();

  const hasInitialKycPending =
    verificationStatus === "pending_review" ||
    (collection === "users" && customerStatus === "pending_review") ||
    (collection === "drivers" && profileStatus === "pending_verification");

  let kind: SubmissionKind | null = null;
  if (hasInitialKycPending) {
    kind = "initial_kyc";
  } else if (hasPendingProfileUpdate) {
    kind = "profile_update";
  } else if (hasPendingDocRenewal) {
    kind = "document_renewal";
  }

  if (!kind) return null;

  const str = (v: unknown) => String(v ?? "").trim();

  const mergedFields: Record<string, string> = {
    firstName: str(
      pendingUpdatesObj?.firstName ?? data.firstName ?? kyc.firstName
    ),
    middleName: str(
      pendingUpdatesObj?.middleName ?? data.middleName ?? kyc.middleName
    ),
    lastName: str(
      pendingUpdatesObj?.lastName ?? data.lastName ?? kyc.lastName
    ),
    fullName: str(
      pendingUpdatesObj?.fullName ?? data.fullName ?? kyc.fullName
    ),
    dateOfBirth: str(
      pendingUpdatesObj?.dateOfBirth ?? data.dateOfBirth ?? kyc.dateOfBirth
    ),
    nationalIdentificationNumber: str(
      pendingUpdatesObj?.nationalIdentificationNumber ??
        pendingUpdatesObj?.nin ??
        data.nationalIdentificationNumber ??
        data.nin ??
        kyc.nin ??
        kyc.idNumber
    ),
    idType: str(data.idType ?? kyc.idType),
    plateNumber: str(
      pendingUpdatesObj?.plateNumber ??
        data.activeVehiclePlateNumber ??
        data.plateNumber
    ),
    vehicleType: str(
      pendingUpdatesObj?.vehicleType ??
        data.activeVehicleCategory ??
        data.vehicleType
    ),
    residentialAddress: str(
      pendingUpdatesObj?.residentialAddress ??
        data.residentialAddress ??
        kyc.residentialAddress
    ),
  };

  const imageEntries: Array<{ label: string; url: string; required: boolean }> = [];
  const pushImg = (label: string, url: unknown, required: boolean) => {
    const clean = str(url);
    if (clean) {
      imageEntries.push({ label, url: clean, required });
    } else if (required) {
      imageEntries.push({ label, url: "", required: true });
    }
  };

  const submittedExpiryDates: Array<{ label: string; isoDate: string }> = [];
  const pushExp = (label: string, rawDate: unknown) => {
    const norm = normalizeIsoDate(rawDate);
    if (norm) submittedExpiryDates.push({ label, isoDate: norm });
  };

  if (kind === "document_renewal") {
    for (const key of pendingRenewalKeys) {
      const entry = pendingRenewalsMap[key] ?? {};
      const slotLabel = str(entry.slotLabel) || key;
      pushImg(`Renewed ${slotLabel}`, entry.documentUrl, true);
      pushExp(`Renewed ${slotLabel}`, entry.proposedExpiresAt);
    }
    // Include driver's live selfie for identity continuity if present
    pushImg(
      "Driver Selfie",
      data.photoUrl ?? data.selfieUrl ?? kyc.selfieUrl,
      false
    );
  } else {
    const selfieUrl =
      pendingUpdatesObj?.photoUrl ??
      data.pendingPhotoUrl ??
      data.selfieUrl ??
      data.photoUrl ??
      kyc.selfieUrl;
    const idFrontUrl =
      pendingUpdatesObj?.idFrontUrl ??
      data.idFrontUrl ??
      data.idDocumentUrl ??
      kyc.idFrontUrl ??
      kyc.idDocumentUrl ??
      kyc.ninSlipUrl;
    const idBackUrl =
      pendingUpdatesObj?.idBackUrl ?? data.idBackUrl ?? kyc.idBackUrl;

    pushImg("Live Selfie / Profile Photo", selfieUrl, true);
    pushImg("Government ID / NIN / License Front", idFrontUrl, kind === "initial_kyc");
    pushImg("Government ID Back", idBackUrl, false);

    pushExp("ID / Driver License Expiry", data.idExpiryDate ?? data.licenseExpiry);
    pushExp("Driver Insurance Expiry", data.insuranceExpiry);
    pushExp("Driver Inspection Expiry", data.inspectionExpiry);

    if (collection === "drivers") {
      pushImg("Driver License", data.licenseRenewalUrl ?? data.driverLicenseUrl, false);
      for (const veh of vehicleDocs) {
        const plate = str(veh.plateNumber ?? veh.licensePlate);
        if (!mergedFields.plateNumber && plate) mergedFields.plateNumber = plate;
        const vType = str(veh.vehicleType ?? veh.category);
        if (!mergedFields.vehicleType && vType) mergedFields.vehicleType = vType;

        const vDocs =
          veh.documents && typeof veh.documents === "object"
            ? (veh.documents as Record<string, unknown>)
            : {};
        for (const [docLabel, docUrl] of Object.entries(vDocs)) {
          pushImg(`Vehicle ${docLabel}`, docUrl, false);
        }
        pushImg("Vehicle Photo", veh.vehiclePhotoUrl ?? veh.photoUrl, false);

        const vExpiries =
          veh.documentExpiries && typeof veh.documentExpiries === "object"
            ? (veh.documentExpiries as Record<string, unknown>)
            : {};
        for (const [expKey, expVal] of Object.entries(vExpiries)) {
          pushExp(`Vehicle ${VEHICLE_SLOT_LABELS[expKey] ?? expKey}`, expVal);
        }
      }
    }
  }

  const hashPayload = JSON.stringify({
    kind,
    collection,
    uid,
    fields: mergedFields,
    images: imageEntries.map((i) => [i.label, i.url]),
    expiries: submittedExpiryDates,
    renewalKeys: pendingRenewalKeys,
  });

  return {
    kind,
    collection,
    uid,
    submissionHash: sha256Hex(hashPayload),
    fields: mergedFields,
    imageEntries,
    submittedExpiryDates,
    renewalKeys: pendingRenewalKeys,
  };
}

/**
 * HARD SAFETY GUARDRAILS IN TYPESCRIPT CODE (NEVER TRUST MODEL OUTPUT BLINDLY).
 *
 * Strictly enforces "Approve-or-Escalate, NEVER Auto-Reject":
 * - Any uncertainty, missing/unreadable image, low confidence, disabled kill-switch,
 *   failed check, or expired document forces `ESCALATE_TO_HUMAN`.
 * - Can NEVER return a reject/decline decision.
 */
export function enforceAiVerificationGuardrails(params: {
  config: AiVerificationConfig;
  submissionKind: SubmissionKind;
  isDriver: boolean;
  modelOutput: AiModelRawOutput | null;
  missingOrUnreadableImages: string[];
  submittedExpiryDates: Array<{ label: string; isoDate: string }>;
  todayIso: string;
  submissionHash: string;
  modelError?: string;
}): AiReviewReport {
  const {
    config,
    submissionKind,
    isDriver,
    modelOutput,
    missingOrUnreadableImages,
    submittedExpiryDates,
    todayIso,
    submissionHash,
    modelError,
  } = params;

  const reasons: string[] = [];

  if (!config.autoApproveEnabled) {
    reasons.push("AI Auto-Approval is currently disabled in SeSe Hub settings.");
  }

  if (modelError) {
    reasons.push(`AI verification service unavailable: ${modelError}`);
  }

  for (const missing of missingOrUnreadableImages) {
    reasons.push(`Required image missing or unreadable: ${missing}`);
  }

  for (const exp of submittedExpiryDates) {
    if (isDateExpiredOrToday(exp.isoDate, todayIso)) {
      reasons.push(
        `Submitted document '${exp.label}' is expired or expires today (${exp.isoDate}).`
      );
    }
  }

  const rawChecks = modelOutput?.checks ?? {};
  const checks: AiVerificationChecks = {
    faceMatch: normalizeCheckItem(rawChecks.faceMatch),
    nameMatch: normalizeCheckItem(rawChecks.nameMatch),
    dobAndNinMatch: normalizeCheckItem(rawChecks.dobAndNinMatch),
    vehicleAndPlateMatch: normalizeCheckItem(rawChecks.vehicleAndPlateMatch),
    documentLegibilityAndAuthenticity: normalizeCheckItem(
      rawChecks.documentLegibilityAndAuthenticity
    ),
    notExpired: normalizeExpiryCheckItem(rawChecks.notExpired),
  };

  const overallConfidence = clampConfidence(modelOutput?.overallConfidence);
  const rawDecision = String(modelOutput?.decision ?? "").trim().toUpperCase();

  if (Array.isArray(modelOutput?.humanReviewReasons)) {
    for (const r of modelOutput.humanReviewReasons) {
      const clean = String(r ?? "").trim();
      if (clean && !reasons.includes(clean)) reasons.push(clean);
    }
  }

  if (!modelOutput) {
    if (reasons.length === 0) {
      reasons.push("AI model did not return a structured evaluation.");
    }
  } else {
    if (rawDecision !== "AUTO_APPROVE") {
      if (reasons.length === 0) {
        reasons.push("AI flagged submission for human review.");
      }
    }

    const minOverall = Math.max(0.8, Math.min(0.99, config.confidenceThreshold || 0.9));
    const minCheck = Math.max(0.75, Math.min(0.99, config.checkConfidenceThreshold || 0.85));

    if (overallConfidence < minOverall) {
      reasons.push(
        `Overall AI confidence (${Math.round(overallConfidence * 100)}%) is below required threshold (${Math.round(minOverall * 100)}%).`
      );
    }

    // Determine which checks are mandatory for this submission type
    const requiredCheckKeys: Array<keyof Omit<AiVerificationChecks, "notExpired">> =
      submissionKind === "document_renewal"
        ? ["documentLegibilityAndAuthenticity"]
        : isDriver
          ? [
              "faceMatch",
              "nameMatch",
              "dobAndNinMatch",
              "vehicleAndPlateMatch",
              "documentLegibilityAndAuthenticity",
            ]
          : [
              "faceMatch",
              "nameMatch",
              "dobAndNinMatch",
              "documentLegibilityAndAuthenticity",
            ];

    for (const key of requiredCheckKeys) {
      const item = checks[key];
      if (!item.passed) {
        reasons.push(
          item.note
            ? `${key}: ${item.note}`
            : `Check '${key}' did not pass AI verification.`
        );
      } else if (item.confidence < minCheck) {
        reasons.push(
          `Check '${key}' confidence (${Math.round(item.confidence * 100)}%) is below ${Math.round(minCheck * 100)}%.`
        );
      }
    }

    // Expiry check is always mandatory when documents are inspected
    if (!checks.notExpired.passed) {
      reasons.push(
        checks.notExpired.note
          ? `Expiry check: ${checks.notExpired.note}`
          : "Document expiry check failed or date is unclear."
      );
    }
    if (
      checks.notExpired.detectedExpiryDate &&
      isDateExpiredOrToday(checks.notExpired.detectedExpiryDate, todayIso)
    ) {
      reasons.push(
        `Detected document expiry date (${checks.notExpired.detectedExpiryDate}) is expired or today.`
      );
    }
  }

  const dedupedReasons = Array.from(new Set(reasons.filter(Boolean)));
  const canAutoApprove = dedupedReasons.length === 0;
  const decision: AiVerificationDecision = canAutoApprove
    ? "AUTO_APPROVE"
    : "ESCALATE_TO_HUMAN";

  const aiReviewSummary = canAutoApprove
    ? `AI Auto-Approved (${Math.round(overallConfidence * 100)}% confidence): All identity and document checks passed.`
    : `Flagged for Human Review: ${dedupedReasons.join(" | ")}`;

  return {
    status: canAutoApprove ? "auto_approved" : "needs_human_review",
    decision,
    submissionKind,
    overallConfidence,
    checks,
    humanReviewReasons: dedupedReasons,
    aiReviewSummary,
    model: config.model,
    submissionHash,
  };
}

// =============================================================================
// CONFIG & SECRET ACCESSORS
// =============================================================================

export async function getAiVerificationConfig(): Promise<AiVerificationConfig> {
  try {
    const snap = await db().doc("system_config/ai_verification").get();
    if (snap.exists && snap.data()) {
      const d = snap.data()!;
      return {
        autoApproveEnabled:
          typeof d.autoApproveEnabled === "boolean"
            ? d.autoApproveEnabled
            : DEFAULT_AI_VERIFICATION_CONFIG.autoApproveEnabled,
        confidenceThreshold:
          typeof d.confidenceThreshold === "number" &&
          Number.isFinite(d.confidenceThreshold)
            ? Math.max(0.8, Math.min(0.99, d.confidenceThreshold))
            : DEFAULT_AI_VERIFICATION_CONFIG.confidenceThreshold,
        checkConfidenceThreshold:
          typeof d.checkConfidenceThreshold === "number" &&
          Number.isFinite(d.checkConfidenceThreshold)
            ? Math.max(0.75, Math.min(0.99, d.checkConfidenceThreshold))
            : DEFAULT_AI_VERIFICATION_CONFIG.checkConfidenceThreshold,
        model:
          typeof d.model === "string" && d.model.trim()
            ? d.model.trim()
            : DEFAULT_AI_VERIFICATION_CONFIG.model,
        useVertexFallback:
          typeof d.useVertexFallback === "boolean"
            ? d.useVertexFallback
            : DEFAULT_AI_VERIFICATION_CONFIG.useVertexFallback,
      };
    }
  } catch (err) {
    console.warn("getAiVerificationConfig fallback to defaults:", err);
  }
  return { ...DEFAULT_AI_VERIFICATION_CONFIG };
}

async function getGeminiApiKey(): Promise<string> {
  try {
    const snap = await db().doc("secure_secrets/ai_verification_config").get();
    if (snap.exists) {
      const raw = snap.data()?.geminiApiKey;
      if (isValidRawApiKey(raw)) return raw.trim();
    }
  } catch (err) {
    console.warn("getGeminiApiKey secret read failed:", err);
  }
  const envKey = process.env.GEMINI_API_KEY ?? process.env.GOOGLE_GENAI_API_KEY ?? "";
  return isValidRawApiKey(envKey) ? envKey.trim() : "";
}

// =============================================================================
// HUB ADMIN CALLABLES (MASKED SECRET VAULT + KILL-SWITCH)
// =============================================================================

export const getAiVerificationConfigStatus = hubAdminOnCall(async (request) => {
  await assertHubStaffOrAdmin(request.auth);
  const [config, secretSnap] = await Promise.all([
    getAiVerificationConfig(),
    db().doc("secure_secrets/ai_verification_config").get(),
  ]);

  const secretData = secretSnap.exists ? secretSnap.data() ?? {} : {};
  const rawKey = String(secretData.geminiApiKey ?? "").trim();
  const configured = isValidRawApiKey(rawKey);
  const keyPreview = configured
    ? maskFirst4Last4(rawKey)
    : String(secretData.geminiApiKeyMasked ?? "");

  return {
    configured,
    keyPreview,
    config,
  };
});

export interface SaveAiVerificationConfigData {
  autoApproveEnabled?: boolean;
  confidenceThreshold?: number;
  checkConfidenceThreshold?: number;
  model?: string;
  useVertexFallback?: boolean;
  geminiApiKey?: string;
  clearApiKey?: boolean;
}

export const saveAiVerificationConfig =
  hubAdminOnCall<SaveAiVerificationConfigData>(async (request) => {
    await assertHubStaffOrAdmin(request.auth);

    const actorUid = request.auth?.uid ?? "";
    const actorEmail = String(request.auth?.token.email ?? "").trim();
    const data = request.data ?? {};
    const now = admin.firestore.FieldValue.serverTimestamp();

    const current = await getAiVerificationConfig();
    const allowedModels = new Set(["gemini-2.5-flash", "gemini-2.5-pro"]);
    const nextModel =
      typeof data.model === "string" && allowedModels.has(data.model.trim())
        ? data.model.trim()
        : current.model;

    const nextConfig: AiVerificationConfig = {
      autoApproveEnabled:
        typeof data.autoApproveEnabled === "boolean"
          ? data.autoApproveEnabled
          : current.autoApproveEnabled,
      confidenceThreshold:
        typeof data.confidenceThreshold === "number" &&
        Number.isFinite(data.confidenceThreshold)
          ? Math.max(0.8, Math.min(0.99, Number(data.confidenceThreshold.toFixed(2))))
          : current.confidenceThreshold,
      checkConfidenceThreshold:
        typeof data.checkConfidenceThreshold === "number" &&
        Number.isFinite(data.checkConfidenceThreshold)
          ? Math.max(
              0.75,
              Math.min(0.99, Number(data.checkConfidenceThreshold.toFixed(2)))
            )
          : current.checkConfidenceThreshold,
      model: nextModel,
      useVertexFallback:
        typeof data.useVertexFallback === "boolean"
          ? data.useVertexFallback
          : current.useVertexFallback,
    };

    await db()
      .doc("system_config/ai_verification")
      .set(
        {
          ...nextConfig,
          updatedAt: now,
          updatedBy: actorEmail || actorUid,
        },
        { merge: true }
      );

    let keyPreview: string | undefined;
    let configured: boolean | undefined;

    if (data.clearApiKey === true) {
      await db()
        .doc("secure_secrets/ai_verification_config")
        .set(
          {
            geminiApiKey: admin.firestore.FieldValue.delete(),
            geminiApiKeyMasked: "",
            configured: false,
            updatedAt: now,
            updatedBy: actorEmail || actorUid,
          },
          { merge: true }
        );
      keyPreview = "";
      configured = false;
    } else if (isValidRawApiKey(data.geminiApiKey)) {
      const cleanKey = data.geminiApiKey.trim();
      const masked = maskFirst4Last4(cleanKey);
      await db()
        .doc("secure_secrets/ai_verification_config")
        .set(
          {
            geminiApiKey: cleanKey,
            geminiApiKeyMasked: masked,
            configured: true,
            updatedAt: now,
            updatedBy: actorEmail || actorUid,
          },
          { merge: true }
        );
      keyPreview = masked;
      configured = true;
    }

    await writeOperationalAuditLog({
      actorUid,
      actorEmail,
      action: "ai_verification_config_updated",
      targetCollection: "system_config",
      targetDocId: "ai_verification",
      reason: `autoApproveEnabled=${nextConfig.autoApproveEnabled}, threshold=${Math.round(nextConfig.confidenceThreshold * 100)}%, model=${nextConfig.model}`,
    });

    return {
      success: true,
      config: nextConfig,
      ...(configured !== undefined ? { configured, keyPreview } : {}),
    };
  });

// =============================================================================
// IMAGE FETCHING + GEMINI MULTIMODAL EVALUATION
// =============================================================================

interface FetchedImage {
  label: string;
  mimeType: string;
  base64Data: string;
}

const MAX_IMAGE_BYTES = 6 * 1024 * 1024;

async function fetchImageAsBase64(url: string): Promise<{
  mimeType: string;
  base64Data: string;
} | null> {
  if (!url) return null;

  // Support gs:// paths via Firebase Admin Storage
  if (url.startsWith("gs://")) {
    const withoutScheme = url.slice(5);
    const slashIdx = withoutScheme.indexOf("/");
    if (slashIdx <= 0) return null;
    const bucketName = withoutScheme.slice(0, slashIdx);
    const filePath = withoutScheme.slice(slashIdx + 1);
    const [buf] = await admin.storage().bucket(bucketName).file(filePath).download();
    if (!buf || buf.length === 0 || buf.length > MAX_IMAGE_BYTES) return null;
    const mimeType = filePath.toLowerCase().endsWith(".png")
      ? "image/png"
      : filePath.toLowerCase().endsWith(".webp")
        ? "image/webp"
        : "image/jpeg";
    return { mimeType, base64Data: buf.toString("base64") };
  }

  // HTTPS fetch (works for Firebase Storage download URLs with tokens)
  if (!url.startsWith("https://") && !url.startsWith("http://")) return null;
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 12000);
  try {
    const res = await fetch(url, { signal: controller.signal });
    if (!res.ok) return null;
    const arrayBuf = await res.arrayBuffer();
    if (arrayBuf.byteLength === 0 || arrayBuf.byteLength > MAX_IMAGE_BYTES) {
      return null;
    }
    const contentType = (res.headers.get("content-type") || "image/jpeg")
      .split(";")[0]
      .trim()
      .toLowerCase();
    const mimeType = contentType.startsWith("image/")
      ? contentType
      : "image/jpeg";
    return {
      mimeType,
      base64Data: Buffer.from(arrayBuf).toString("base64"),
    };
  } catch {
    return null;
  } finally {
    clearTimeout(timeout);
  }
}

async function callGeminiMultimodal(params: {
  config: AiVerificationConfig;
  submission: DetectedSubmission;
  images: FetchedImage[];
  todayIso: string;
}): Promise<AiModelRawOutput> {
  const { config, submission, images, todayIso } = params;

  const systemPrompt = [
    "You are SeSe Technology Ltd's automated first-pass KYC & vehicle document verification engine.",
    "STRICT RULE: You may ONLY output decision 'AUTO_APPROVE' or 'ESCALATE_TO_HUMAN'. You are strictly forbidden from rejecting any user.",
    "Only output 'AUTO_APPROVE' if EVERY relevant check is 100% clear, authentic, sharp, uncropped, non-expired (expiry > today), and matches the typed profile fields with >= 0.90 overall confidence.",
    "If ANY detail is blurry, cropped, mismatched (even minor spelling differences), missing, suspicious, or expired, output 'ESCALATE_TO_HUMAN' and list concrete, helpful humanReviewReasons.",
    `Today's UTC date is ${todayIso}.`,
    "Return ONLY valid JSON matching this exact schema:",
    JSON.stringify({
      decision: "AUTO_APPROVE | ESCALATE_TO_HUMAN",
      overallConfidence: 0.95,
      checks: {
        faceMatch: { passed: true, confidence: 0.95, note: "" },
        nameMatch: { passed: true, confidence: 0.95, note: "" },
        dobAndNinMatch: { passed: true, confidence: 0.95, note: "" },
        vehicleAndPlateMatch: { passed: true, confidence: 0.95, note: "" },
        documentLegibilityAndAuthenticity: { passed: true, confidence: 0.95, note: "" },
        notExpired: { passed: true, detectedExpiryDate: "YYYY-MM-DD", note: "" },
      },
      humanReviewReasons: [],
    }),
  ].join("\n");

  const userSummary = JSON.stringify(
    {
      submissionKind: submission.kind,
      accountType: submission.collection === "drivers" ? "driver" : "customer",
      todayUtcDate: todayIso,
      submittedFields: submission.fields,
      submittedExpiryDates: submission.submittedExpiryDates,
      attachedImages: images.map((i) => i.label),
    },
    null,
    2
  );

  const parts: Array<Record<string, unknown>> = [
    { text: `${systemPrompt}\n\nSubmitted Profile & Document Data:\n${userSummary}` },
  ];
  for (const img of images) {
    parts.push({ text: `Image Label: ${img.label}` });
    parts.push({
      inlineData: {
        mimeType: img.mimeType,
        data: img.base64Data,
      },
    });
  }

  const requestBody = {
    contents: [{ role: "user", parts }],
    generationConfig: {
      temperature: 0.1,
      responseMimeType: "application/json",
    },
  };

  const apiKey = await getGeminiApiKey();
  let endpoint = "";
  const headers: Record<string, string> = {
    "Content-Type": "application/json",
  };

  if (apiKey) {
    endpoint = `https://generativelanguage.googleapis.com/v1beta/models/${encodeURIComponent(config.model)}:generateContent?key=${encodeURIComponent(apiKey)}`;
  } else if (config.useVertexFallback) {
    const projectId =
      process.env.GCLOUD_PROJECT ||
      process.env.GCP_PROJECT ||
      admin.app().options.projectId ||
      "sese-ride";
    const credential = admin.app().options.credential;
    const tokenRes = credential ? await credential.getAccessToken() : null;
    if (!tokenRes?.access_token) {
      throw new Error(
        "No Gemini API key configured and Vertex AI service account token unavailable."
      );
    }
    headers["Authorization"] = `Bearer ${tokenRes.access_token}`;
    endpoint = `https://us-central1-aiplatform.googleapis.com/v1/projects/${encodeURIComponent(projectId)}/locations/us-central1/publishers/google/models/${encodeURIComponent(config.model)}:generateContent`;
  } else {
    throw new Error("Gemini API key not configured in SeSe Hub.");
  }

  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 30000);
  try {
    const res = await fetch(endpoint, {
      method: "POST",
      headers,
      body: JSON.stringify(requestBody),
      signal: controller.signal,
    });
    if (!res.ok) {
      const errText = await res.text().catch(() => "");
      throw new Error(`Gemini HTTP ${res.status}: ${errText.slice(0, 180)}`);
    }
    const json = (await res.json()) as {
      candidates?: Array<{
        content?: { parts?: Array<{ text?: string }> };
      }>;
    };
    const rawText = json.candidates?.[0]?.content?.parts?.[0]?.text ?? "";
    if (!rawText.trim()) {
      throw new Error("Gemini returned empty response text.");
    }
    const cleaned = rawText
      .trim()
      .replace(/^```json\s*/i, "")
      .replace(/^```\s*/i, "")
      .replace(/\s*```$/i, "");
    return JSON.parse(cleaned) as AiModelRawOutput;
  } finally {
    clearTimeout(timeout);
  }
}

// =============================================================================
// DECISION EXECUTION (AUTO-APPROVE OR ESCALATE — NEVER AUTO-REJECT)
// =============================================================================

async function notifyApprovedUser(params: {
  collection: "users" | "drivers";
  uid: string;
  submissionKind: SubmissionKind;
}): Promise<void> {
  const { collection, uid, submissionKind } = params;
  const title =
    submissionKind === "profile_update"
      ? "Profile Update Approved ✅"
      : submissionKind === "document_renewal"
        ? "Document Renewal Verified ✅"
        : "Verification Approved ✅";
  const body =
    submissionKind === "profile_update"
      ? "Your profile changes have been verified and applied to your account."
      : submissionKind === "document_renewal"
        ? "Your renewed document has been verified. Your account is active and ready."
        : "Verification Approved! Your account is active and ready.";

  const topic = collection === "drivers" ? `driver_${uid}` : `user_${uid}`;
  await Promise.allSettled([
    admin.messaging().send({
      topic,
      notification: { title, body },
      data: {
        type: "ai_verification_approved",
        submissionKind,
        uid,
      },
    }),
    db()
      .collection("users")
      .doc(uid)
      .collection("notifications")
      .add({
        title,
        body,
        type: "ai_verification_approved",
        submissionKind,
        read: false,
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
      }),
  ]);
}

async function applyAutoApproval(params: {
  submission: DetectedSubmission;
  afterData: Record<string, unknown>;
  report: AiReviewReport;
}): Promise<void> {
  const { submission, afterData, report } = params;
  const { collection, uid, kind, submissionHash } = submission;
  const now = admin.firestore.FieldValue.serverTimestamp();
  const storedReport: AiReviewReport = { ...report, analyzedAt: now };

  const userRef = db().collection("users").doc(uid);
  const driverRef = db().collection("drivers").doc(uid);
  const primaryRef = collection === "drivers" ? driverRef : userRef;

  if (kind === "initial_kyc") {
    if (collection === "users") {
      const pendingPhoto = String(afterData.pendingPhotoUrl ?? "").trim();
      const payload: Record<string, unknown> = {
        customerVerificationStatus: "verified",
        verificationStatus: "approved",
        isPendingReview: false,
        isProfileVerified: true,
        isVerifiedCustomer: true,
        complianceBlocked: false,
        complianceBlockedReason: "",
        rejectionReason: "",
        kycRejectionReason: "",
        verifiedBy: "ai_auto_verifier",
        reviewedBy: "ai_auto_verifier",
        reviewedAt: now,
        verificationReviewedAt: now,
        aiReviewReport: storedReport,
        aiReviewSummary: report.aiReviewSummary,
        aiCheckSubmissionHash: submissionHash,
        aiCheckedAt: now,
        updatedAt: now,
      };
      if (pendingPhoto) {
        payload.photoUrl = pendingPhoto;
        payload.pendingPhotoUrl = admin.firestore.FieldValue.delete();
        payload.photoVerificationStatus = "approved";
        payload.isPendingPhotoReview = false;
        payload.lastPhotoApprovedAt = now;
      }
      await userRef.set(payload, { merge: true });
    } else {
      const pendingPhoto = String(afterData.pendingPhotoUrl ?? "").trim();
      const payload: Record<string, unknown> = {
        verificationStatus: "approved",
        profileStatus: "approved",
        isPendingReview: false,
        isProfileVerified: true,
        isVehicleVerified: true,
        canGoOnline: true,
        isActive: true,
        complianceBlocked: false,
        complianceBlockedReason: "",
        rejectionReason: "",
        profileRejectionReason: "",
        verifiedBy: "ai_auto_verifier",
        reviewedBy: "ai_auto_verifier",
        reviewedAt: now,
        profileApprovedAt: now,
        aiReviewReport: storedReport,
        aiReviewSummary: report.aiReviewSummary,
        aiCheckSubmissionHash: submissionHash,
        aiCheckedAt: now,
        updatedAt: now,
      };
      if (pendingPhoto) {
        payload.photoUrl = pendingPhoto;
        payload.selfieUrl = pendingPhoto;
        payload.pendingPhotoUrl = admin.firestore.FieldValue.delete();
        payload.photoVerificationStatus = "approved";
        payload.isPendingPhotoReview = false;
        payload.lastPhotoApprovedAt = now;
      }
      await driverRef.set(payload, { merge: true });
    }

    // Set Auth custom claim isVerified: true
    try {
      const userRecord = await admin.auth().getUser(uid);
      await admin.auth().setCustomUserClaims(uid, {
        ...(userRecord.customClaims || {}),
        isVerified: true,
      });
    } catch (err) {
      console.warn(`AI auto-approve custom claim warning (${uid}):`, err);
    }
  } else if (kind === "profile_update") {
    const pendingObj =
      afterData.pendingProfileUpdates &&
      typeof afterData.pendingProfileUpdates === "object"
        ? (afterData.pendingProfileUpdates as Record<string, unknown>)
        : afterData.pendingProfileChanges &&
            typeof afterData.pendingProfileChanges === "object"
          ? (afterData.pendingProfileChanges as Record<string, unknown>)
          : {};

    const liveUpdate: Record<string, unknown> = {
      ...pendingObj,
      ...(pendingObj.phoneNumber
        ? { phoneNumberE164: pendingObj.phoneNumber }
        : {}),
      pendingProfileUpdates: admin.firestore.FieldValue.delete(),
      pendingProfileChanges: admin.firestore.FieldValue.delete(),
      isPendingProfileUpdate: false,
      hasPendingProfileUpdate: false,
      pendingUpdateStatus: "approved",
      profileUpdateRejectionReason: "",
      verifiedBy: "ai_auto_verifier",
      reviewedBy: "ai_auto_verifier",
      reviewedAt: now,
      aiReviewReport: storedReport,
      aiReviewSummary: report.aiReviewSummary,
      aiCheckSubmissionHash: submissionHash,
      aiCheckedAt: now,
      updatedAt: now,
    };

    const [uSnap, dSnap] = await Promise.all([userRef.get(), driverRef.get()]);
    const batch = db().batch();
    if (uSnap.exists) batch.set(userRef, liveUpdate, { merge: true });
    if (dSnap.exists) batch.set(driverRef, liveUpdate, { merge: true });
    await batch.commit();
  } else if (kind === "document_renewal") {
    const pendingMap =
      afterData.pendingDocumentRenewals &&
      typeof afterData.pendingDocumentRenewals === "object"
        ? (afterData.pendingDocumentRenewals as Record<string, Record<string, unknown>>)
        : {};

    const driverUpdate: Record<string, unknown> = {
      documentRenewalStatus: "verified",
      isVehicleVerified: true,
      canGoOnline: true,
      compliancePaused: false,
      gracePeriodExpiresAt: null,
      graceDayUsedForCurrentExpiry: false,
      verifiedBy: "ai_auto_verifier",
      reviewedBy: "ai_auto_verifier",
      reviewedAt: now,
      aiReviewReport: storedReport,
      aiReviewSummary: report.aiReviewSummary,
      aiCheckSubmissionHash: submissionHash,
      aiCheckedAt: now,
      updatedAt: now,
    };

    for (const renewalKey of submission.renewalKeys ?? []) {
      const entry = pendingMap[renewalKey];
      if (!entry || typeof entry !== "object") continue;
      const source = String(entry.source ?? "driver");
      const docKey = String(entry.docKey ?? renewalKey);
      const documentUrl = String(entry.documentUrl ?? "");
      const expIso = String(entry.proposedExpiresAt ?? "");

      if (source === "vehicle") {
        const vehicleId = String(entry.vehicleId ?? "").trim();
        if (vehicleId) {
          const vehSlotLabel = VEHICLE_SLOT_LABELS[docKey] ?? docKey;
          await driverRef
            .collection("vehicles")
            .doc(vehicleId)
            .set(
              {
                documents: { [vehSlotLabel]: documentUrl },
                documentExpiries: { [docKey]: expIso },
                updatedAt: now,
              },
              { merge: true }
            );
        }
      } else {
        if (docKey === "driver_inspection") {
          driverUpdate.inspectionExpiry = expIso;
          driverUpdate.inspectionRenewalUrl = documentUrl;
        } else if (docKey === "driver_insurance") {
          driverUpdate.insuranceExpiry = expIso;
          driverUpdate.insuranceRenewalUrl = documentUrl;
        } else if (docKey === "driver_license") {
          driverUpdate.licenseExpiry = expIso;
          driverUpdate.licenseRenewalUrl = documentUrl;
        } else {
          driverUpdate.idExpiryDate = expIso;
          driverUpdate.idFrontUrl = documentUrl;
        }
      }
      driverUpdate[`pendingDocumentRenewals.${renewalKey}`] =
        admin.firestore.FieldValue.delete();
    }

    await primaryRef.set(driverUpdate, { merge: true });
  }

  await writeOperationalAuditLog({
    actorUid: "ai_auto_verifier",
    actorEmail: "ai_auto_verifier@sesetech.com",
    action: "ai_auto_approved",
    targetCollection: collection,
    targetDocId: uid,
    reason: `${kind} auto-approved (${Math.round(report.overallConfidence * 100)}% confidence, model=${report.model})`,
  });

  await notifyApprovedUser({ collection, uid, submissionKind: kind });
}

async function applyHumanEscalation(params: {
  submission: DetectedSubmission;
  report: AiReviewReport;
}): Promise<void> {
  const { submission, report } = params;
  const { collection, uid, submissionHash } = submission;
  const now = admin.firestore.FieldValue.serverTimestamp();
  const storedReport: AiReviewReport = { ...report, analyzedAt: now };

  // NEVER auto-reject: keep status in pending_review and attach structured AI findings
  await db()
    .collection(collection)
    .doc(uid)
    .set(
      {
        aiReviewReport: storedReport,
        aiReviewSummary: report.aiReviewSummary,
        aiCheckSubmissionHash: submissionHash,
        aiCheckedAt: now,
      },
      { merge: true }
    );
}

// =============================================================================
// SHARED ORCHESTRATOR + FIRESTORE TRIGGERS
// =============================================================================

async function handleVerificationWrite(
  collection: "users" | "drivers",
  uid: string,
  afterData: Record<string, unknown> | undefined
): Promise<void> {
  if (!afterData) return;

  // Fetch vehicle docs if driver so plate/vehicle checks have full context
  let vehicleDocs: Array<Record<string, unknown>> = [];
  if (collection === "drivers") {
    try {
      const vSnap = await db()
        .collection("drivers")
        .doc(uid)
        .collection("vehicles")
        .limit(5)
        .get();
      vehicleDocs = vSnap.docs.map((d) => ({ id: d.id, ...d.data() }));
    } catch {
      vehicleDocs = [];
    }
  }

  const submission = detectPendingSubmission(
    collection,
    uid,
    afterData,
    vehicleDocs
  );
  if (!submission) return;

  // Idempotency / infinite-loop guard: run once per distinct submission hash
  if (String(afterData.aiCheckSubmissionHash ?? "") === submission.submissionHash) {
    return;
  }

  const config = await getAiVerificationConfig();
  const todayIso = new Date().toISOString().slice(0, 10);

  // If AI Auto-Approval kill-switch is OFF, record escalation immediately without wasting AI quota
  if (!config.autoApproveEnabled) {
    const report = enforceAiVerificationGuardrails({
      config,
      submissionKind: submission.kind,
      isDriver: collection === "drivers",
      modelOutput: null,
      missingOrUnreadableImages: [],
      submittedExpiryDates: submission.submittedExpiryDates,
      todayIso,
      submissionHash: submission.submissionHash,
    });
    await applyHumanEscalation({ submission, report });
    return;
  }

  // Download submitted images (max 8)
  const fetchedImages: FetchedImage[] = [];
  const missingOrUnreadableImages: string[] = [];

  for (const item of submission.imageEntries.slice(0, 8)) {
    if (!item.url) {
      if (item.required) missingOrUnreadableImages.push(item.label);
      continue;
    }
    const fetched = await fetchImageAsBase64(item.url);
    if (!fetched) {
      if (item.required) missingOrUnreadableImages.push(item.label);
    } else {
      fetchedImages.push({
        label: item.label,
        mimeType: fetched.mimeType,
        base64Data: fetched.base64Data,
      });
    }
  }

  let modelOutput: AiModelRawOutput | null = null;
  let modelError: string | undefined;

  if (missingOrUnreadableImages.length === 0 && fetchedImages.length > 0) {
    try {
      modelOutput = await callGeminiMultimodal({
        config,
        submission,
        images: fetchedImages,
        todayIso,
      });
    } catch (err) {
      modelError = err instanceof Error ? err.message : String(err);
      console.warn(
        `AI verification call failed for ${collection}/${uid}; escalating to human:`,
        modelError
      );
    }
  } else if (fetchedImages.length === 0) {
    missingOrUnreadableImages.push("At least one readable identity/document image");
  }

  const report = enforceAiVerificationGuardrails({
    config,
    submissionKind: submission.kind,
    isDriver: collection === "drivers",
    modelOutput,
    missingOrUnreadableImages,
    submittedExpiryDates: submission.submittedExpiryDates,
    todayIso,
    submissionHash: submission.submissionHash,
    modelError,
  });

  if (report.decision === "AUTO_APPROVE") {
    await applyAutoApproval({ submission, afterData, report });
  } else {
    await applyHumanEscalation({ submission, report });
  }
}

export const onVerificationSubmittedRunAiCheck = onDocumentWritten(
  {
    document: "drivers/{uid}",
    region: "us-central1",
    memory: "512MiB",
    timeoutSeconds: 60,
  },
  async (event) => {
    const uid = event.params.uid;
    const afterData = event.data?.after.data() as
      | Record<string, unknown>
      | undefined;
    await handleVerificationWrite("drivers", uid, afterData);
  }
);

export const onCustomerVerificationSubmittedRunAiCheck = onDocumentWritten(
  {
    document: "users/{uid}",
    region: "us-central1",
    memory: "512MiB",
    timeoutSeconds: 60,
  },
  async (event) => {
    const uid = event.params.uid;
    const afterData = event.data?.after.data() as
      | Record<string, unknown>
      | undefined;
    await handleVerificationWrite("users", uid, afterData);
  }
);
