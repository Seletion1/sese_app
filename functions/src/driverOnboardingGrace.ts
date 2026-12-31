import * as admin from "firebase-admin";
import { HttpsError } from "firebase-functions/v2/https";
import { guardedOnCall, requireAccountActive } from "./accountGuard";
import { assertAndReserveIdentifiersTx, normalizeIdentifier, mapIdTypeToIdentifier, IdentifierEntry } from "./uniqueIdentifiers";
import {
  AiVerificationConfig,
  AiModelRawOutput,
  detectPendingSubmission,
  enforceAiVerificationGuardrails,
  getUnifiedAiSettings,
  runDriverAiVerificationPipeline,
} from "./aiVerification";
import {
  getDriverOnboardingConfig,
  isDriversLicenseIdType,
} from "./driverOnboardingConfig";
import { grantSignupBonusesIfEligible } from "./welcomeBonuses";

const db = () => admin.firestore();

// =============================================================================
// CONSTANTS & TYPES
// =============================================================================

export type DriverVerificationStatus =
  | "unverified_grace"
  | "under_review_grace"
  | "human_review_pending"
  | "rejected_awaiting_approval"
  | "verified";

export const DEFAULT_DRIVER_TIMEZONE = "Africa/Lagos";
export const REVIEW_GRACE_DURATION_MS = 24 * 60 * 60 * 1000;
export const PROFILE_INCOMPLETE_ACCEPT_BLOCKED = "PROFILE_INCOMPLETE_ACCEPT_BLOCKED";

export const ROADSIDE_GRACE_LIFECYCLE_STATUSES = new Set<string>([
  "unverified_grace",
  "under_review_grace",
  "human_review_pending",
  "rejected_awaiting_approval",
]);

export interface OrderAcceptanceEligibility {
  allowed: boolean;
  isVerified: boolean;
  isInGrace: boolean;
  shouldStartInitialGraceClock: boolean;
  activeGraceType?: "initial_pre_first_order" | "initial_midnight" | "review_24h";
  errorCode?: string;
  reason?: string;
}

export interface EscalationGraceTransition {
  verificationStatus: "under_review_grace" | "human_review_pending";
  reviewGraceGranted: true;
  reviewGraceExpiresAtMs: number | null;
  grantedNewReviewGrace: boolean;
}

// =============================================================================
// PURE TIMEZONE & LOCAL 00:00 MIDNIGHT COMPUTATION
// =============================================================================

/**
 * Validates that `tz` is a well-formed, recognized IANA timezone identifier
 * (e.g. 'Africa/Lagos', 'UTC', 'America/New_York').
 */
export function isValidIanaTimezone(tz: unknown): tz is string {
  if (typeof tz !== "string") return false;
  const trimmed = tz.trim();
  if (!trimmed || trimmed.length > 64 || /\s/.test(trimmed)) return false;
  try {
    new Intl.DateTimeFormat("en-US", { timeZone: trimmed });
    return true;
  } catch {
    return false;
  }
}

/**
 * Resolves a driver's timezone to a validated IANA timezone string, falling
 * back to `Africa/Lagos` when missing or invalid.
 */
export function resolveDriverTimezone(rawTz: unknown): string {
  if (isValidIanaTimezone(rawTz)) {
    return rawTz.trim();
  }
  return DEFAULT_DRIVER_TIMEZONE;
}

interface WallClockParts {
  year: number;
  month: number;
  day: number;
  hour: number;
  minute: number;
  second: number;
}

function getWallClockParts(date: Date, timeZone: string): WallClockParts {
  const formatter = new Intl.DateTimeFormat("en-US", {
    timeZone,
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
    hourCycle: "h23",
  });
  const parts = formatter.formatToParts(date);
  const map: Record<string, number> = {};
  for (const p of parts) {
    if (p.type !== "literal") {
      map[p.type] = Number(p.value);
    }
  }
  // Guard against environments that emit "24" for midnight
  const hour = map.hour === 24 ? 0 : (map.hour ?? 0);
  return {
    year: map.year ?? date.getUTCFullYear(),
    month: map.month ?? (date.getUTCMonth() + 1),
    day: map.day ?? date.getUTCDate(),
    hour,
    minute: map.minute ?? 0,
    second: map.second ?? 0,
  };
}

/**
 * Computes the UTC offset in milliseconds of `timeZone` at instant `utcMs`
 * such that `localWallClockAsUtcMs - utcMs === offsetMs`.
 */
function getTimezoneOffsetMs(utcMs: number, timeZone: string): number {
  const p = getWallClockParts(new Date(utcMs), timeZone);
  const wallAsUtc = Date.UTC(p.year, p.month - 1, p.day, p.hour, p.minute, p.second);
  // Truncate sub-second remainder on utcMs so offset is an exact integer number of ms
  const truncatedUtcMs = Math.floor(utcMs / 1000) * 1000;
  return wallAsUtc - truncatedUtcMs;
}

/**
 * Computes the exact UTC `Date` corresponding to the next `00:00:00.000` local
 * midnight strictly AFTER `fromDate` in the given IANA `timeZone`.
 *
 * Uses two-pass offset convergence so DST transitions (spring-forward / fall-back)
 * resolve cleanly to the exact local midnight boundary.
 */
export function computeNextLocalMidnightUtc(
  fromDate: Date,
  rawTimeZone: string
): Date {
  const timeZone = resolveDriverTimezone(rawTimeZone);
  const localNow = getWallClockParts(fromDate, timeZone);

  // Advance calendar date by 1 day in local wall-clock time (Date.UTC handles month/year rollover)
  const targetWallUtc = Date.UTC(
    localNow.year,
    localNow.month - 1,
    localNow.day + 1,
    0,
    0,
    0,
    0
  );

  // Pass 1: estimate UTC instant using offset at targetWallUtc
  const offset1 = getTimezoneOffsetMs(targetWallUtc, timeZone);
  const guess1 = targetWallUtc - offset1;

  // Pass 2: refine using offset at guess1 (handles DST boundary shifts)
  const offset2 = getTimezoneOffsetMs(guess1, timeZone);
  let resultMs = targetWallUtc - offset2;

  // Defensive guarantee: result must be strictly after fromDate
  if (resultMs <= fromDate.getTime()) {
    const nextDayWallUtc = Date.UTC(
      localNow.year,
      localNow.month - 1,
      localNow.day + 2,
      0,
      0,
      0,
      0
    );
    const offsetNext = getTimezoneOffsetMs(nextDayWallUtc, timeZone);
    resultMs = nextDayWallUtc - offsetNext;
  }

  return new Date(resultMs);
}

// =============================================================================
// TIMESTAMP PARSING HELPER
// =============================================================================

export function parseServerTimestampMs(value: unknown): number | null {
  if (value == null) return null;
  if (value instanceof Date) {
    const t = value.getTime();
    return Number.isNaN(t) ? null : t;
  }
  if (typeof value === "number" && Number.isFinite(value)) {
    return value;
  }
  if (typeof value === "string" && value.trim()) {
    const t = Date.parse(value.trim());
    return Number.isNaN(t) ? null : t;
  }
  const maybeTs = value as { toMillis?: () => number; toDate?: () => Date; _seconds?: number };
  if (typeof maybeTs.toMillis === "function") {
    const t = maybeTs.toMillis();
    return Number.isFinite(t) ? t : null;
  }
  if (typeof maybeTs.toDate === "function") {
    const t = maybeTs.toDate().getTime();
    return Number.isNaN(t) ? null : t;
  }
  if (typeof maybeTs._seconds === "number" && Number.isFinite(maybeTs._seconds)) {
    return maybeTs._seconds * 1000;
  }
  return null;
}

// =============================================================================
// SERVER-SIDE GRACE & ORDER-ACCEPTANCE STATE MACHINE (PURE)
// =============================================================================

export function isDriverVerifiedRecord(driverData: Record<string, unknown>): boolean {
  const status = String(
    driverData.verificationStatus ?? driverData.status ?? ""
  )
    .trim()
    .toLowerCase();
  return (
    status === "verified" ||
    status === "approved" ||
    status === "active_verified" ||
    driverData.isVerified === true ||
    driverData.isProfileVerified === true
  );
}

/**
 * Determines whether a driver is allowed to go online in `goOnline`.
 * Drivers in the roadside onboarding/grace lifecycle are NEVER blocked from
 * going online server-side (even after midnight grace expires or rejection);
 * enforcement happens at Accept Order instead.
 */
export function isDriverAllowedOnlineBypass(
  driverData: Record<string, unknown>
): boolean {
  const status = String(driverData.verificationStatus ?? "")
    .trim()
    .toLowerCase();
  if (ROADSIDE_GRACE_LIFECYCLE_STATUSES.has(status)) {
    return true;
  }
  if (driverData.roadsideOnboardingCompleted === true) {
    return true;
  }
  return false;
}

/**
 * Authoritative server-side evaluation of whether a driver may accept an order
 * (or submit a bid) at server time `nowMs`.
 *
 * 0% Client Trust: relies exclusively on server-managed Firestore fields and
 * server `nowMs`.
 */
export function evaluateDriverOrderAcceptanceEligibility(
  driverData: Record<string, unknown>,
  nowMs: number = Date.now()
): OrderAcceptanceEligibility {
  if (driverData.complianceBlocked === true) {
    const reason = String(
      driverData.complianceBlockedReason ??
        driverData.rejectionReason ??
        "Resolve your compliance status in Profile before accepting trips."
    ).trim();
    return {
      allowed: false,
      isVerified: false,
      isInGrace: false,
      shouldStartInitialGraceClock: false,
      errorCode: PROFILE_INCOMPLETE_ACCEPT_BLOCKED,
      reason: `Driver access paused until compliance is resolved: ${reason}`,
    };
  }

  // 1. Fully verified drivers always pass the verification/grace gate.
  if (isDriverVerifiedRecord(driverData)) {
    return {
      allowed: true,
      isVerified: true,
      isInGrace: false,
      shouldStartInitialGraceClock: false,
    };
  }

  const status = String(driverData.verificationStatus ?? "")
    .trim()
    .toLowerCase();
  const firstOrderAcceptedMs = parseServerTimestampMs(driverData.firstOrderAcceptedAt);
  const initialGraceExpiresMs = parseServerTimestampMs(driverData.initialGraceExpiresAt);
  const reviewGraceExpiresMs = parseServerTimestampMs(driverData.reviewGraceExpiresAt);
  const hasActiveReviewGrace =
    reviewGraceExpiresMs !== null && nowMs < reviewGraceExpiresMs;

  // 2. Human rejection revokes all active grace immediately.
  if (status === "rejected_awaiting_approval" || status === "rejected") {
    const rejReason = String(
      driverData.rejectionReason ?? driverData.profileRejectionReason ?? ""
    ).trim();
    return {
      allowed: false,
      isVerified: false,
      isInGrace: false,
      shouldStartInitialGraceClock: false,
      errorCode: PROFILE_INCOMPLETE_ACCEPT_BLOCKED,
      reason: rejReason
        ? `Verification update required before accepting orders: ${rejReason}`
        : "Your verification documents were not approved. Please resubmit your documents to accept orders.",
    };
  }

  // 3. Under-review grace (one-time 24h window after first full submission).
  if (status === "under_review_grace") {
    if (hasActiveReviewGrace) {
      return {
        allowed: true,
        isVerified: false,
        isInGrace: true,
        shouldStartInitialGraceClock: false,
        activeGraceType: "review_24h",
      };
    }
    return {
      allowed: false,
      isVerified: false,
      isInGrace: false,
      shouldStartInitialGraceClock: false,
      errorCode: PROFILE_INCOMPLETE_ACCEPT_BLOCKED,
      reason:
        "Your 24-hour document review grace period has expired. Please wait for human review approval before accepting new orders.",
    };
  }

  // 4. Human review pending (no active 24h grace — e.g. resubmission after human rejection).
  if (status === "human_review_pending" || status === "pending_human_review") {
    return {
      allowed: false,
      isVerified: false,
      isInGrace: false,
      shouldStartInitialGraceClock: false,
      errorCode: PROFILE_INCOMPLETE_ACCEPT_BLOCKED,
      reason:
        "Your documents are awaiting human review approval. You can accept new orders once approved.",
    };
  }

  // 5. Unverified roadside grace: clock does NOT start until first accepted order.
  if (status === "unverified_grace") {
    if (firstOrderAcceptedMs === null) {
      return {
        allowed: true,
        isVerified: false,
        isInGrace: true,
        shouldStartInitialGraceClock: true,
        activeGraceType: "initial_pre_first_order",
      };
    }
    if (initialGraceExpiresMs !== null && nowMs < initialGraceExpiresMs) {
      return {
        allowed: true,
        isVerified: false,
        isInGrace: true,
        shouldStartInitialGraceClock: false,
        activeGraceType: "initial_midnight",
      };
    }
    if (hasActiveReviewGrace) {
      return {
        allowed: true,
        isVerified: false,
        isInGrace: true,
        shouldStartInitialGraceClock: false,
        activeGraceType: "review_24h",
      };
    }
    return {
      allowed: false,
      isVerified: false,
      isInGrace: false,
      shouldStartInitialGraceClock: false,
      errorCode: PROFILE_INCOMPLETE_ACCEPT_BLOCKED,
      reason:
        "Your initial onboarding grace period ended at midnight. Complete your profile by submitting your NIN and vehicle documents to continue accepting orders.",
    };
  }

  // 6. Fallback for pending_review / legacy unverified states: honor active 24h review grace if present.
  if (hasActiveReviewGrace) {
    return {
      allowed: true,
      isVerified: false,
      isInGrace: true,
      shouldStartInitialGraceClock: false,
      activeGraceType: "review_24h",
    };
  }

  return {
    allowed: false,
    isVerified: false,
    isInGrace: false,
    shouldStartInitialGraceClock: false,
    errorCode: PROFILE_INCOMPLETE_ACCEPT_BLOCKED,
    reason: "Only active verified drivers can accept trips.",
  };
}

/**
 * Pure state-transition calculator for AI escalation to the Human Review Desk.
 *
 * Enforces the ONE-TIME 24-hour review grace latch:
 * - If `reviewGraceGranted !== true`: grants 24h review grace once (`under_review_grace`).
 * - If `reviewGraceGranted === true`: NEVER grants a second 24h window (`human_review_pending`).
 */
export function computeAiEscalationGraceTransition(
  driverData: Record<string, unknown>,
  nowMs: number = Date.now()
): EscalationGraceTransition {
  const alreadyGranted = driverData.reviewGraceGranted === true;
  if (!alreadyGranted) {
    return {
      verificationStatus: "under_review_grace",
      reviewGraceGranted: true,
      reviewGraceExpiresAtMs: nowMs + REVIEW_GRACE_DURATION_MS,
      grantedNewReviewGrace: true,
    };
  }
  return {
    verificationStatus: "human_review_pending",
    reviewGraceGranted: true,
    reviewGraceExpiresAtMs: null,
    grantedNewReviewGrace: false,
  };
}

/**
 * Builds the atomic driver document update to stamp `firstOrderAcceptedAt` and
 * `initialGraceExpiresAt` (next 00:00 local midnight in the driver's timezone)
 * on the driver's very first accepted order.
 */
export function buildFirstOrderGracePatch(
  driverData: Record<string, unknown>,
  nowDate: Date = new Date()
): {
  timezone: string;
  firstOrderAcceptedAt: FirebaseFirestore.Timestamp;
  initialGraceExpiresAt: FirebaseFirestore.Timestamp;
} {
  const timezone = resolveDriverTimezone(driverData.timezone);
  const nextMidnight = computeNextLocalMidnightUtc(nowDate, timezone);
  return {
    timezone,
    firstOrderAcceptedAt: admin.firestore.Timestamp.fromDate(nowDate),
    initialGraceExpiresAt: admin.firestore.Timestamp.fromDate(nextMidnight),
  };
}

// =============================================================================
// CALLABLE 1: FAST ROADSIDE DRIVER SIGN-UP
// =============================================================================

export interface CompleteRoadsideDriverSignupData {
  driverId?: string;
  firstName: string;
  lastName: string;
  middleName?: string;
  dateOfBirth: string;
  selfieUrl: string;
  vehicleType: string;
  plateNumber: string;
  vehicleFrontPhotoUrl: string;
  vehicleBackPhotoUrl: string;
  timezone?: string;
  phoneNumber?: string;
  make?: string;
  model?: string;
  year?: number;
  color?: string;
  country?: string;
  stateOrRegion?: string;
}

/**
 * Callable: completeRoadsideDriverSignup
 *
 * Server-authoritative fast roadside sign-up:
 * - Validates Google-authenticated driver, 18+ DOB, live selfie, vehicle type,
 *   manual plate number, front & back vehicle/plate photos, and IANA timezone.
 * - Sets `verificationStatus = 'unverified_grace'`.
 * - Does NOT start the midnight grace clock (`firstOrderAcceptedAt = null`,
 *   `initialGraceExpiresAt = null`).
 * - Initializes `reviewGraceGranted = false`, `reviewGraceExpiresAt = null`,
 *   `aiAttemptCount = 0`, `aiVerificationFlags = []`, `aiDetectedIssues = []`.
 * - Creates the driver's initial active vehicle record so they can go online
 *   and accept orders immediately.
 */
export const completeRoadsideDriverSignup = guardedOnCall<CompleteRoadsideDriverSignupData>(
  async (request) => {
    if (!request.auth) {
      throw new HttpsError("unauthenticated", "Authentication required.");
    }
    const uid = request.auth.uid;
    const data = request.data ?? ({} as CompleteRoadsideDriverSignupData);
    const driverId = String(data.driverId ?? "").trim() || uid;
    if (driverId !== uid) {
      throw new HttpsError(
        "permission-denied",
        "Cannot complete roadside onboarding for another driver."
      );
    }

    await requireAccountActive(driverId, "driver");

    const firstName = String(data.firstName ?? "").trim();
    const middleName = String(data.middleName ?? "").trim();
    const lastName = String(data.lastName ?? "").trim();
    const dateOfBirth = String(data.dateOfBirth ?? "").trim();
    const selfieUrl = String(data.selfieUrl ?? "").trim();
    const vehicleType = String(data.vehicleType ?? "").trim().toLowerCase();
    const rawPlate = String(data.plateNumber ?? "").trim();
    const normPlate = normalizeIdentifier("plate_number", rawPlate);
    const vehicleFrontPhotoUrl = String(data.vehicleFrontPhotoUrl ?? "").trim();
    const vehicleBackPhotoUrl = String(data.vehicleBackPhotoUrl ?? "").trim();

    if (!firstName || !lastName) {
      throw new HttpsError("invalid-argument", "First name and last name are required.");
    }
    if (!dateOfBirth) {
      throw new HttpsError("invalid-argument", "Date of birth is required.");
    }
    const dob = new Date(dateOfBirth);
    if (Number.isNaN(dob.getTime())) {
      throw new HttpsError("invalid-argument", "Valid dateOfBirth is required.");
    }
    const nowDate = new Date();
    let age = nowDate.getUTCFullYear() - dob.getUTCFullYear();
    const mDiff = nowDate.getUTCMonth() - dob.getUTCMonth();
    if (mDiff < 0 || (mDiff === 0 && nowDate.getUTCDate() < dob.getUTCDate())) {
      age--;
    }
    if (age < 18) {
      throw new HttpsError(
        "failed-precondition",
        "You must be at least 18 years old to register as a SeSe driver."
      );
    }

    if (!selfieUrl.startsWith("https://") && !selfieUrl.startsWith("gs://")) {
      throw new HttpsError("invalid-argument", "A valid live selfie URL is required.");
    }
    if (!vehicleType) {
      throw new HttpsError("invalid-argument", "Vehicle type is required.");
    }
    if (vehicleType !== "bicycle" && !normPlate) {
      throw new HttpsError(
        "invalid-argument",
        "License plate number is required for motorized vehicles."
      );
    }
    const onboardingCfg = await getDriverOnboardingConfig();
    const isTwoOrThreeWheeler =
      vehicleType === "motorcycle" || vehicleType === "tricycle";
    const requireFrontPhoto =
      vehicleType !== "bicycle" &&
      (!isTwoOrThreeWheeler || onboardingCfg.requireFullInspectionPhotos);
    const hasFrontUrl =
      vehicleFrontPhotoUrl.startsWith("https://") ||
      vehicleFrontPhotoUrl.startsWith("gs://");
    const hasBackUrl =
      vehicleBackPhotoUrl.startsWith("https://") ||
      vehicleBackPhotoUrl.startsWith("gs://");

    if (requireFrontPhoto && (!hasFrontUrl || !hasBackUrl)) {
      throw new HttpsError(
        "invalid-argument",
        "Valid front and back vehicle/plate photo URLs are required."
      );
    }
    if (!requireFrontPhoto && !hasBackUrl && !hasFrontUrl) {
      throw new HttpsError(
        "invalid-argument",
        "A valid rear vehicle/plate photo URL is required."
      );
    }

    if (data.timezone !== undefined && !isValidIanaTimezone(data.timezone)) {
      throw new HttpsError(
        "invalid-argument",
        "Invalid IANA timezone identifier."
      );
    }
    const timezone = resolveDriverTimezone(data.timezone);

    const driverRef = db().collection("drivers").doc(driverId);
    const userRef = db().collection("users").doc(driverId);
    const vehiclesCol = driverRef.collection("vehicles");
    const newVehicleId = vehiclesCol.doc().id;

    let assignedVehicleId = newVehicleId;
    let resolvedStatus: DriverVerificationStatus = "unverified_grace";
    let resolvedTimezone = timezone;
    let clockStarted = false;

    await db().runTransaction(async (tx) => {
      const [driverSnap, userSnap] = await Promise.all([
        tx.get(driverRef),
        tx.get(userRef),
      ]);
      const existing = driverSnap.exists ? (driverSnap.data() ?? {}) : {};

      // Guard: never downgrade an already-verified driver or reset an existing grace clock/latch.
      if (isDriverVerifiedRecord(existing)) {
        throw new HttpsError(
          "failed-precondition",
          "Driver account is already verified."
        );
      }

      const existingVehicleId = String(existing.activeVehicleId ?? "").trim();
      assignedVehicleId = existingVehicleId || newVehicleId;
      const vehicleRef = vehiclesCol.doc(assignedVehicleId);
      const existingVehSnap = existingVehicleId ? await tx.get(vehicleRef) : null;
      const oldPlate = existingVehSnap?.exists
        ? normalizeIdentifier(
            "plate_number",
            String(existingVehSnap.data()?.licensePlate ?? "")
          )
        : "";

      if (normPlate && normPlate !== oldPlate) {
        await assertAndReserveIdentifiersTx({
          tx,
          ownerUid: driverId,
          ownerCollection: "vehicles",
          entityId: assignedVehicleId,
          identifiers: [
            { type: "plate_number", value: normPlate, entityId: assignedVehicleId },
          ],
          oldIdentifiers: oldPlate
            ? [{ type: "plate_number", value: oldPlate, entityId: assignedVehicleId }]
            : [],
        });
      }

      const normPhone = data.phoneNumber
        ? normalizeIdentifier("phone", String(data.phoneNumber))
        : "";
      const oldPhone = String(existing.phoneNumber ?? existing.phone ?? "").trim();
      if (normPhone && normPhone !== oldPhone) {
        await assertAndReserveIdentifiersTx({
          tx,
          ownerUid: driverId,
          ownerCollection: "drivers",
          identifiers: [{ type: "phone", value: normPhone }],
          oldIdentifiers: oldPhone ? [{ type: "phone", value: oldPhone }] : [],
        });
      }

      const nowTs = admin.firestore.FieldValue.serverTimestamp();
      const fullName = [firstName, middleName, lastName].filter(Boolean).join(" ");
      const effectiveEmail = String(
        request.auth?.token.email ??
          (userSnap.exists ? userSnap.data()?.email : "") ??
          existing.email ??
          ""
      ).trim();

      // Preserve existing timezone & grace latch if this driver already started onboarding
      const effectiveTimezone = isValidIanaTimezone(existing.timezone)
        ? existing.timezone
        : timezone;
      const existingReviewGraceGranted = existing.reviewGraceGranted === true;
      const existingFirstOrderAt = existing.firstOrderAcceptedAt ?? null;
      const existingInitialGraceExp = existing.initialGraceExpiresAt ?? null;
      const existingAiAttempts =
        typeof existing.aiAttemptCount === "number" && Number.isFinite(existing.aiAttemptCount)
          ? existing.aiAttemptCount
          : 0;

      // Preserve existing status if already escalated or rejected (prevent bypassing lock via re-signup)
      const prevStatus = String(existing.verificationStatus ?? "").trim().toLowerCase();
      const nextStatus: DriverVerificationStatus =
        prevStatus === "under_review_grace" ||
        prevStatus === "human_review_pending" ||
        prevStatus === "rejected_awaiting_approval"
          ? (prevStatus as DriverVerificationStatus)
          : "unverified_grace";
      resolvedStatus = nextStatus;
      resolvedTimezone = effectiveTimezone;
      clockStarted = existingFirstOrderAt != null;

      tx.set(
        vehicleRef,
        {
          id: assignedVehicleId,
          driverId,
          category: vehicleType,
          vehicleType,
          make: String(data.make ?? "").trim(),
          model: String(data.model ?? "").trim(),
          year:
            typeof data.year === "number" && Number.isFinite(data.year)
              ? data.year
              : nowDate.getUTCFullYear(),
          licensePlate: normPlate,
          plateNumber: normPlate,
          color: String(data.color ?? "").trim(),
          ...(vehicleFrontPhotoUrl
            ? { frontPhotoUrl: vehicleFrontPhotoUrl, vehicleFrontPhotoUrl }
            : {}),
          ...(vehicleBackPhotoUrl
            ? { backPhotoUrl: vehicleBackPhotoUrl, vehicleBackPhotoUrl }
            : {}),
          vehiclePhotoUrl: vehicleFrontPhotoUrl || vehicleBackPhotoUrl,
          documents: {
            ...(existingVehSnap?.exists &&
            existingVehSnap.data()?.documents &&
            typeof existingVehSnap.data()?.documents === "object"
              ? (existingVehSnap.data()?.documents as Record<string, unknown>)
              : {}),
            ...(vehicleFrontPhotoUrl
              ? { "Vehicle Front Photo": vehicleFrontPhotoUrl }
              : {}),
            ...(vehicleBackPhotoUrl
              ? { "Vehicle Back Photo": vehicleBackPhotoUrl }
              : {}),
          },
          verificationStatus: existingVehSnap?.exists
            ? String(existingVehSnap.data()?.verificationStatus ?? "PENDING")
            : "PENDING",
          isVerified: existingVehSnap?.exists
            ? existingVehSnap.data()?.isVerified === true
            : false,
          status: existingVehSnap?.exists
            ? String(existingVehSnap.data()?.status ?? "pending")
            : "pending",
          lifecycleStatus: "ACTIVE",
          isActiveSelected: true,
          roadsideRegistered: true,
          ...(existingVehSnap?.exists ? {} : { createdAt: nowTs }),
          updatedAt: nowTs,
        },
        { merge: true }
      );

      tx.set(
        driverRef,
        {
          driverId,
          firstName,
          middleName,
          lastName,
          fullName,
          ...(effectiveEmail ? { email: effectiveEmail } : {}),
          ...(normPhone
            ? {
                phoneNumber: normPhone,
                phoneNumberE164: normPhone,
                phoneNormalized: normPhone,
              }
            : {}),
          isMinor: false,
          dateOfBirth,
          selfieUrl,
          photoUrl: selfieUrl,
          vehicleType,
          initialVehicleType: vehicleType,
          plateNumber: normPlate,
          activeVehicleId: assignedVehicleId,
          activeVehicleCategory: vehicleType,
          activeVehiclePlateNumber: normPlate,
          vehicleFrontPhotoUrl,
          vehicleBackPhotoUrl,
          ...(data.country ? { country: String(data.country).trim() } : {}),
          ...(data.stateOrRegion
            ? { stateOrRegion: String(data.stateOrRegion).trim() }
            : {}),
          timezone: effectiveTimezone,
          verificationStatus: nextStatus,
          firstOrderAcceptedAt: existingFirstOrderAt,
          initialGraceExpiresAt: existingInitialGraceExp,
          reviewGraceGranted: existingReviewGraceGranted,
          reviewGraceExpiresAt: existing.reviewGraceExpiresAt ?? null,
          aiVerificationFlags: Array.isArray(existing.aiVerificationFlags)
            ? existing.aiVerificationFlags
            : [],
          aiDetectedIssues: Array.isArray(existing.aiDetectedIssues)
            ? existing.aiDetectedIssues
            : [],
          aiAttemptCount: existingAiAttempts,
          rejectionReason: String(existing.rejectionReason ?? ""),
          roadsideOnboardingCompleted: true,
          isProfileVerified: false,
          isVehicleVerified: false,
          canGoOnline: true,
          isActive: true,
          ...(existing.createdAt ? {} : { createdAt: nowTs }),
          updatedAt: nowTs,
        },
        { merge: true }
      );
    });

    // Idempotently credit first-time welcome / instant referral bonus to non-withdrawable Sese Credits.
    try {
      const userSnap = await db().collection("users").doc(driverId).get();
      const referrerUid = String(
        userSnap.data()?.referredBy ?? userSnap.data()?.referrerUid ?? ""
      ).trim();
      await grantSignupBonusesIfEligible({
        uid: driverId,
        role: "driver",
        referrerUid: referrerUid || null,
      });
    } catch (e) {
      console.warn(`completeRoadsideDriverSignup[${driverId}] welcome bonus grant skipped:`, e);
    }

    return {
      success: true,
      driverId,
      vehicleId: assignedVehicleId,
      verificationStatus: resolvedStatus,
      timezone: resolvedTimezone,
      clockStarted,
    };
  }
);

// =============================================================================
// CALLABLE 2: SUBMIT REMAINING VERIFICATION DOCUMENTS (NIN + VEHICLE DOCS)
// =============================================================================

export interface SubmitDriverVerificationDocumentsData {
  driverId?: string;
  idType?: string;
  nationalIdentificationNumber?: string;
  idNumber?: string;
  idFrontUrl?: string;
  idBackUrl?: string;
  idExpiryDate?: string | null;
  driversLicenseNumber?: string;
  driversLicenseFrontUrl?: string;
  driversLicenseBackUrl?: string;
  licenseExpiry?: string | null;
  vehicleId?: string;
  plateNumber?: string;
  vehicleFrontPhotoUrl?: string;
  vehicleBackPhotoUrl?: string;
  vehicleDocuments?: Record<string, string>;
  vehicleDocumentExpiries?: Record<string, string>;
  firstName?: string;
  lastName?: string;
  dateOfBirth?: string;
  phoneNumber?: string;
  email?: string;
  homeAddress?: string;
  residentialAddress?: string;
  selfieUrl?: string;
}

/**
 * Callable: submitDriverVerificationDocuments
 *
 * Handles full document submission (NIN + vehicle documents) and resubmissions
 * after human rejection:
 * 1. Atomically validates state transitions & uniqueness (NIN/ID/plate) inside a
 *    transaction—never resetting `reviewGraceGranted`, `firstOrderAcceptedAt`,
 *    or `initialGraceExpiresAt`.
 * 2. Runs the existing AI verification pipeline immediately:
 *    - Clean 1st or 2nd attempt -> AUTO_APPROVE (`verificationStatus = 'verified'`,
 *      clears all grace restrictions, grants full working access).
 *    - Any unclear/mismatched/incomplete check -> ESCALATE_TO_HUMAN (AI NEVER
 *      rejects), records `aiVerificationFlags` / `aiDetectedIssues`, increments
 *      `aiAttemptCount`, and applies the ONE-TIME 24-hour review grace latch:
 *        - If `reviewGraceGranted == false`: sets `reviewGraceGranted = true`,
 *          `reviewGraceExpiresAt = now + 24h`, `verificationStatus = 'under_review_grace'`.
 *        - If `reviewGraceGranted == true`: does NOT grant a second 24h grace;
 *          sets `reviewGraceExpiresAt = null`, `verificationStatus = 'human_review_pending'`.
 */
export const submitDriverVerificationDocuments =
  guardedOnCall<SubmitDriverVerificationDocumentsData>(async (request) => {
    if (!request.auth) {
      throw new HttpsError("unauthenticated", "Authentication required.");
    }
    const uid = request.auth.uid;
    const data = request.data ?? ({} as SubmitDriverVerificationDocumentsData);
    const driverId = String(data.driverId ?? "").trim() || uid;
    if (driverId !== uid) {
      throw new HttpsError(
        "permission-denied",
        "Cannot submit verification documents for another driver."
      );
    }

    await requireAccountActive(driverId, "driver");

    const onboardingCfg = await getDriverOnboardingConfig();
    const driverRef = db().collection("drivers").doc(driverId);

    // 1. Transactional validation, identifier reservation, and staging
    await db().runTransaction(async (tx) => {
      const driverSnap = await tx.get(driverRef);
      const isNewDriverDoc = !driverSnap.exists;
      const existing = driverSnap.exists ? (driverSnap.data() ?? {}) : {};
      if (driverSnap.exists && isDriverVerifiedRecord(existing)) {
        throw new HttpsError(
          "failed-precondition",
          "Driver account is already verified."
        );
      }

      const prevStatus = String(existing.verificationStatus ?? "")
        .trim()
        .toLowerCase();
      // Prevent spam re-submission while already under active review grace or pending_review
      if (prevStatus === "pending_review") {
        throw new HttpsError(
          "failed-precondition",
          "Your documents are already being evaluated. Please wait a moment."
        );
      }

      const idTypeStr = String(
        data.idType ?? existing.idType ?? "NIN"
      ).trim();
      const rawNin = String(
        data.nationalIdentificationNumber ??
          data.idNumber ??
          existing.nationalIdentificationNumber ??
          existing.idNumber ??
          ""
      ).trim();
      const normNin = rawNin ? normalizeIdentifier("nin", rawNin) : "";

      const idEntry = rawNin ? mapIdTypeToIdentifier(idTypeStr, rawNin) : null;
      const oldIdEntry = mapIdTypeToIdentifier(
        String(existing.idType ?? ""),
        String(existing.idNumber ?? existing.nationalIdentificationNumber ?? "")
      );

      if (!idEntry) {
        throw new HttpsError(
          "invalid-argument",
          "A valid Government ID / NIN number is required."
        );
      }

      const effectiveIdFront = String(
        data.idFrontUrl ?? existing.idFrontUrl ?? ""
      ).trim();
      const effectiveIdBack = String(
        data.idBackUrl ?? existing.idBackUrl ?? ""
      ).trim();
      if (!effectiveIdFront) {
        throw new HttpsError(
          "invalid-argument",
          "A clear front photo of your Government ID is required."
        );
      }
      if (onboardingCfg.requireIdBackPhoto && !effectiveIdBack) {
        throw new HttpsError(
          "invalid-argument",
          "A clear back photo of your Government ID is required."
        );
      }
      if (
        onboardingCfg.requireSeparateDriverLicense &&
        !isDriversLicenseIdType(idTypeStr)
      ) {
        const effLicNo = String(
          data.driversLicenseNumber ??
            existing.driversLicenseNumber ??
            existing.licenseNo ??
            ""
        ).trim();
        const effLicFront = String(
          data.driversLicenseFrontUrl ?? existing.driversLicenseFrontUrl ?? ""
        ).trim();
        const effLicBack = String(
          data.driversLicenseBackUrl ?? existing.driversLicenseBackUrl ?? ""
        ).trim();
        if (!effLicNo || !effLicFront || !effLicBack) {
          throw new HttpsError(
            "invalid-argument",
            "Driver's License number and front/back photos are required."
          );
        }
      }

      const identifiers: IdentifierEntry[] = [idEntry];
      const oldIdentifiers: IdentifierEntry[] = oldIdEntry ? [oldIdEntry] : [];

      const rawPhone = String(data.phoneNumber ?? "").trim();
      const oldRawPhone = String(existing.phoneNumber ?? "").trim();
      const normPhone = rawPhone ? normalizeIdentifier("phone", rawPhone) : "";
      const oldNormPhone = oldRawPhone
        ? normalizeIdentifier("phone", oldRawPhone)
        : "";
      if (normPhone) {
        identifiers.push({ type: "phone", value: normPhone });
        if (oldNormPhone && oldNormPhone !== normPhone) {
          oldIdentifiers.push({ type: "phone", value: oldNormPhone });
        }
      }

      const rawEmail = String(data.email ?? "").trim();
      const oldRawEmail = String(existing.email ?? "").trim();
      const normEmail = rawEmail ? normalizeIdentifier("email", rawEmail) : "";
      const oldNormEmail = oldRawEmail
        ? normalizeIdentifier("email", oldRawEmail)
        : "";
      if (normEmail) {
        identifiers.push({ type: "email", value: normEmail });
        if (oldNormEmail && oldNormEmail !== normEmail) {
          oldIdentifiers.push({ type: "email", value: oldNormEmail });
        }
      }

      await assertAndReserveIdentifiersTx({
        tx,
        ownerUid: driverId,
        ownerCollection: "drivers",
        identifiers,
        oldIdentifiers,
      });

      const targetVehicleId = String(
        data.vehicleId ?? existing.activeVehicleId ?? ""
      ).trim();
      const rawPlate = String(
        data.plateNumber ??
          existing.plateNumber ??
          existing.activeVehiclePlateNumber ??
          ""
      ).trim();
      const normPlate = rawPlate ? normalizeIdentifier("plate_number", rawPlate) : "";

      if (targetVehicleId) {
        const vehRef = driverRef.collection("vehicles").doc(targetVehicleId);
        const vehSnap = await tx.get(vehRef);
        if (vehSnap.exists) {
          const vehData = vehSnap.data() ?? {};
          const oldVehPlate = normalizeIdentifier(
            "plate_number",
            String(vehData.licensePlate ?? vehData.plateNumber ?? "")
          );
          if (normPlate && normPlate !== oldVehPlate) {
            await assertAndReserveIdentifiersTx({
              tx,
              ownerUid: driverId,
              ownerCollection: "vehicles",
              entityId: targetVehicleId,
              identifiers: [
                { type: "plate_number", value: normPlate, entityId: targetVehicleId },
              ],
              oldIdentifiers: oldVehPlate
                ? [{ type: "plate_number", value: oldVehPlate, entityId: targetVehicleId }]
                : [],
            });
          }

          const existingDocs =
            vehData.documents && typeof vehData.documents === "object"
              ? (vehData.documents as Record<string, unknown>)
              : {};
          const mergedDocs: Record<string, unknown> = {
            ...existingDocs,
            ...(data.vehicleDocuments && typeof data.vehicleDocuments === "object"
              ? data.vehicleDocuments
              : {}),
            ...(data.vehicleFrontPhotoUrl
              ? { "Vehicle Front Photo": String(data.vehicleFrontPhotoUrl).trim() }
              : {}),
            ...(data.vehicleBackPhotoUrl
              ? { "Vehicle Back Photo": String(data.vehicleBackPhotoUrl).trim() }
              : {}),
          };

          const existingExpiries =
            vehData.documentExpiries && typeof vehData.documentExpiries === "object"
              ? (vehData.documentExpiries as Record<string, unknown>)
              : {};
          const mergedExpiries: Record<string, unknown> = {
            ...existingExpiries,
            ...(data.vehicleDocumentExpiries &&
            typeof data.vehicleDocumentExpiries === "object"
              ? data.vehicleDocumentExpiries
              : {}),
          };

          tx.set(
            vehRef,
            {
              ...(normPlate ? { licensePlate: normPlate, plateNumber: normPlate } : {}),
              ...(data.vehicleFrontPhotoUrl
                ? {
                    frontPhotoUrl: String(data.vehicleFrontPhotoUrl).trim(),
                    vehicleFrontPhotoUrl: String(data.vehicleFrontPhotoUrl).trim(),
                  }
                : {}),
              ...(data.vehicleBackPhotoUrl
                ? {
                    backPhotoUrl: String(data.vehicleBackPhotoUrl).trim(),
                    vehicleBackPhotoUrl: String(data.vehicleBackPhotoUrl).trim(),
                  }
                : {}),
              documents: mergedDocs,
              documentExpiries: mergedExpiries,
              updatedAt: admin.firestore.FieldValue.serverTimestamp(),
            },
            { merge: true }
          );
        }
      }

      const nowTs = admin.firestore.FieldValue.serverTimestamp();
      const firstName = String(data.firstName ?? existing.firstName ?? "").trim();
      const lastName = String(data.lastName ?? existing.lastName ?? "").trim();
      const middleName = String(existing.middleName ?? "").trim();
      const fullName = [firstName, middleName, lastName].filter(Boolean).join(" ");

      const addressStr = String(
        data.homeAddress ?? data.residentialAddress ?? ""
      ).trim();
      const phoneStr = String(data.phoneNumber ?? "").trim();
      const emailStr = String(data.email ?? "").trim();

      const driverUpdate: Record<string, unknown> = {
        ...(isNewDriverDoc
          ? {
              uid: driverId,
              role: "driver",
              isActive: false,
              canGoOnline: false,
              isProfileVerified: false,
              isVehicleVerified: false,
              createdAt: nowTs,
            }
          : {}),
        firstName,
        lastName,
        ...(fullName ? { fullName } : {}),
        ...(data.dateOfBirth ? { dateOfBirth: String(data.dateOfBirth).trim() } : {}),
        ...(addressStr
          ? { homeAddress: addressStr, residentialAddress: addressStr }
          : {}),
        ...(phoneStr ? { phoneNumber: phoneStr } : {}),
        ...(emailStr ? { email: emailStr } : {}),
        ...(data.selfieUrl
          ? {
              selfieUrl: String(data.selfieUrl).trim(),
              photoUrl: String(data.selfieUrl).trim(),
            }
          : {}),
        idType: idTypeStr,
        idNumber: rawNin,
        ...(normNin ? { nationalIdentificationNumber: normNin } : {}),
        ...(data.idFrontUrl ? { idFrontUrl: String(data.idFrontUrl).trim() } : {}),
        ...(data.idBackUrl ? { idBackUrl: String(data.idBackUrl).trim() } : {}),
        ...(data.idExpiryDate ? { idExpiryDate: String(data.idExpiryDate).trim() } : {}),
        ...(data.driversLicenseNumber
          ? {
              driversLicenseNumber: String(data.driversLicenseNumber).trim().toUpperCase(),
              licenseNo: String(data.driversLicenseNumber).trim().toUpperCase(),
            }
          : {}),
        ...(data.driversLicenseFrontUrl
          ? {
              driversLicenseFrontUrl: String(data.driversLicenseFrontUrl).trim(),
              driverLicenseUrl: String(data.driversLicenseFrontUrl).trim(),
            }
          : {}),
        ...(data.driversLicenseBackUrl
          ? {
              driversLicenseBackUrl: String(data.driversLicenseBackUrl).trim(),
            }
          : {}),
        ...(data.licenseExpiry ? { licenseExpiry: String(data.licenseExpiry).trim() } : {}),
        ...(normPlate
          ? {
              plateNumber: normPlate,
              activeVehiclePlateNumber: normPlate,
            }
          : {}),
        ...(data.vehicleFrontPhotoUrl
          ? { vehicleFrontPhotoUrl: String(data.vehicleFrontPhotoUrl).trim() }
          : {}),
        ...(data.vehicleBackPhotoUrl
          ? { vehicleBackPhotoUrl: String(data.vehicleBackPhotoUrl).trim() }
          : {}),
        // Transition to pending_review so AI pipeline evaluates this submission.
        // CRITICAL: Never reset reviewGraceGranted, firstOrderAcceptedAt, or initialGraceExpiresAt!
        // Mark aiDirectPipelineInFlight so the Firestore trigger skips duplicate concurrent execution.
        verificationStatus: "pending_review",
        isPendingReview: true,
        aiDirectPipelineInFlight: true,
        submittedAt: nowTs,
        updatedAt: nowTs,
      };

      tx.set(driverRef, driverUpdate, { merge: true });
    });

    // 2. Run existing AI verification pipeline immediately & return structured outcome
    let outcome: Awaited<ReturnType<typeof runDriverAiVerificationPipeline>> = null;
    try {
      const freshSnap = await driverRef.get();
      const freshData = (freshSnap.data() ?? {}) as Record<string, unknown>;
      outcome = await runDriverAiVerificationPipeline(driverId, freshData);
    } finally {
      try {
        await driverRef.set(
          { aiDirectPipelineInFlight: admin.firestore.FieldValue.delete() },
          { merge: true }
        );
      } catch (_) {}
    }

    const postSnap = await driverRef.get();
    const postData = (postSnap.data() ?? {}) as Record<string, unknown>;

    return {
      success: true,
      decision: outcome?.decision ?? "ESCALATE_TO_HUMAN",
      verificationStatus: String(postData.verificationStatus ?? "human_review_pending"),
      verificationReasonCode: String(
        outcome?.reasonCode ?? postData.verificationReasonCode ?? ""
      ),
      rejectionReason: String(
        outcome?.rejectionReason ?? postData.rejectionReason ?? ""
      ),
      aiEscalationReason: String(postData.aiEscalationReason ?? ""),
      reviewGraceGranted: postData.reviewGraceGranted === true,
      reviewGraceExpiresAt:
        parseServerTimestampMs(postData.reviewGraceExpiresAt),
      aiAttemptCount: Number(postData.aiAttemptCount ?? 0),
      aiVerificationFlags: Array.isArray(postData.aiVerificationFlags)
        ? postData.aiVerificationFlags
        : [],
    };
  });

// Re-export helpers for unit tests and cross-module usage
export {
  AiVerificationConfig,
  AiModelRawOutput,
  detectPendingSubmission,
  enforceAiVerificationGuardrails,
  getUnifiedAiSettings,
};
