import * as admin from "firebase-admin";
import * as crypto from "crypto";
import { onDocumentWritten } from "firebase-functions/v2/firestore";
import { HttpsError } from "firebase-functions/v2/https";
import { hubAdminOnCall } from "./accountGuard";
import { writeOperationalAuditLog } from "./auditLogs";
import { maskFirst4Last4 } from "./email";
import { isPlatformOwnerEmail } from "./hubBootstrap";
import { assertHubStaffOrAdmin } from "./verification";
import { computeAiEscalationGraceTransition } from "./driverOnboardingGrace";
import {
  DEFAULT_DRIVER_ONBOARDING_CONFIG,
  DriverOnboardingConfig,
  getDriverOnboardingConfig,
  isDriversLicenseIdType,
} from "./driverOnboardingConfig";
import { hashIdentifier, normalizeIdentifier } from "./uniqueIdentifiers";

const db = () => admin.firestore();

// =============================================================================
// TYPES & DEFAULTS
// =============================================================================

export type AiVerificationDecision =
  | "AUTO_APPROVE"
  | "ESCALATE_TO_HUMAN"
  | "REJECTED";
export type AiVerificationReasonCode =
  | "approved"
  | "manual_review"
  | "plate_mismatch"
  | "identity_mismatch"
  | "selfie_mismatch"
  | "unreadable_image"
  | "duplicate_identifier"
  | "vehicle_category_mismatch";
export type SubmissionKind =
  | "initial_kyc"
  | "profile_update"
  | "document_renewal"
  | "vehicle_registration";

export interface AiVerificationConfig {
  autoApproveEnabled: boolean;
  confidenceThreshold: number; // default 0.90
  checkConfidenceThreshold: number; // default 0.85
  model: string; // default "gemini-3.5-flash-lite"
  useVertexFallback: boolean;
}

export const DEFAULT_AI_VERIFICATION_CONFIG: AiVerificationConfig = {
  autoApproveEnabled: true,
  confidenceThreshold: 0.9,
  checkConfidenceThreshold: 0.85,
  model: "gemini-2.5-flash-lite",
  useVertexFallback: true,
};

export const DEFAULT_KYC_SYSTEM_PROMPT = [
  "You are SeSe Technology Ltd's automated first-pass KYC & vehicle document verification engine.",
  "STRICT RULE: You may ONLY output decision 'AUTO_APPROVE' or 'ESCALATE_TO_HUMAN'. You are strictly forbidden from rejecting or blocking any user.",
  "Verify: (1) Image clarity and readability of all uploaded documents/photos; (2) Driver First Name, Last Name, and Date of Birth matching across profile and submitted ID/NIN/documents; (3) Manually entered Vehicle Plate Number matching the front and back vehicle/plate photos; (4) Consistency against any existing driver record already on file.",
  "Only output 'AUTO_APPROVE' if EVERY relevant check is 100% clear, authentic, sharp, uncropped, non-expired (expiry > today, or no printed expiry such as Nigerian NIN slips), and matches the typed profile fields and existing record with >= 0.90 overall confidence.",
  "If ANY detail is blurry, glare-obscured, cropped, mismatched (even minor spelling differences), missing, suspicious, or expired, output 'ESCALATE_TO_HUMAN' and list concrete, helpful humanReviewReasons.",
].join("\n");

export const DEFAULT_SUPPORT_SYSTEM_PROMPT = [
  "You are the SeSe AI Support Assistant for SeSe Ride (Nigeria ride-hailing, package delivery, and dispatch platform).",
  "Respond politely, concisely (1-4 short sentences), and in plain helpful language matching the user's language.",
  "STRICT GROUNDING RULES:",
  "1. Rely ONLY on the live platform rules and user/trip context provided below.",
  "2. Never invent fares, top-up limits, fees, or policies that contradict live hub settings.",
  "3. Distinguish Customer Mode (direct trip payment: cash or Paystack online) from Driver Mode (non-withdrawable Sese Credits used for commission settlement).",
  "4. If the user asks to speak with a human agent or reports an accident, injury, theft/fraud, safety incident, suspended account, or unresolved payment/refund dispute, set needsHuman: true and explain you are connecting them to a human SeSe support agent.",
].join("\n");

export interface UnifiedAiSettings {
  useSharedApiKey: boolean;
  supportAiEnabled: boolean;
  supportModelId: string;
  supportSystemPrompt: string;
  kycAiEnabled: boolean;
  kycModelId: string;
  kycSystemPrompt: string;
  confidenceThreshold: number;
  checkConfidenceThreshold: number;
  useVertexFallback: boolean;
}

export const DEFAULT_UNIFIED_AI_SETTINGS: UnifiedAiSettings = {
  useSharedApiKey: true,
  supportAiEnabled: true,
  supportModelId: "gemini-2.5-flash-lite",
  supportSystemPrompt: DEFAULT_SUPPORT_SYSTEM_PROMPT,
  kycAiEnabled: true,
  kycModelId: "gemini-2.5-flash-lite",
  kycSystemPrompt: DEFAULT_KYC_SYSTEM_PROMPT,
  confidenceThreshold: 0.9,
  checkConfidenceThreshold: 0.85,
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

export interface AiExtractedFields {
  firstName?: string;
  lastName?: string;
  dateOfBirth?: string;
  idNumber?: string;
  plateNumber?: string;
  detectedVehicleCategory?: string;
  imageQuality?: "clear" | "blurry" | "glare" | "cropped" | "unreadable";
}

export interface AiModelRawOutput {
  decision?: string;
  overallConfidence?: number;
  mismatchSeverity?: "none" | "borderline" | "clear_mismatch";
  extractedFields?: AiExtractedFields;
  checks?: Partial<AiVerificationChecks>;
  humanReviewReasons?: unknown;
}

export interface AiReviewReport {
  status: "auto_approved" | "needs_human_review" | "rejected";
  decision: AiVerificationDecision;
  reasonCode?: AiVerificationReasonCode;
  rejectionReason?: string;
  extractedFields?: AiExtractedFields;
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
  vehicleId?: string;
  submissionHash: string;
  fields: Record<string, string>;
  imageEntries: Array<{ label: string; url: string; required: boolean }>;
  submittedExpiryDates: Array<{ label: string; isoDate: string }>;
  hasVehicleEvidence?: boolean;
  hasSelfieImage?: boolean;
  renewalKeys?: string[];
}

const VEHICLE_SLOT_LABELS: Record<string, string> = {
  vehicle_license: "Vehicle License",
  insurance: "Insurance",
  insurance_certificate: "Insurance Certificate",
  roadworthiness: "Roadworthiness",
  hackney_permit: "Hackney Permit",
  purchase_receipt: "Purchase Receipt",
  government_id: "Government ID",
  inspection_side_view: "Side View Photo",
  inspection_rear_plate: "Rear Plate Photo",
  inspection_front_plate: "Front Plate Photo",
  inspection_front: "Front Plate Photo",
  inspection_rear: "Rear Plate Photo",
  inspection_side_profile: "Side Profile Photo",
  inspection_driver_side: "Driver Side Photo",
  inspection_passenger_side: "Passenger Side Photo",
  inspection_interior: "Interior Photo",
};

export function normalizeAlnumUpper(raw: unknown): string {
  return String(raw ?? "")
    .trim()
    .toUpperCase()
    .replace(/[^A-Z0-9]/g, "");
}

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
  vehicleDocs: Array<Record<string, unknown>> = [],
  onboardingConfig: DriverOnboardingConfig = DEFAULT_DRIVER_ONBOARDING_CONFIG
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

  // 3. Initial / Resubmitted KYC (exclude escalated, unverified_grace, and rejected states so AI does not loop)
  const verificationStatus = String(data.verificationStatus ?? "").toLowerCase();
  const customerStatus = String(data.customerVerificationStatus ?? "").toLowerCase();
  const profileStatus = String(data.profileStatus ?? "").toLowerCase();

  const isAlreadyHumanEscalated =
    verificationStatus === "pending_human_review" ||
    verificationStatus === "human_review_pending" ||
    verificationStatus === "under_review_grace" ||
    verificationStatus === "unverified_grace" ||
    verificationStatus === "rejected_awaiting_approval" ||
    customerStatus === "pending_human_review" ||
    profileStatus === "pending_human_review";

  const hasInitialKycPending =
    !isAlreadyHumanEscalated &&
    (verificationStatus === "pending_review" ||
      (collection === "users" && customerStatus === "pending_review") ||
      (collection === "drivers" &&
        (profileStatus === "pending_verification" ||
          (verificationStatus === "pending" &&
            Boolean(data.idFrontUrl || data.selfieUrl || data.kycData)))));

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
    driversLicenseNumber: str(
      pendingUpdatesObj?.driversLicenseNumber ??
        data.driversLicenseNumber ??
        data.licenseNo ??
        data.licenseNumber
    ),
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
    ...(Number(data.aiAttemptCount ?? 0) > 0
      ? { priorAiAttemptCount: String(data.aiAttemptCount) }
      : {}),
    ...(str(data.rejectionReason)
      ? { priorHumanRejectionReason: str(data.rejectionReason) }
      : {}),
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

    // Driver Profile personal verification checks the front ID photo against
    // First Name, Last Name, and Date of Birth; selfie is verified when
    // present rather than blocking front-ID-only submissions.
    pushImg("Live Selfie / Profile Photo", selfieUrl, collection === "users");
    pushImg("Government ID / NIN / License Front", idFrontUrl, kind === "initial_kyc");
    pushImg(
      "Government ID Back",
      idBackUrl,
      collection === "drivers" &&
        kind === "initial_kyc" &&
        onboardingConfig.requireIdBackPhoto
    );

    pushExp(
      "ID / Driver License Expiry",
      data.idExpiryDate ?? kyc.idExpiryDate ?? data.licenseExpiry
    );
    pushExp("Driver Insurance Expiry", data.insuranceExpiry);
    pushExp("Driver Inspection Expiry", data.inspectionExpiry);

    if (collection === "drivers") {
      const licenseFrontUrl =
        pendingUpdatesObj?.driversLicenseFrontUrl ??
        data.driversLicenseFrontUrl ??
        data.driverLicenseFrontUrl ??
        data.licenseRenewalUrl ??
        data.driverLicenseUrl;
      const licenseBackUrl =
        pendingUpdatesObj?.driversLicenseBackUrl ??
        data.driversLicenseBackUrl ??
        data.driverLicenseBackUrl;
      const requireSeparateLicense =
        onboardingConfig.requireSeparateDriverLicense &&
        !isDriversLicenseIdType(mergedFields.idType);
      const hasLicenseInput =
        requireSeparateLicense &&
        Boolean(
          mergedFields.driversLicenseNumber ||
            str(licenseFrontUrl) ||
            str(licenseBackUrl) ||
            kind === "initial_kyc"
        );
      pushImg("Driver's License Front", licenseFrontUrl, hasLicenseInput);
      pushImg("Driver's License Back", licenseBackUrl, hasLicenseInput);
      if (vehicleDocs.length > 0 || str(data.vehicleFrontPhotoUrl) || str(data.vehicleBackPhotoUrl)) {
        pushImg("Vehicle Front / Plate Photo", data.vehicleFrontPhotoUrl, false);
        pushImg("Vehicle Back / Plate Photo", data.vehicleBackPhotoUrl, false);
      }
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
        const frontUrl = str(veh.frontPhotoUrl ?? veh.vehicleFrontPhotoUrl);
        if (frontUrl && !imageEntries.some((e) => e.url === frontUrl)) {
          pushImg("Vehicle Front / Plate Photo", frontUrl, false);
        }
        const backUrl = str(veh.backPhotoUrl ?? veh.vehicleBackPhotoUrl);
        if (backUrl && !imageEntries.some((e) => e.url === backUrl)) {
          pushImg("Vehicle Back / Plate Photo", backUrl, false);
        }
        const vehPhoto = str(veh.vehiclePhotoUrl ?? veh.photoUrl);
        if (vehPhoto && !imageEntries.some((e) => e.url === vehPhoto)) {
          pushImg("Vehicle Photo", vehPhoto, false);
        }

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

  const hasVehicleEvidence =
    collection === "drivers" &&
    (vehicleDocs.length > 0 ||
      Boolean(str(data.vehicleFrontPhotoUrl)) ||
      Boolean(str(data.vehicleBackPhotoUrl)));
  const hasSelfieImage = imageEntries.some(
    (e) => e.label === "Live Selfie / Profile Photo" && Boolean(e.url)
  );

  return {
    kind,
    collection,
    uid,
    submissionHash: sha256Hex(hashPayload),
    fields: mergedFields,
    imageEntries,
    submittedExpiryDates,
    hasVehicleEvidence,
    hasSelfieImage,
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
  hasVehicleEvidence?: boolean;
  hasSelfieImage?: boolean;
  skipExpiryWhenNoneSubmitted?: boolean;
  submittedFields?: Record<string, string>;
  vehicleCategory?: string;
  duplicateIdentifierMessage?: string;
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
    hasVehicleEvidence = true,
    hasSelfieImage = true,
    skipExpiryWhenNoneSubmitted = false,
    submittedFields = {},
    vehicleCategory = "",
    duplicateIdentifierMessage,
    modelOutput,
    missingOrUnreadableImages,
    submittedExpiryDates,
    todayIso,
    submissionHash,
    modelError,
  } = params;

  const isBicycle = vehicleCategory.trim().toLowerCase() === "bicycle";
  const reasons: string[] = [];

  if (duplicateIdentifierMessage && duplicateIdentifierMessage.trim()) {
    const msg = duplicateIdentifierMessage.trim();
    const emptyChecks: AiVerificationChecks = {
      faceMatch: normalizeCheckItem(modelOutput?.checks?.faceMatch),
      nameMatch: normalizeCheckItem(modelOutput?.checks?.nameMatch),
      dobAndNinMatch: normalizeCheckItem(modelOutput?.checks?.dobAndNinMatch),
      vehicleAndPlateMatch: normalizeCheckItem(modelOutput?.checks?.vehicleAndPlateMatch),
      documentLegibilityAndAuthenticity: normalizeCheckItem(
        modelOutput?.checks?.documentLegibilityAndAuthenticity
      ),
      notExpired: normalizeExpiryCheckItem(modelOutput?.checks?.notExpired),
    };
    return {
      status: "rejected",
      decision: "REJECTED",
      reasonCode: "duplicate_identifier",
      rejectionReason: msg,
      submissionKind,
      overallConfidence: 0,
      checks: emptyChecks,
      humanReviewReasons: [msg],
      aiReviewSummary: `Rejected: ${msg}`,
      model: config.model,
      submissionHash,
    };
  }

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
    const identityBase: Array<keyof Omit<AiVerificationChecks, "notExpired">> =
      hasSelfieImage
        ? ["faceMatch", "nameMatch", "dobAndNinMatch", "documentLegibilityAndAuthenticity"]
        : ["nameMatch", "dobAndNinMatch", "documentLegibilityAndAuthenticity"];

    const requiredCheckKeys: Array<keyof Omit<AiVerificationChecks, "notExpired">> =
      submissionKind === "vehicle_registration"
        ? ["vehicleAndPlateMatch", "documentLegibilityAndAuthenticity"]
        : submissionKind === "document_renewal"
          ? ["documentLegibilityAndAuthenticity"]
          : isDriver && hasVehicleEvidence
            ? [...identityBase, "vehicleAndPlateMatch"]
            : identityBase;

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

    // Expiry check is mandatory unless this is a plate-photo-only vehicle
    // registration with no expiring documents required or submitted.
    const skipExpiryCheck =
      skipExpiryWhenNoneSubmitted &&
      submissionKind === "vehicle_registration" &&
      submittedExpiryDates.length === 0;
    if (!skipExpiryCheck && !checks.notExpired.passed) {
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

  // Deterministic server-side normalized comparisons on extracted OCR fields
  const extracted = modelOutput?.extractedFields;
  const mismatchSeverity = String(modelOutput?.mismatchSeverity ?? "none")
    .trim()
    .toLowerCase();
  const imageQuality = String(extracted?.imageQuality ?? "clear")
    .trim()
    .toLowerCase();
  let deterministicRejectCode: AiVerificationReasonCode | null = null;
  let deterministicRejectMsg = "";

  if (
    imageQuality === "blurry" ||
    imageQuality === "glare" ||
    imageQuality === "cropped" ||
    imageQuality === "unreadable"
  ) {
    const msg =
      "Photo is blurry, cropped, or unreadable — please retake in good light.";
    reasons.push(msg);
    deterministicRejectCode = "unreadable_image";
    deterministicRejectMsg = msg;
  }

  if (submissionKind === "vehicle_registration" && !isBicycle) {
    const typedPlate = normalizeAlnumUpper(submittedFields.licensePlate);
    const ocrPlate = normalizeAlnumUpper(extracted?.plateNumber);
    if (typedPlate && ocrPlate && typedPlate !== ocrPlate) {
      const msg = "Plate number on photo does not match entered plate.";
      reasons.push(msg);
      deterministicRejectCode = "plate_mismatch";
      deterministicRejectMsg = msg;
    }
  }

  if (submissionKind === "initial_kyc") {
    const typedId = normalizeAlnumUpper(
      submittedFields.nationalIdentificationNumber || submittedFields.idNumber
    );
    const ocrId = normalizeAlnumUpper(extracted?.idNumber);
    if (typedId && ocrId && typedId !== ocrId) {
      const msg = "Name, date of birth, or ID number does not match your ID.";
      reasons.push(msg);
      if (mismatchSeverity === "clear_mismatch" || !checks.dobAndNinMatch.passed) {
        deterministicRejectCode = "identity_mismatch";
        deterministicRejectMsg = msg;
      }
    }
    const typedDob = normalizeIsoDate(submittedFields.dateOfBirth);
    const ocrDob = normalizeIsoDate(extracted?.dateOfBirth);
    if (typedDob && ocrDob && typedDob !== ocrDob) {
      const msg = "Name, date of birth, or ID number does not match your ID.";
      reasons.push(msg);
      if (mismatchSeverity === "clear_mismatch" || !checks.dobAndNinMatch.passed) {
        deterministicRejectCode = "identity_mismatch";
        deterministicRejectMsg = msg;
      }
    }
  }

  // Classify unambiguous clear mismatches (only when explicitly flagged as
  // clear_mismatch by the model with a failed check, or deterministic proof above).
  if (!deterministicRejectCode && mismatchSeverity === "clear_mismatch" && config.autoApproveEnabled) {
    if (submissionKind === "vehicle_registration") {
      if (!checks.documentLegibilityAndAuthenticity.passed) {
        deterministicRejectCode = "unreadable_image";
        deterministicRejectMsg =
          "Photo is blurry, cropped, or unreadable — please retake in good light.";
      } else if (!checks.vehicleAndPlateMatch.passed) {
        deterministicRejectCode = isBicycle
          ? "vehicle_category_mismatch"
          : "plate_mismatch";
        deterministicRejectMsg = isBicycle
          ? "Uploaded vehicle photo does not match the selected vehicle category."
          : "Plate number on photo does not match entered plate.";
      }
    } else if (submissionKind === "initial_kyc") {
      if (!checks.documentLegibilityAndAuthenticity.passed) {
        deterministicRejectCode = "unreadable_image";
        deterministicRejectMsg =
          "Photo is blurry, cropped, or unreadable — please retake in good light.";
      } else if (hasSelfieImage && !checks.faceMatch.passed) {
        deterministicRejectCode = "selfie_mismatch";
        deterministicRejectMsg = "Selfie does not match ID photo.";
      } else if (!checks.nameMatch.passed || !checks.dobAndNinMatch.passed) {
        deterministicRejectCode = "identity_mismatch";
        deterministicRejectMsg =
          "Name, date of birth, or ID number does not match your ID.";
      }
    }
  }

  const dedupedReasons = Array.from(new Set(reasons.filter(Boolean)));
  const canAutoApprove = dedupedReasons.length === 0;
  const shouldReject =
    !canAutoApprove &&
    config.autoApproveEnabled &&
    !modelError &&
    deterministicRejectCode !== null;

  const decision: AiVerificationDecision = canAutoApprove
    ? "AUTO_APPROVE"
    : shouldReject
      ? "REJECTED"
      : "ESCALATE_TO_HUMAN";
  const reasonCode: AiVerificationReasonCode = canAutoApprove
    ? "approved"
    : shouldReject
      ? deterministicRejectCode!
      : "manual_review";
  const rejectionReason = shouldReject ? deterministicRejectMsg : undefined;

  const aiReviewSummary = canAutoApprove
    ? `AI Auto-Approved (${Math.round(overallConfidence * 100)}% confidence): All identity and document checks passed.`
    : shouldReject
      ? `Rejected (${reasonCode}): ${deterministicRejectMsg}`
      : `Flagged for Human Review: ${dedupedReasons.join(" | ")}`;

  return {
    status: canAutoApprove
      ? "auto_approved"
      : shouldReject
        ? "rejected"
        : "needs_human_review",
    decision,
    reasonCode,
    ...(rejectionReason ? { rejectionReason } : {}),
    ...(extracted ? { extractedFields: extracted } : {}),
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
// UNIFIED HUB AI CONTROL CENTER CONFIG & SECRET ACCESSORS
// =============================================================================

const ALLOWED_AI_MODELS = new Set([
  "gemini-3.5-flash-lite",
  "gemini-4-hydrogen",
  "gemini-2.5-flash-lite",
  "gemini-2.5-flash",
  "gemini-2.5-pro",
]);

export async function assertSuperAdmin(
  auth: { uid: string; token?: Record<string, any> } | undefined | null
): Promise<void> {
  if (!auth?.uid) {
    throw new HttpsError(
      "permission-denied",
      "Only Super Admins can access AI Control Center settings."
    );
  }
  const tok = (auth.token ?? {}) as Record<string, unknown>;
  const email = String(tok.email ?? "").trim().toLowerCase();
  const firebaseInfo = (tok.firebase ?? {}) as Record<string, any>;
  const isGoogle = firebaseInfo.sign_in_provider === "google.com";
  const emailVerified = tok.email_verified === true || isGoogle;

  if (
    emailVerified &&
    (isPlatformOwnerEmail(email) ||
      (process.env.OWNER_EMAIL &&
        email === process.env.OWNER_EMAIL.trim().toLowerCase()))
  ) {
    return;
  }

  const role = String(tok.role ?? tok.adminRole ?? "").toUpperCase();
  if (
    tok.superAdmin === true ||
    tok.isSuperAdmin === true ||
    role === "SUPER_ADMIN" ||
    role === "ROLE_SUPER_ADMIN" ||
    role === "SUPER"
  ) {
    return;
  }

  if (email && emailVerified) {
    try {
      const snap = await db().collection("hub_staff").doc(email).get();
      const s = snap.exists ? snap.data() : undefined;
      const staffRole = String(s?.role ?? "").trim().toLowerCase();
      const staffStatus = String(s?.status ?? "active").trim().toLowerCase();
      if (
        snap.exists &&
        s?.active === true &&
        staffStatus !== "revoked" &&
        staffStatus !== "suspended" &&
        staffStatus !== "inactive" &&
        (staffRole === "super" || staffRole === "owner" || staffRole === "super_admin")
      ) {
        return;
      }
    } catch {
      // fall through
    }
  }

  throw new HttpsError(
    "permission-denied",
    "Restricted to Super Admins only."
  );
}

export async function getUnifiedAiSettings(): Promise<UnifiedAiSettings> {
  try {
    const [settingsSnap, legacySnap] = await Promise.all([
      db().doc("system_config/ai_settings").get(),
      db().doc("system_config/ai_verification").get(),
    ]);
    const s = (settingsSnap.exists ? settingsSnap.data() : {}) as Record<string, unknown>;
    const leg = (legacySnap.exists ? legacySnap.data() : {}) as Record<string, unknown>;

    const resolveModel = (raw: unknown, fb: string): string => {
      const m = typeof raw === "string" ? raw.trim() : "";
      return m && ALLOWED_AI_MODELS.has(m) ? m : fb;
    };

    const rawKycPrompt =
      typeof s.kycSystemPrompt === "string" && s.kycSystemPrompt.trim()
        ? s.kycSystemPrompt.trim()
        : DEFAULT_KYC_SYSTEM_PROMPT;
    const rawSupportPrompt =
      typeof s.supportSystemPrompt === "string" && s.supportSystemPrompt.trim()
        ? s.supportSystemPrompt.trim()
        : DEFAULT_SUPPORT_SYSTEM_PROMPT;

    const kycEnabled =
      typeof s.kycAiEnabled === "boolean"
        ? s.kycAiEnabled
        : typeof leg.autoApproveEnabled === "boolean"
          ? leg.autoApproveEnabled
          : DEFAULT_UNIFIED_AI_SETTINGS.kycAiEnabled;

    return {
      useSharedApiKey:
        typeof s.useSharedApiKey === "boolean"
          ? s.useSharedApiKey
          : DEFAULT_UNIFIED_AI_SETTINGS.useSharedApiKey,
      supportAiEnabled:
        typeof s.supportAiEnabled === "boolean"
          ? s.supportAiEnabled
          : DEFAULT_UNIFIED_AI_SETTINGS.supportAiEnabled,
      supportModelId: resolveModel(
        s.supportModelId,
        DEFAULT_UNIFIED_AI_SETTINGS.supportModelId
      ),
      supportSystemPrompt: rawSupportPrompt,
      kycAiEnabled: kycEnabled,
      kycModelId: resolveModel(
        s.kycModelId ?? leg.model,
        DEFAULT_UNIFIED_AI_SETTINGS.kycModelId
      ),
      kycSystemPrompt: rawKycPrompt,
      confidenceThreshold:
        typeof s.confidenceThreshold === "number" &&
        Number.isFinite(s.confidenceThreshold)
          ? Math.max(0.8, Math.min(0.99, s.confidenceThreshold))
          : typeof leg.confidenceThreshold === "number" &&
              Number.isFinite(leg.confidenceThreshold)
            ? Math.max(0.8, Math.min(0.99, leg.confidenceThreshold))
            : DEFAULT_UNIFIED_AI_SETTINGS.confidenceThreshold,
      checkConfidenceThreshold:
        typeof s.checkConfidenceThreshold === "number" &&
        Number.isFinite(s.checkConfidenceThreshold)
          ? Math.max(0.75, Math.min(0.99, s.checkConfidenceThreshold))
          : typeof leg.checkConfidenceThreshold === "number" &&
              Number.isFinite(leg.checkConfidenceThreshold)
            ? Math.max(0.75, Math.min(0.99, leg.checkConfidenceThreshold))
            : DEFAULT_UNIFIED_AI_SETTINGS.checkConfidenceThreshold,
      useVertexFallback:
        typeof s.useVertexFallback === "boolean"
          ? s.useVertexFallback
          : typeof leg.useVertexFallback === "boolean"
            ? leg.useVertexFallback
            : DEFAULT_UNIFIED_AI_SETTINGS.useVertexFallback,
    };
  } catch (err) {
    console.warn("getUnifiedAiSettings fallback to defaults:", err);
    return { ...DEFAULT_UNIFIED_AI_SETTINGS };
  }
}

export async function getAiVerificationConfig(): Promise<AiVerificationConfig> {
  const unified = await getUnifiedAiSettings();
  return {
    autoApproveEnabled: unified.kycAiEnabled,
    confidenceThreshold: unified.confidenceThreshold,
    checkConfidenceThreshold: unified.checkConfidenceThreshold,
    model: unified.kycModelId,
    useVertexFallback: unified.useVertexFallback,
  };
}

/**
 * Resolves the Gemini API key dynamically from `system_config/ai_settings`:
 * - If `useSharedApiKey` is true -> uses `sharedGeminiApiKey`.
 * - If `useSharedApiKey` is false -> uses `supportGeminiApiKey` or `kycGeminiApiKey`.
 * - Falls back to legacy `secure_secrets/ai_verification_config` (KYC) or `process.env.GEMINI_API_KEY`
 *   ONLY if the Hub config key is completely blank.
 */
export async function resolveGeminiApiKeyForService(
  service: "kyc" | "support"
): Promise<string> {
  try {
    const snap = await db().doc("system_config/ai_settings").get();
    if (snap.exists) {
      const d = snap.data() ?? {};
      const useShared = d.useSharedApiKey !== false;
      const candidate = useShared
        ? d.sharedGeminiApiKey
        : service === "support"
          ? d.supportGeminiApiKey
          : d.kycGeminiApiKey;
      if (isValidRawApiKey(candidate)) {
        return candidate.trim();
      }
    }
  } catch (err) {
    console.warn(`resolveGeminiApiKeyForService(${service}) ai_settings read failed:`, err);
  }

  if (service === "kyc") {
    try {
      const legacySecret = await db().doc("secure_secrets/ai_verification_config").get();
      const raw = legacySecret.data()?.geminiApiKey;
      if (isValidRawApiKey(raw)) return raw.trim();
    } catch (err) {
      console.warn("legacy secure_secrets/ai_verification_config read failed:", err);
    }
  }

  const envKey = process.env.GEMINI_API_KEY ?? process.env.GOOGLE_GENAI_API_KEY ?? "";
  return isValidRawApiKey(envKey) ? envKey.trim() : "";
}

// =============================================================================
// HUB ADMIN CALLABLES (AI CONTROL CENTER + MASKED KEY PREVIEWS)
// =============================================================================

export const getAiControlCenterConfig = hubAdminOnCall(async (request) => {
  await assertSuperAdmin(request.auth);
  const [settings, settingsSnap, legacySecretSnap] = await Promise.all([
    getUnifiedAiSettings(),
    db().doc("system_config/ai_settings").get(),
    db().doc("secure_secrets/ai_verification_config").get(),
  ]);

  const rawDoc = (settingsSnap.exists ? settingsSnap.data() : {}) as Record<string, unknown>;
  const legacyRaw = String(legacySecretSnap.data()?.geminiApiKey ?? "").trim();

  const previewOf = (fieldName: string, maskedFieldName: string, fallbackKey = "") => {
    const raw = String(rawDoc[fieldName] ?? "").trim() || fallbackKey;
    const configured = isValidRawApiKey(raw);
    const preview = configured
      ? maskFirst4Last4(raw)
      : String(rawDoc[maskedFieldName] ?? "").trim();
    return { configured, preview };
  };

  const shared = previewOf("sharedGeminiApiKey", "sharedGeminiApiKeyMasked", legacyRaw);
  const support = previewOf("supportGeminiApiKey", "supportGeminiApiKeyMasked");
  const kyc = previewOf("kycGeminiApiKey", "kycGeminiApiKeyMasked", legacyRaw);

  return {
    settings,
    keys: {
      sharedConfigured: shared.configured,
      sharedKeyPreview: shared.preview,
      supportConfigured: support.configured,
      supportKeyPreview: support.preview,
      kycConfigured: kyc.configured,
      kycKeyPreview: kyc.preview,
    },
  };
});

export interface SaveAiControlCenterConfigData {
  useSharedApiKey?: boolean;
  sharedGeminiApiKey?: string;
  clearSharedApiKey?: boolean;
  supportAiEnabled?: boolean;
  supportModelId?: string;
  supportSystemPrompt?: string;
  supportGeminiApiKey?: string;
  clearSupportApiKey?: boolean;
  kycAiEnabled?: boolean;
  kycModelId?: string;
  kycSystemPrompt?: string;
  kycGeminiApiKey?: string;
  clearKycApiKey?: boolean;
  confidenceThreshold?: number;
  checkConfidenceThreshold?: number;
  useVertexFallback?: boolean;
}

export const saveAiControlCenterConfig =
  hubAdminOnCall<SaveAiControlCenterConfigData>(async (request) => {
    await assertSuperAdmin(request.auth);

    const actorUid = request.auth?.uid ?? "";
    const actorEmail = String(request.auth?.token.email ?? "").trim();
    const data = request.data ?? {};
    const now = admin.firestore.FieldValue.serverTimestamp();
    const current = await getUnifiedAiSettings();

    const pickModel = (raw: unknown, fb: string): string => {
      const m = typeof raw === "string" ? raw.trim() : "";
      return m && ALLOWED_AI_MODELS.has(m) ? m : fb;
    };

    const nextSettings: UnifiedAiSettings = {
      useSharedApiKey:
        typeof data.useSharedApiKey === "boolean"
          ? data.useSharedApiKey
          : current.useSharedApiKey,
      supportAiEnabled:
        typeof data.supportAiEnabled === "boolean"
          ? data.supportAiEnabled
          : current.supportAiEnabled,
      supportModelId: pickModel(data.supportModelId, current.supportModelId),
      supportSystemPrompt:
        typeof data.supportSystemPrompt === "string" && data.supportSystemPrompt.trim()
          ? data.supportSystemPrompt.trim()
          : current.supportSystemPrompt,
      kycAiEnabled:
        typeof data.kycAiEnabled === "boolean"
          ? data.kycAiEnabled
          : current.kycAiEnabled,
      kycModelId: pickModel(data.kycModelId, current.kycModelId),
      kycSystemPrompt:
        typeof data.kycSystemPrompt === "string" && data.kycSystemPrompt.trim()
          ? data.kycSystemPrompt.trim()
          : current.kycSystemPrompt,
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
      useVertexFallback:
        typeof data.useVertexFallback === "boolean"
          ? data.useVertexFallback
          : current.useVertexFallback,
    };

    const settingsWrite: Record<string, unknown> = {
      ...nextSettings,
      updatedAt: now,
      updatedBy: actorEmail || actorUid,
    };

    const applyKeyWrite = (
      rawKey: unknown,
      clearFlag: unknown,
      field: string,
      maskedField: string,
      configuredField: string
    ) => {
      if (clearFlag === true) {
        settingsWrite[field] = admin.firestore.FieldValue.delete();
        settingsWrite[maskedField] = "";
        settingsWrite[configuredField] = false;
      } else if (isValidRawApiKey(rawKey)) {
        const clean = rawKey.trim();
        settingsWrite[field] = clean;
        settingsWrite[maskedField] = maskFirst4Last4(clean);
        settingsWrite[configuredField] = true;
      }
    };

    applyKeyWrite(
      data.sharedGeminiApiKey,
      data.clearSharedApiKey,
      "sharedGeminiApiKey",
      "sharedGeminiApiKeyMasked",
      "sharedKeyConfigured"
    );
    applyKeyWrite(
      data.supportGeminiApiKey,
      data.clearSupportApiKey,
      "supportGeminiApiKey",
      "supportGeminiApiKeyMasked",
      "supportKeyConfigured"
    );
    applyKeyWrite(
      data.kycGeminiApiKey,
      data.clearKycApiKey,
      "kycGeminiApiKey",
      "kycGeminiApiKeyMasked",
      "kycKeyConfigured"
    );

    await Promise.all([
      db().doc("system_config/ai_settings").set(settingsWrite, { merge: true }),
      db()
        .doc("system_config/ai_verification")
        .set(
          {
            autoApproveEnabled: nextSettings.kycAiEnabled,
            confidenceThreshold: nextSettings.confidenceThreshold,
            checkConfidenceThreshold: nextSettings.checkConfidenceThreshold,
            model: nextSettings.kycModelId,
            useVertexFallback: nextSettings.useVertexFallback,
            updatedAt: now,
            updatedBy: actorEmail || actorUid,
          },
          { merge: true }
        ),
    ]);

    await writeOperationalAuditLog({
      actorUid,
      actorEmail,
      action: "ai_control_center_config_updated",
      targetCollection: "system_config",
      targetDocId: "ai_settings",
      reason: `sharedKey=${nextSettings.useSharedApiKey}, supportAi=${nextSettings.supportAiEnabled}(${nextSettings.supportModelId}), kycAi=${nextSettings.kycAiEnabled}(${nextSettings.kycModelId})`,
    });

    const latestSnap = await db().doc("system_config/ai_settings").get();
    const latestData = (latestSnap.exists ? latestSnap.data() : {}) as Record<string, unknown>;
    return {
      success: true,
      settings: nextSettings,
      keys: {
        sharedConfigured: isValidRawApiKey(latestData.sharedGeminiApiKey),
        sharedKeyPreview: isValidRawApiKey(latestData.sharedGeminiApiKey)
          ? maskFirst4Last4(String(latestData.sharedGeminiApiKey))
          : "",
        supportConfigured: isValidRawApiKey(latestData.supportGeminiApiKey),
        supportKeyPreview: isValidRawApiKey(latestData.supportGeminiApiKey)
          ? maskFirst4Last4(String(latestData.supportGeminiApiKey))
          : "",
        kycConfigured: isValidRawApiKey(latestData.kycGeminiApiKey),
        kycKeyPreview: isValidRawApiKey(latestData.kycGeminiApiKey)
          ? maskFirst4Last4(String(latestData.kycGeminiApiKey))
          : "",
      },
    };
  });

export const getAiVerificationConfigStatus = hubAdminOnCall(async (request) => {
  await assertHubStaffOrAdmin(request.auth);
  const [config, settingsSnap, legacySecretSnap] = await Promise.all([
    getAiVerificationConfig(),
    db().doc("system_config/ai_settings").get(),
    db().doc("secure_secrets/ai_verification_config").get(),
  ]);

  const settingsData = (settingsSnap.exists ? settingsSnap.data() : {}) as Record<string, unknown>;
  const useShared = settingsData.useSharedApiKey !== false;
  const hubKycRaw = String(
    useShared ? settingsData.sharedGeminiApiKey ?? "" : settingsData.kycGeminiApiKey ?? ""
  ).trim();
  const legacyRaw = String(legacySecretSnap.data()?.geminiApiKey ?? "").trim();
  const effectiveRaw = hubKycRaw || legacyRaw;
  const configured = isValidRawApiKey(effectiveRaw);
  const keyPreview = configured
    ? maskFirst4Last4(effectiveRaw)
    : String(legacySecretSnap.data()?.geminiApiKeyMasked ?? "");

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
    const nextModel =
      typeof data.model === "string" && ALLOWED_AI_MODELS.has(data.model.trim())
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

    await Promise.all([
      db()
        .doc("system_config/ai_verification")
        .set(
          {
            ...nextConfig,
            updatedAt: now,
            updatedBy: actorEmail || actorUid,
          },
          { merge: true }
        ),
      db()
        .doc("system_config/ai_settings")
        .set(
          {
            kycAiEnabled: nextConfig.autoApproveEnabled,
            kycModelId: nextConfig.model,
            confidenceThreshold: nextConfig.confidenceThreshold,
            checkConfidenceThreshold: nextConfig.checkConfidenceThreshold,
            useVertexFallback: nextConfig.useVertexFallback,
            updatedAt: now,
            updatedBy: actorEmail || actorUid,
          },
          { merge: true }
        ),
    ]);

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

async function downloadStorageObjectViaAdmin(
  bucketName: string,
  filePath: string
): Promise<{ mimeType: string; base64Data: string } | null> {
  try {
    const [buf] = await admin.storage().bucket(bucketName).file(filePath).download();
    if (!buf || buf.length === 0 || buf.length > MAX_IMAGE_BYTES) return null;
    const lower = filePath.toLowerCase();
    const mimeType = lower.endsWith(".png")
      ? "image/png"
      : lower.endsWith(".webp")
        ? "image/webp"
        : "image/jpeg";
    return { mimeType, base64Data: buf.toString("base64") };
  } catch {
    return null;
  }
}

export function extractFirebaseStorageRef(
  url: string
): { bucket: string; path: string } | null {
  if (url.startsWith("gs://")) {
    const withoutScheme = url.slice(5);
    const slashIdx = withoutScheme.indexOf("/");
    if (slashIdx <= 0) return null;
    return {
      bucket: withoutScheme.slice(0, slashIdx),
      path: withoutScheme.slice(slashIdx + 1),
    };
  }
  try {
    const u = new URL(url);
    if (u.hostname === "firebasestorage.googleapis.com") {
      // /v0/b/<bucket>/o/<encodedPath>
      const m = u.pathname.match(/^\/v0\/b\/([^/]+)\/o\/(.+)$/);
      if (m) {
        return { bucket: decodeURIComponent(m[1]), path: decodeURIComponent(m[2]) };
      }
    }
    if (u.hostname.endsWith(".firebasestorage.app")) {
      const m = u.pathname.match(/^\/v0\/b\/([^/]+)\/o\/(.+)$/);
      if (m) {
        return { bucket: decodeURIComponent(m[1]), path: decodeURIComponent(m[2]) };
      }
    }
  } catch {
    // not a URL
  }
  return null;
}

export async function fetchImageAsBase64(url: string): Promise<{
  mimeType: string;
  base64Data: string;
} | null> {
  if (!url) return null;

  const storageRef = extractFirebaseStorageRef(url);

  // 1. Direct gs:// download via Firebase Admin SDK
  if (url.startsWith("gs://") && storageRef) {
    return downloadStorageObjectViaAdmin(storageRef.bucket, storageRef.path);
  }

  // 2. HTTPS fetch (with automatic Admin Storage fallback for Firebase Storage URLs)
  if (!url.startsWith("https://") && !url.startsWith("http://")) return null;
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 12000);
  try {
    const res = await fetch(url, { signal: controller.signal });
    if (res.ok) {
      const arrayBuf = await res.arrayBuffer();
      if (arrayBuf.byteLength > 0 && arrayBuf.byteLength <= MAX_IMAGE_BYTES) {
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
      }
    }
  } catch {
    // fall through to Admin Storage fallback if URL is a Firebase Storage object
  } finally {
    clearTimeout(timeout);
  }

  if (storageRef) {
    return downloadStorageObjectViaAdmin(storageRef.bucket, storageRef.path);
  }
  return null;
}

async function callGeminiMultimodal(params: {
  config: AiVerificationConfig;
  kycSystemPrompt: string;
  submission: DetectedSubmission;
  images: FetchedImage[];
  todayIso: string;
}): Promise<AiModelRawOutput> {
  const { config, kycSystemPrompt, submission, images, todayIso } = params;

  const vehicleCat = String(submission.fields.vehicleCategory ?? "").toLowerCase();
  const vehicleRule =
    vehicleCat === "bicycle"
      ? "For vehicle_registration (bicycle): SKIP license plate OCR completely (bicycles have no plate). Inspect the Side Profile photo only to confirm it is a clear, real bicycle. Set vehicleAndPlateMatch.passed = true if it is clearly a bicycle, and leave extractedFields.plateNumber empty."
      : vehicleCat === "motorcycle"
        ? "For vehicle_registration (motorcycle): inspect the Side View Photo to confirm it is a motorcycle AND read the license plate number from the Rear Plate Photo. Compare the normalized plate (ignore spaces/hyphens/case) against submittedFields.licensePlate and populate extractedFields.plateNumber."
        : "For vehicle_registration (tricycle/car/van/truck): inspect both Front Plate Photo and Rear Plate Photo to confirm the vehicle matches submittedFields.vehicleCategory AND extract the visible license plate number(s). Compare normalized plate (ignore spaces/hyphens/case) against submittedFields.licensePlate and populate extractedFields.plateNumber.";

  const schemaContract = [
    `Today's UTC date is ${todayIso}.`,
    "For driver profile verification (initial_kyc / profile_update): extract details from the uploaded Government ID (NIN, Driver's License, Voter's Card, or International Passport) and verify normalized match against submittedFields.firstName, submittedFields.lastName, submittedFields.dateOfBirth, and submittedFields.nationalIdentificationNumber. When a Live Selfie is attached, compare the Live Selfie against the portrait photo on the Government ID to confirm it is the same person. Populate extractedFields with the values read from the ID.",
    "Check image quality: set extractedFields.imageQuality to 'clear', 'blurry', 'glare', 'cropped', or 'unreadable'.",
    vehicleRule,
    "Set mismatchSeverity to 'none' when everything matches, 'borderline' for slight name-order/spelling differences or medium OCR/face confidence (route to human review), or 'clear_mismatch' ONLY for an unambiguous mismatch (clearly different plate number, clearly different person/face, clearly different name/DOB/ID number, wrong vehicle category, or completely unreadable/blurry image).",
    "If no expiring documents (Vehicle License / Insurance / Roadworthiness) are attached for vehicle_registration, set notExpired.passed = true with note 'No expiring documents required'.",
    "Return ONLY valid JSON matching this exact schema (no markdown fences):",
    JSON.stringify({
      decision: "AUTO_APPROVE | ESCALATE_TO_HUMAN",
      overallConfidence: 0.95,
      mismatchSeverity: "none | borderline | clear_mismatch",
      extractedFields: {
        firstName: "",
        lastName: "",
        dateOfBirth: "YYYY-MM-DD",
        idNumber: "",
        plateNumber: "",
        detectedVehicleCategory: "",
        imageQuality: "clear",
      },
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

  const fullPromptPrefix = [
    kycSystemPrompt.trim() || DEFAULT_KYC_SYSTEM_PROMPT,
    schemaContract,
  ].join("\n\n");

  const userSummary = JSON.stringify(
    {
      submissionKind: submission.kind,
      accountType: submission.collection === "drivers" ? "driver" : "customer",
      hasVehicleEvidence: Boolean(submission.hasVehicleEvidence),
      todayUtcDate: todayIso,
      submittedFields: submission.fields,
      submittedExpiryDates: submission.submittedExpiryDates,
      attachedImages: images.map((i) => i.label),
    },
    null,
    2
  );

  const parts: Array<Record<string, unknown>> = [
    { text: `${fullPromptPrefix}\n\nSubmitted Profile & Document Data:\n${userSummary}` },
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

  const apiKey = await resolveGeminiApiKeyForService("kyc");
  const modelsToTry = Array.from(
    new Set([config.model || "gemini-2.5-flash-lite", "gemini-2.5-flash"])
  );

  let lastError: Error | null = null;
  for (const modelName of modelsToTry) {
    let endpoint = "";
    const headers: Record<string, string> = {
      "Content-Type": "application/json",
    };

    if (apiKey) {
      endpoint = `https://generativelanguage.googleapis.com/v1beta/models/${encodeURIComponent(modelName)}:generateContent?key=${encodeURIComponent(apiKey)}`;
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
          "No Gemini API key configured in SeSe Hub and Vertex AI service account token unavailable."
        );
      }
      headers["Authorization"] = `Bearer ${tokenRes.access_token}`;
      endpoint = `https://us-central1-aiplatform.googleapis.com/v1/projects/${encodeURIComponent(projectId)}/locations/us-central1/publishers/google/models/${encodeURIComponent(modelName)}:generateContent`;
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
        lastError = new Error(`Gemini (${modelName}) HTTP ${res.status}: ${errText.slice(0, 180)}`);
        // Retry fallback model only on rate limit / unavailable model status
        if (res.status === 429 || res.status === 404 || res.status === 503) {
          continue;
        }
        throw lastError;
      }
      const json = (await res.json()) as {
        candidates?: Array<{
          content?: { parts?: Array<{ text?: string }> };
        }>;
      };
      const rawText = json.candidates?.[0]?.content?.parts?.[0]?.text ?? "";
      if (!rawText.trim()) {
        throw new Error(`Gemini (${modelName}) returned empty response text.`);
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
  throw lastError ?? new Error("All Gemini KYC models failed.");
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

export function formatVerifierTag(modelId: string): string {
  const clean = String(modelId ?? "").trim().toLowerCase();
  if (!clean || clean === "gemini-3.5-flash-lite") {
    return "ai_gemini_3_5_flash_lite";
  }
  return `ai_${clean.replace(/[^a-z0-9]+/g, "_").replace(/^_+|_+$/g, "")}`;
}

export async function applyAutoApproval(params: {
  submission: DetectedSubmission;
  afterData: Record<string, unknown>;
  report: AiReviewReport;
}): Promise<void> {
  const { submission, afterData, report } = params;
  const { collection, uid, kind, submissionHash, hasVehicleEvidence } = submission;
  const now = admin.firestore.FieldValue.serverTimestamp();
  const storedReport: AiReviewReport = { ...report, analyzedAt: now };
  const verifierTag = formatVerifierTag(report.model);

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
        aiEscalationReason: "",
        verifiedBy: verifierTag,
        reviewedBy: verifierTag,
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
      const approveVehicleToo =
        hasVehicleEvidence === true || afterData.isVehicleVerified === true;
      const payload: Record<string, unknown> = {
        verificationStatus: "verified",
        profileStatus: "approved",
        isPendingReview: false,
        isProfileVerified: true,
        isVehicleVerified: approveVehicleToo,
        canGoOnline: true,
        isActive: true,
        complianceBlocked: false,
        complianceBlockedReason: "",
        rejectionReason: "",
        profileRejectionReason: "",
        aiEscalationReason: "",
        aiVerificationFlags: [],
        aiDetectedIssues: [],
        aiAttemptCount: admin.firestore.FieldValue.increment(1),
        initialGraceExpiresAt: null,
        reviewGraceExpiresAt: null,
        verifiedBy: verifierTag,
        reviewedBy: verifierTag,
        reviewedAt: now,
        profileApprovedAt: now,
        aiReviewReport: storedReport,
        aiReviewSummary: report.aiReviewSummary,
        aiCheckSubmissionHash: submissionHash,
        aiCheckedAt: now,
        updatedAt: now,
      };
      // Newly approved drivers must pass the 1-order Driver Readiness Check before live orders.
      // Existing drivers with an already-set readinessCompleted value are never reset.
      if (afterData.readinessCompleted === undefined) {
        payload.readinessCompleted = false;
      }
      if (pendingPhoto) {
        payload.photoUrl = pendingPhoto;
        payload.selfieUrl = pendingPhoto;
        payload.pendingPhotoUrl = admin.firestore.FieldValue.delete();
        payload.photoVerificationStatus = "approved";
        payload.isPendingPhotoReview = false;
        payload.lastPhotoApprovedAt = now;
      }
      await driverRef.set(payload, { merge: true });

      // Approve active vehicle if vehicle evidence passed alongside driver KYC
      const activeVehicleId = String(afterData.activeVehicleId ?? "").trim();
      if (approveVehicleToo && activeVehicleId) {
        try {
          await driverRef
            .collection("vehicles")
            .doc(activeVehicleId)
            .set(
              {
                verificationStatus: "APPROVED",
                isVerified: true,
                status: "active",
                rejectionReason: "",
                aiEscalationReason: "",
                verifiedBy: verifierTag,
                reviewedBy: verifierTag,
                reviewedAt: now,
                updatedAt: now,
              },
              { merge: true }
            );
        } catch (vehErr) {
          console.warn(
            `AI auto-approve active vehicle sync warning (${uid}/${activeVehicleId}):`,
            vehErr
          );
        }
      }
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
      aiEscalationReason: "",
      verifiedBy: verifierTag,
      reviewedBy: verifierTag,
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
      aiEscalationReason: "",
      verifiedBy: verifierTag,
      reviewedBy: verifierTag,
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
    actorUid: verifierTag,
    actorEmail: "ai_auto_verifier@sesetech.com",
    action: "ai_auto_approved",
    targetCollection: collection,
    targetDocId: uid,
    reason: `${kind} auto-approved (${Math.round(report.overallConfidence * 100)}% confidence, model=${report.model})`,
  });

  await notifyApprovedUser({ collection, uid, submissionKind: kind });
}

export async function applyHumanEscalation(params: {
  submission: DetectedSubmission;
  report: AiReviewReport;
}): Promise<void> {
  const { submission, report } = params;
  const { collection, uid, kind, submissionHash } = submission;
  const now = admin.firestore.FieldValue.serverTimestamp();
  const storedReport: AiReviewReport = { ...report, analyzedAt: now };
  const escalationReason =
    report.humanReviewReasons.join(" | ") ||
    "Submission requires manual human verification in SeSe Hub.";

  // NEVER auto-reject: route submission explicitly to the Human Review Desk
  // with clear human-readable `aiVerificationFlags` / `aiDetectedIssues` and `aiEscalationReason`.
  const flaggedIssues =
    report.humanReviewReasons.length > 0
      ? report.humanReviewReasons
      : [escalationReason];

  if (collection === "drivers" && kind === "initial_kyc") {
    const driverRef = db().collection("drivers").doc(uid);
    await db().runTransaction(async (tx) => {
      const snap = await tx.get(driverRef);
      const existing = snap.exists ? (snap.data() ?? {}) : {};
      const nowMs = Date.now();
      const transition = computeAiEscalationGraceTransition(
        existing as Record<string, unknown>,
        nowMs
      );
      const prevAttempts =
        typeof existing.aiAttemptCount === "number" &&
        Number.isFinite(existing.aiAttemptCount)
          ? existing.aiAttemptCount
          : 0;

      tx.set(
        driverRef,
        {
          verificationStatus: transition.verificationStatus,
          profileStatus: "pending_human_review",
          isPendingReview: true,
          reviewGraceGranted: transition.reviewGraceGranted,
          reviewGraceExpiresAt:
            transition.reviewGraceExpiresAtMs !== null
              ? admin.firestore.Timestamp.fromMillis(
                  transition.reviewGraceExpiresAtMs
                )
              : null,
          aiVerificationFlags: flaggedIssues,
          aiDetectedIssues: flaggedIssues,
          aiAttemptCount: prevAttempts + 1,
          aiEscalationReason: escalationReason,
          verificationReasonCode: report.reasonCode ?? "manual_review",
          aiReviewReport: storedReport,
          aiReviewSummary: report.aiReviewSummary,
          aiCheckSubmissionHash: submissionHash,
          aiCheckedAt: now,
          updatedAt: now,
        },
        { merge: true }
      );
    });
  } else {
    const escalationPayload: Record<string, unknown> = {
      aiEscalationReason: escalationReason,
      aiVerificationFlags: flaggedIssues,
      aiDetectedIssues: flaggedIssues,
      aiReviewReport: storedReport,
      aiReviewSummary: report.aiReviewSummary,
      aiCheckSubmissionHash: submissionHash,
      aiCheckedAt: now,
      updatedAt: now,
    };

    if (kind === "initial_kyc") {
      escalationPayload.verificationStatus = "pending_human_review";
      escalationPayload.isPendingReview = true;
      escalationPayload.customerVerificationStatus = "pending_human_review";
    } else if (kind === "document_renewal") {
      escalationPayload.documentRenewalStatus = "pending_human_review";
    } else if (kind === "profile_update") {
      escalationPayload.pendingUpdateStatus = "pending_human_review";
    }

    await db().collection(collection).doc(uid).set(escalationPayload, { merge: true });
  }

  await writeOperationalAuditLog({
    actorUid: "ai_gemini_3_5_flash_lite",
    actorEmail: "ai_auto_verifier@sesetech.com",
    action: "ai_escalated_to_human",
    targetCollection: collection,
    targetDocId: uid,
    reason: escalationReason.slice(0, 300),
  });
}

export async function applyDriverRejection(params: {
  submission: DetectedSubmission;
  report: AiReviewReport;
}): Promise<void> {
  const { submission, report } = params;
  const { collection, uid, submissionHash } = submission;
  const now = admin.firestore.FieldValue.serverTimestamp();
  const storedReport: AiReviewReport = { ...report, analyzedAt: now };
  const reason =
    report.rejectionReason ||
    report.humanReviewReasons[0] ||
    "Submitted documents did not match your profile details. Please retake and resubmit.";
  const reasonCode = report.reasonCode ?? "identity_mismatch";

  await db()
    .collection(collection)
    .doc(uid)
    .set(
      {
        verificationStatus:
          collection === "drivers" ? "rejected_awaiting_approval" : "rejected",
        profileStatus: "rejected",
        isProfileVerified: false,
        isPendingReview: false,
        rejectionReason: reason,
        verificationReasonCode: reasonCode,
        aiEscalationReason: reason,
        aiVerificationFlags: report.humanReviewReasons,
        aiDetectedIssues: report.humanReviewReasons,
        aiReviewReport: storedReport,
        aiReviewSummary: report.aiReviewSummary,
        aiCheckSubmissionHash: submissionHash,
        aiCheckedAt: now,
        updatedAt: now,
      },
      { merge: true }
    );

  await writeOperationalAuditLog({
    actorUid: "ai_gemini_3_5_flash_lite",
    actorEmail: "ai_auto_verifier@sesetech.com",
    action: "ai_rejected_clear_mismatch",
    targetCollection: collection,
    targetDocId: uid,
    reason: `${reasonCode}: ${reason}`.slice(0, 300),
  });

  try {
    await db().collection("notifications").add({
      userId: uid,
      recipientUid: uid,
      title: "Verification Update Required",
      body: reason,
      type: "verification_rejected",
      reasonCode,
      read: false,
      createdAt: now,
    });
  } catch (err) {
    console.warn(`AI rejection notification write failed (${uid}):`, err);
  }
}

// =============================================================================
// VEHICLE REGISTRATION AI VERIFICATION (drivers/{driverId}/vehicles/{vehicleId})
// =============================================================================

export function detectPendingVehicleSubmission(
  driverId: string,
  vehicleId: string,
  vehicleData: Record<string, unknown>,
  driverData?: Record<string, unknown>,
  onboardingConfig: DriverOnboardingConfig = DEFAULT_DRIVER_ONBOARDING_CONFIG
): DetectedSubmission | null {
  if (!vehicleData || typeof vehicleData !== "object") return null;

  const vStatus = String(vehicleData.verificationStatus ?? "").trim().toUpperCase();
  const legacyStatus = String(vehicleData.status ?? "").trim().toLowerCase();
  if (
    vehicleData.isVerified === true ||
    vStatus === "APPROVED" ||
    vStatus === "VERIFIED" ||
    vStatus === "REJECTED" ||
    vStatus === "PENDING_HUMAN_REVIEW" ||
    legacyStatus === "approved" ||
    legacyStatus === "active" ||
    legacyStatus === "rejected" ||
    legacyStatus === "pending_human_review"
  ) {
    return null;
  }

  const isPending =
    vStatus === "PENDING" ||
    vStatus === "PENDING_VERIFICATION" ||
    vStatus === "SUBMITTED" ||
    legacyStatus === "pending" ||
    legacyStatus === "pending_verification";

  if (!isPending) return null;

  const str = (v: unknown) => String(v ?? "").trim();
  const category = str(vehicleData.category || vehicleData.vehicleType || "car").toLowerCase();
  const make = str(vehicleData.make);
  const model = str(vehicleData.model);
  const year = str(vehicleData.year);
  const color = str(vehicleData.color);
  const licensePlate = str(vehicleData.licensePlate || vehicleData.plateNumber);

  const driverName = str(
    driverData?.fullName ??
      `${str(driverData?.firstName)} ${str(driverData?.lastName)}`.trim()
  );

  const fields: Record<string, string> = {
    vehicleCategory: category,
    vehicleMake: make,
    vehicleModel: model,
    vehicleYear: year,
    vehicleColor: color,
    licensePlate,
    ownerDriverName: driverName,
  };

  const imageEntries: Array<{ label: string; url: string; required: boolean }> = [];
  const rawDocs =
    vehicleData.documents && typeof vehicleData.documents === "object"
      ? (vehicleData.documents as Record<string, unknown>)
      : {};
  for (const [key, val] of Object.entries(rawDocs)) {
    const url = str(val);
    if (url) {
      imageEntries.push({
        label: `Vehicle ${VEHICLE_SLOT_LABELS[key] ?? key}`,
        url,
        required: true,
      });
    }
  }

  const extraPhoto = str(vehicleData.vehiclePhotoUrl ?? vehicleData.photoUrl);
  if (extraPhoto && !imageEntries.some((e) => e.url === extraPhoto)) {
    imageEntries.push({ label: "Vehicle Photo", url: extraPhoto, required: false });
  }
  const frontPhoto = str(vehicleData.frontPhotoUrl ?? vehicleData.vehicleFrontPhotoUrl);
  if (frontPhoto && !imageEntries.some((e) => e.url === frontPhoto)) {
    imageEntries.push({ label: "Vehicle Front Photo", url: frontPhoto, required: false });
  }
  const backPhoto = str(vehicleData.backPhotoUrl ?? vehicleData.vehicleBackPhotoUrl);
  if (backPhoto && !imageEntries.some((e) => e.url === backPhoto)) {
    imageEntries.push({ label: "Vehicle Back Photo", url: backPhoto, required: false });
  }

  // Dynamic photo/doc minimums:
  // - Bicycle: 1 photo (Side Profile; no license plate)
  // - Motorcycle: 2 photos (Side View + Rear Plate)
  // - Tricycle / Car / Van / Truck: 2 photos (Front Plate + Rear Plate)
  const minRequiredPhotos = category === "bicycle" ? 1 : 2;

  if (imageEntries.length === 0) {
    imageEntries.push({
      label: "Vehicle Plate / Inspection Photo",
      url: "",
      required: true,
    });
  } else if (imageEntries.length < minRequiredPhotos) {
    imageEntries.push({
      label: "Additional Vehicle Plate / Inspection Photo",
      url: "",
      required: true,
    });
  }

  const docKeysLower = Object.keys(rawDocs)
    .filter((k) => Boolean(str(rawDocs[k])))
    .map((k) => k.toLowerCase());
  const hasDocMatching = (needle: string) =>
    docKeysLower.some((k) => k.includes(needle));
  if (category !== "bicycle") {
    if (onboardingConfig.requireVehicleLicense && !hasDocMatching("license")) {
      imageEntries.push({ label: "Vehicle License", url: "", required: true });
    }
    if (onboardingConfig.requireVehicleInsurance && !hasDocMatching("insurance")) {
      imageEntries.push({ label: "Insurance Certificate", url: "", required: true });
    }
    if (onboardingConfig.requireRoadworthiness && !hasDocMatching("roadworth")) {
      imageEntries.push({ label: "Roadworthiness Certificate", url: "", required: true });
    }
  }

  const submittedExpiryDates: Array<{ label: string; isoDate: string }> = [];
  const rawExpiries =
    vehicleData.documentExpiries && typeof vehicleData.documentExpiries === "object"
      ? (vehicleData.documentExpiries as Record<string, unknown>)
      : {};
  for (const [expKey, expVal] of Object.entries(rawExpiries)) {
    const norm = normalizeIsoDate(expVal);
    if (norm) {
      submittedExpiryDates.push({
        label: `Vehicle ${VEHICLE_SLOT_LABELS[expKey] ?? expKey}`,
        isoDate: norm,
      });
    }
  }

  const hashPayload = JSON.stringify({
    kind: "vehicle_registration",
    driverId,
    vehicleId,
    fields,
    images: imageEntries.map((i) => [i.label, i.url]),
    expiries: submittedExpiryDates,
  });

  return {
    kind: "vehicle_registration",
    collection: "drivers",
    uid: driverId,
    vehicleId,
    submissionHash: sha256Hex(hashPayload),
    fields,
    imageEntries,
    submittedExpiryDates,
    hasVehicleEvidence: true,
  };
}

async function applyVehicleAutoApproval(params: {
  driverId: string;
  vehicleId: string;
  vehicleData: Record<string, unknown>;
  submission: DetectedSubmission;
  report: AiReviewReport;
}): Promise<void> {
  const { driverId, vehicleId, vehicleData, submission, report } = params;
  const now = admin.firestore.FieldValue.serverTimestamp();
  const verifierTag = "ai_gemini_3_5_flash_lite";
  const storedReport: AiReviewReport = { ...report, analyzedAt: now };

  const driverRef = db().collection("drivers").doc(driverId);
  const vehicleRef = driverRef.collection("vehicles").doc(vehicleId);

  await vehicleRef.set(
    {
      verificationStatus: "APPROVED",
      isVerified: true,
      status: "active",
      rejectionReason: "",
      verificationReasonCode: "approved",
      aiEscalationReason: "",
      verifiedBy: verifierTag,
      reviewedBy: verifierTag,
      reviewedAt: now,
      aiReviewReport: storedReport,
      aiReviewSummary: report.aiReviewSummary,
      aiCheckSubmissionHash: submission.submissionHash,
      aiCheckedAt: now,
      updatedAt: now,
    },
    { merge: true }
  );

  // Sync driver-level vehicle verification flags and recompute canGoOnline
  const driverSnap = await driverRef.get();
  const driverData = (driverSnap.data() ?? {}) as Record<string, unknown>;
  const profileStatus = String(driverData.profileStatus ?? "").toLowerCase();
  const vStatus = String(driverData.verificationStatus ?? "").toLowerCase();
  const isProfileApproved =
    driverData.isProfileVerified === true ||
    profileStatus === "approved" ||
    vStatus === "approved" ||
    vStatus === "verified";

  await driverRef.set(
    {
      isVehicleVerified: true,
      vehicleStatus: "verified",
      canGoOnline: isProfileApproved,
      updatedAt: now,
    },
    { merge: true }
  );

  await writeOperationalAuditLog({
    actorUid: verifierTag,
    actorEmail: "ai_auto_verifier@sesetech.com",
    action: "ai_auto_approved",
    targetCollection: "vehicles",
    targetDocId: `${driverId}/${vehicleId}`,
    reason: `vehicle_registration auto-approved (${Math.round(report.overallConfidence * 100)}% confidence, model=${report.model})`,
  });

  // Notify driver of vehicle approval
  const title = "Vehicle Approved";
  const label = [vehicleData.make, vehicleData.model, vehicleData.licensePlate]
    .map((v) => String(v ?? "").trim())
    .filter(Boolean)
    .join(" ");
  const body = label
    ? `Your vehicle (${label}) passed automated verification and is ready for trips.`
    : "Your vehicle passed automated verification and is ready for trips.";

  try {
    await db().collection("notifications").add({
      userId: driverId,
      recipientUid: driverId,
      title,
      body,
      type: "vehicle_approved",
      read: false,
      createdAt: now,
    });
  } catch (err) {
    console.warn(`Vehicle AI approval notification write failed (${driverId}):`, err);
  }

  try {
    const uSnap = await db().collection("users").doc(driverId).get();
    const token = String(
      driverData.fcmToken ?? uSnap.data()?.fcmToken ?? ""
    ).trim();
    if (token) {
      await admin.messaging().send({
        token,
        notification: { title, body },
        data: {
          type: "vehicle_approved",
          vehicleId,
        },
      });
    }
  } catch (err) {
    console.warn(`Vehicle AI approval FCM push failed (${driverId}):`, err);
  }
}

async function applyVehicleHumanEscalation(params: {
  driverId: string;
  vehicleId: string;
  submission: DetectedSubmission;
  report: AiReviewReport;
}): Promise<void> {
  const { driverId, vehicleId, submission, report } = params;
  const now = admin.firestore.FieldValue.serverTimestamp();
  const storedReport: AiReviewReport = { ...report, analyzedAt: now };
  const escalationReason =
    report.humanReviewReasons.join(" | ") ||
    "Vehicle submission requires manual human verification in SeSe Hub.";

  await db()
    .collection("drivers")
    .doc(driverId)
    .collection("vehicles")
    .doc(vehicleId)
    .set(
      {
        verificationStatus: "PENDING_HUMAN_REVIEW",
        isVerified: false,
        status: "pending_human_review",
        verificationReasonCode: report.reasonCode ?? "manual_review",
        aiEscalationReason: escalationReason,
        aiReviewReport: storedReport,
        aiReviewSummary: report.aiReviewSummary,
        aiCheckSubmissionHash: submission.submissionHash,
        aiCheckedAt: now,
        updatedAt: now,
      },
      { merge: true }
    );

  await writeOperationalAuditLog({
    actorUid: "ai_gemini_3_5_flash_lite",
    actorEmail: "ai_auto_verifier@sesetech.com",
    action: "ai_escalated_to_human",
    targetCollection: "vehicles",
    targetDocId: `${driverId}/${vehicleId}`,
    reason: escalationReason.slice(0, 300),
  });
}

async function applyVehicleRejection(params: {
  driverId: string;
  vehicleId: string;
  vehicleData: Record<string, unknown>;
  submission: DetectedSubmission;
  report: AiReviewReport;
}): Promise<void> {
  const { driverId, vehicleId, submission, report } = params;
  const now = admin.firestore.FieldValue.serverTimestamp();
  const storedReport: AiReviewReport = { ...report, analyzedAt: now };
  const reason =
    report.rejectionReason ||
    report.humanReviewReasons[0] ||
    "Vehicle verification failed. Please retake clear photos and resubmit.";
  const reasonCode = report.reasonCode ?? "plate_mismatch";

  await db()
    .collection("drivers")
    .doc(driverId)
    .collection("vehicles")
    .doc(vehicleId)
    .set(
      {
        verificationStatus: "REJECTED",
        isVerified: false,
        status: "rejected",
        rejectionReason: reason,
        verificationReasonCode: reasonCode,
        aiEscalationReason: reason,
        aiReviewReport: storedReport,
        aiReviewSummary: report.aiReviewSummary,
        aiCheckSubmissionHash: submission.submissionHash,
        aiCheckedAt: now,
        updatedAt: now,
      },
      { merge: true }
    );

  await writeOperationalAuditLog({
    actorUid: "ai_gemini_3_5_flash_lite",
    actorEmail: "ai_auto_verifier@sesetech.com",
    action: "ai_rejected_clear_mismatch",
    targetCollection: "vehicles",
    targetDocId: `${driverId}/${vehicleId}`,
    reason: `${reasonCode}: ${reason}`.slice(0, 300),
  });

  try {
    await db().collection("notifications").add({
      userId: driverId,
      recipientUid: driverId,
      title: "Vehicle Photo Update Required",
      body: reason,
      type: "vehicle_rejected",
      vehicleId,
      reasonCode,
      read: false,
      createdAt: now,
    });
  } catch (err) {
    console.warn(`Vehicle AI rejection notification failed (${driverId}):`, err);
  }
}

async function handleVehicleVerificationWrite(
  driverId: string,
  vehicleId: string,
  afterData: Record<string, unknown> | undefined
): Promise<void> {
  if (!afterData) return;

  let driverData: Record<string, unknown> | undefined;
  try {
    const dSnap = await db().collection("drivers").doc(driverId).get();
    driverData = dSnap.data() as Record<string, unknown> | undefined;
  } catch {
    driverData = undefined;
  }

  const onboardingConfig = await getDriverOnboardingConfig();
  const submission = detectPendingVehicleSubmission(
    driverId,
    vehicleId,
    afterData,
    driverData,
    onboardingConfig
  );
  if (!submission) return;

  if (String(afterData.aiCheckSubmissionHash ?? "") === submission.submissionHash) {
    return;
  }

  const unifiedSettings = await getUnifiedAiSettings();
  const config: AiVerificationConfig = {
    autoApproveEnabled: unifiedSettings.kycAiEnabled,
    confidenceThreshold: unifiedSettings.confidenceThreshold,
    checkConfidenceThreshold: unifiedSettings.checkConfidenceThreshold,
    model: unifiedSettings.kycModelId,
    useVertexFallback: unifiedSettings.useVertexFallback,
  };
  const todayIso = new Date().toISOString().slice(0, 10);

  if (!config.autoApproveEnabled) {
    const report = enforceAiVerificationGuardrails({
      config,
      submissionKind: "vehicle_registration",
      isDriver: true,
      hasVehicleEvidence: true,
      modelOutput: null,
      missingOrUnreadableImages: [],
      submittedExpiryDates: submission.submittedExpiryDates,
      todayIso,
      submissionHash: submission.submissionHash,
    });
    await applyVehicleHumanEscalation({ driverId, vehicleId, submission, report });
    return;
  }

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
        kycSystemPrompt: unifiedSettings.kycSystemPrompt,
        submission,
        images: fetchedImages,
        todayIso,
      });
    } catch (err) {
      modelError = err instanceof Error ? err.message : String(err);
      console.warn(
        `AI vehicle verification failed for drivers/${driverId}/vehicles/${vehicleId}; escalating:`,
        modelError
      );
    }
  } else if (fetchedImages.length === 0) {
    missingOrUnreadableImages.push("At least one readable vehicle document or inspection photo");
  }

  const vehicleCategory = String(submission.fields.vehicleCategory ?? "").toLowerCase();
  let duplicatePlateMessage: string | undefined;
  if (vehicleCategory !== "bicycle") {
    const rawPlate = String(submission.fields.licensePlate ?? "").trim();
    const normPlate = rawPlate ? normalizeIdentifier("plate_number", rawPlate) : "";
    if (normPlate) {
      try {
        const plateHash = hashIdentifier("plate_number", normPlate);
        const plateSnap = await db()
          .collection("unique_identifiers")
          .doc(plateHash)
          .get();
        if (plateSnap.exists) {
          const ownerUid = String(plateSnap.data()?.ownerUid ?? "").trim();
          if (ownerUid && ownerUid !== driverId) {
            duplicatePlateMessage =
              "This plate number is already registered to another driver account.";
          }
        }
      } catch (err) {
        console.warn(`Plate uniqueness check failed (${driverId}/${vehicleId}):`, err);
      }
    }
  }

  const skipExpiryWhenNoneSubmitted =
    !onboardingConfig.requireVehicleLicense &&
    !onboardingConfig.requireVehicleInsurance &&
    !onboardingConfig.requireRoadworthiness;

  const report = enforceAiVerificationGuardrails({
    config,
    submissionKind: "vehicle_registration",
    isDriver: true,
    hasVehicleEvidence: true,
    skipExpiryWhenNoneSubmitted,
    submittedFields: submission.fields,
    vehicleCategory,
    duplicateIdentifierMessage: duplicatePlateMessage,
    modelOutput,
    missingOrUnreadableImages,
    submittedExpiryDates: submission.submittedExpiryDates,
    todayIso,
    submissionHash: submission.submissionHash,
    modelError,
  });

  if (report.decision === "AUTO_APPROVE") {
    await applyVehicleAutoApproval({
      driverId,
      vehicleId,
      vehicleData: afterData,
      submission,
      report,
    });
  } else if (report.decision === "REJECTED") {
    await applyVehicleRejection({
      driverId,
      vehicleId,
      vehicleData: afterData,
      submission,
      report,
    });
  } else {
    await applyVehicleHumanEscalation({ driverId, vehicleId, submission, report });
  }
}

// =============================================================================
// SHARED ORCHESTRATOR + FIRESTORE TRIGGERS
// =============================================================================

async function handleVerificationWrite(
  collection: "users" | "drivers",
  uid: string,
  afterData: Record<string, unknown> | undefined
): Promise<AiReviewReport | null> {
  if (!afterData) return null;

  // Driver Profile verification is strictly personal identity (vehicles are
  // verified independently by `onVehicleSubmittedRunAiCheck`).
  const onboardingConfig = await getDriverOnboardingConfig();
  const vehicleDocs: Array<Record<string, unknown>> = [];

  const submission = detectPendingSubmission(
    collection,
    uid,
    afterData,
    vehicleDocs,
    onboardingConfig
  );
  if (!submission) return null;

  // Idempotency / infinite-loop guard: run once per distinct submission hash
  if (String(afterData.aiCheckSubmissionHash ?? "") === submission.submissionHash) {
    return null;
  }

  const unifiedSettings = await getUnifiedAiSettings();
  const config: AiVerificationConfig = {
    autoApproveEnabled: unifiedSettings.kycAiEnabled,
    confidenceThreshold: unifiedSettings.confidenceThreshold,
    checkConfidenceThreshold: unifiedSettings.checkConfidenceThreshold,
    model: unifiedSettings.kycModelId,
    useVertexFallback: unifiedSettings.useVertexFallback,
  };
  const todayIso = new Date().toISOString().slice(0, 10);

  // If AI KYC Verification is OFF, route to Human Review Desk without spending API quota
  if (!config.autoApproveEnabled) {
    const report = enforceAiVerificationGuardrails({
      config,
      submissionKind: submission.kind,
      isDriver: collection === "drivers",
      hasVehicleEvidence: Boolean(submission.hasVehicleEvidence),
      modelOutput: null,
      missingOrUnreadableImages: [],
      submittedExpiryDates: submission.submittedExpiryDates,
      todayIso,
      submissionHash: submission.submissionHash,
    });
    await applyHumanEscalation({ submission, report });
    return report;
  }

  // Download submitted images (max 12 so Selfie + ID Front/Back + License Front/Back + Vehicle docs all fit)
  const fetchedImages: FetchedImage[] = [];
  const missingOrUnreadableImages: string[] = [];

  for (const item of submission.imageEntries.slice(0, 12)) {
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
        kycSystemPrompt: unifiedSettings.kycSystemPrompt,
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
    hasVehicleEvidence: Boolean(submission.hasVehicleEvidence),
    hasSelfieImage: submission.hasSelfieImage,
    submittedFields: submission.fields,
    modelOutput,
    missingOrUnreadableImages,
    submittedExpiryDates: submission.submittedExpiryDates,
    todayIso,
    submissionHash: submission.submissionHash,
    modelError,
  });

  if (report.decision === "AUTO_APPROVE") {
    await applyAutoApproval({ submission, afterData, report });
  } else if (report.decision === "REJECTED") {
    await applyDriverRejection({ submission, report });
  } else {
    await applyHumanEscalation({ submission, report });
  }
  return report;
}

/**
 * Direct server-side entry point for running the AI KYC verification pipeline
 * for a driver submission (used by `submitDriverVerificationDocuments`).
 */
export async function runDriverAiVerificationPipeline(
  uid: string,
  afterData: Record<string, unknown>
): Promise<AiReviewReport | null> {
  return handleVerificationWrite("drivers", uid, afterData);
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
    // Prevent double-execution race with `submitDriverVerificationDocuments`,
    // which invokes `runDriverAiVerificationPipeline` directly in-process.
    if (afterData?.aiDirectPipelineInFlight === true) {
      return;
    }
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

export const onVehicleSubmittedRunAiCheck = onDocumentWritten(
  {
    document: "drivers/{driverId}/vehicles/{vehicleId}",
    region: "us-central1",
    memory: "512MiB",
    timeoutSeconds: 60,
  },
  async (event) => {
    const driverId = event.params.driverId;
    const vehicleId = event.params.vehicleId;
    const afterData = event.data?.after.data() as
      | Record<string, unknown>
      | undefined;
    await handleVehicleVerificationWrite(driverId, vehicleId, afterData);
  }
);
