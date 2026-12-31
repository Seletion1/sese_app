/**
 * uniqueIdentifiers.ts — Strict Uniqueness Enforcement & Duplicate-Prevention Engine.
 *
 * Implements a server-side uniqueness index / lookup collection in Firestore
 * (`unique_identifiers/{identifierHash}`) to instantly verify uniqueness across
 * collections without performing costly, slow full-table scans.
 *
 * Supported sensitive identifier types:
 *   - phone: Customer, driver, and staff contact phone numbers
 *   - email: Gmail / Googlemail and standard email addresses (with dot & alias canonicalization)
 *   - nin: Nigerian National Identity Number (11 digits)
 *   - bvn: Nigerian Bank Verification Number (11 digits)
 *   - passport: International Passport numbers
 *   - plate_number: Vehicle and motorcycle license plate numbers
 *   - drivers_license: Official driver's license numbers
 *
 * Architecture:
 *   1. O(1) Key Lookup: Document ID is a deterministic SHA-256 hash of `type:normalized_value`.
 *      This guarantees privacy for sensitive PII (NIN/BVN never appear in cleartext keys/URLs).
 *   2. Zero-Trust Transactional Guarantees: All checks and reservation writes happen
 *      inside Firestore atomic transactions (`runTransaction`), strictly adhering to
 *      "all reads before all writes" ordering.
 *   3. Duplicate Rejection: Any attempt to register an already-bound identifier under a
 *      different user UID or vehicle immediately throws HttpsError('already-exists')
 *      with a human-friendly message.
 */

import * as crypto from "crypto";
import * as admin from "firebase-admin";
import { HttpsError } from "firebase-functions/v2/https";
import { requireAccountActive, guardedOnCall, hubAdminOnCall } from "./accountGuard";
import { assertHubStaffOrAdmin } from "./verification";
import { writeOperationalAuditLog } from "./auditLogs";
import { grantSignupBonusesIfEligible } from "./welcomeBonuses";

const db = () => admin.firestore();

export type IdentifierType =
  | "phone"
  | "email"
  | "nin"
  | "bvn"
  | "passport"
  | "plate_number"
  | "drivers_license"
  | "voters_card"
  | "government_id";

/** Maps user-selected ID document types cleanly into canonical identifier types. */
export function mapIdTypeToIdentifier(
  idType: string | undefined | null,
  idNumber: string | undefined | null
): IdentifierEntry | null {
  const num = String(idNumber ?? "").trim();
  if (!num) return null;
  const t = String(idType ?? "").trim().toLowerCase();
  if (t.includes("nin") || t.includes("national")) {
    return { type: "nin", value: num };
  }
  if (t.includes("bvn")) {
    return { type: "bvn", value: num };
  }
  if (t.includes("passport")) {
    return { type: "passport", value: num };
  }
  if (t.includes("license") || t.includes("licence")) {
    return { type: "drivers_license", value: num };
  }
  if (t.includes("voter")) {
    return { type: "voters_card", value: num };
  }
  return { type: "government_id", value: num };
}

export interface UniqueIdentifierDoc {
  identifierHash: string;
  identifierType: IdentifierType;
  maskedValue: string;
  ownerUid: string;
  ownerCollection: "users" | "drivers" | "hub_staff" | "vehicles";
  entityId: string;
  createdAt: admin.firestore.FieldValue;
  updatedAt: admin.firestore.FieldValue;
}

export interface IdentifierEntry {
  type: IdentifierType;
  value: string;
  entityId?: string;
}

export interface PreparedIdentifier {
  type: IdentifierType;
  normalized: string;
  hash: string;
  masked: string;
  ref: admin.firestore.DocumentReference;
  entityId?: string;
}

// ── 1. Normalization & Hashing ───────────────────────────────────────────────

/**
 * Normalizes sensitive credentials into canonical comparable strings.
 *
 * - phone: E.164 international format without spaces/dashes (e.g., `080...` -> `+23480...`).
 * - email: Lowercase, trimmed. Gmail addresses have dots removed and `+alias` suffixes stripped.
 * - nin / bvn: Pure numeric digits.
 * - passport / plate_number / drivers_license: Uppercase alphanumeric with all symbols/spaces stripped.
 */
export function normalizeIdentifier(type: IdentifierType, raw: string): string {
  if (!raw) return "";
  const trimmed = raw.trim();

  switch (type) {
    case "phone": {
      let cleaned = trimmed.replace(/[^\d+]/g, "");
      if (cleaned.startsWith("0") && cleaned.length >= 10) {
        cleaned = "+234" + cleaned.substring(1);
      } else if (cleaned.startsWith("234")) {
        cleaned = "+" + cleaned;
      } else if (!cleaned.startsWith("+") && cleaned.length > 0) {
        cleaned = "+" + cleaned;
      }
      return cleaned;
    }

    case "email": {
      const lower = trimmed.toLowerCase();
      const atIdx = lower.indexOf("@");
      if (atIdx === -1) return lower;
      const user = lower.substring(0, atIdx);
      const domain = lower.substring(atIdx + 1);

      if (domain === "gmail.com" || domain === "googlemail.com") {
        // Strip dots and remove +aliases before @ (e.g. m.bamiduro+ride -> mbamiduro)
        const cleanUser = user.replace(/\./g, "").split("+")[0];
        return `${cleanUser}@gmail.com`;
      }
      return `${user}@${domain}`;
    }

    case "nin":
    case "bvn":
      return trimmed.replace(/\D/g, "");

    case "passport":
    case "plate_number":
    case "drivers_license":
    case "voters_card":
    case "government_id":
      return trimmed.toUpperCase().replace(/[^A-Z0-9]/g, "");

    default:
      return trimmed;
  }
}

/**
 * Computes deterministic SHA-256 hash for Firestore doc ID.
 */
export function hashIdentifier(type: IdentifierType, normalized: string): string {
  return crypto
    .createHash("sha256")
    .update(`${type.toLowerCase()}:${normalized}`)
    .digest("hex");
}

/**
 * Produces safe masked representations for user-friendly error messages and audit logs.
 */
export function maskIdentifier(type: IdentifierType, value: string): string {
  const norm = normalizeIdentifier(type, value);
  if (!norm) return "••••";

  switch (type) {
    case "phone": {
      if (norm.length > 6) {
        return norm.slice(0, 4) + "••••••" + norm.slice(-2);
      }
      return norm.slice(0, 2) + "••••";
    }

    case "email": {
      const atIdx = norm.indexOf("@");
      if (atIdx === -1) return "••••";
      const u = norm.substring(0, atIdx);
      const d = norm.substring(atIdx + 1);
      const maskedUser = u.length > 1 ? u[0] + "••••" : "••••";
      return `${maskedUser}@${d}`;
    }

    case "nin":
    case "bvn": {
      if (norm.length >= 4) {
        return "•••••••" + norm.slice(-4);
      }
      return "••••";
    }

    case "plate_number": {
      if (norm.length > 4) {
        return norm.slice(0, 3) + "•••" + norm.slice(-2);
      }
      return norm.slice(0, 2) + "•••";
    }

    case "passport":
    case "drivers_license":
    case "voters_card":
    case "government_id": {
      if (norm.length > 4) {
        return norm.slice(0, 2) + "••••" + norm.slice(-2);
      }
      return norm.slice(0, 2) + "••••";
    }

    default:
      return "••••";
  }
}

/**
 * Formats a secure, generic feedback message for uniqueness conflicts without
 * leaking which field collided, account existence, or any masked PII.
 */
export function getConflictErrorMessage(
  _type?: IdentifierType,
  _masked?: string
): string {
  return "Check your documents and try again";
}

/**
 * Prepares and deduplicates entries before checking against Firestore.
 */
export function prepareIdentifiers(
  entries: IdentifierEntry[]
): PreparedIdentifier[] {
  const result: PreparedIdentifier[] = [];
  const seenHashes = new Set<string>();

  for (const entry of entries) {
    if (!entry.value || !entry.value.trim()) continue;
    const normalized = normalizeIdentifier(entry.type, entry.value);
    if (!normalized) continue;
    const hash = hashIdentifier(entry.type, normalized);
    if (seenHashes.has(hash)) continue;
    seenHashes.add(hash);

    result.push({
      type: entry.type,
      normalized,
      hash,
      masked: maskIdentifier(entry.type, normalized),
      ref: db().collection("unique_identifiers").doc(hash),
      entityId: entry.entityId,
    });
  }
  return result;
}

// ── 2. Atomic Transaction Execution ──────────────────────────────────────────

export interface AssertAndReserveParams {
  tx: admin.firestore.Transaction;
  ownerUid: string;
  ownerCollection: "users" | "drivers" | "hub_staff" | "vehicles";
  entityId?: string;
  identifiers: IdentifierEntry[];
  oldIdentifiers?: IdentifierEntry[];
}

/**
 * Atomic Transaction Guard:
 * 1. Executes all reads for uniqueness lookup documents.
 * 2. Validates that no identifier is owned by a different user/entity.
 * 3. Queues transaction writes to register new unique mappings and clean up old ones.
 */
export async function assertAndReserveIdentifiersTx(
  params: AssertAndReserveParams
): Promise<void> {
  const { tx, ownerUid, ownerCollection, identifiers, oldIdentifiers = [] } = params;
  const prepared = prepareIdentifiers(identifiers);
  const oldPrepared = prepareIdentifiers(oldIdentifiers);

  // ── STEP 1: ALL READS FIRST ────────────────────────────────────────────────
  const snapshots = await Promise.all(prepared.map((p) => tx.get(p.ref)));

  // ── STEP 2: VERIFICATION & CONFLICT DETECTION ──────────────────────────────
  for (let i = 0; i < prepared.length; i++) {
    const p = prepared[i];
    const snap = snapshots[i];

    if (snap.exists) {
      const data = snap.data() as Partial<UniqueIdentifierDoc>;
      const existingOwnerUid = String(data.ownerUid ?? "");
      const existingEntityId = String(data.entityId ?? "");

      if (existingOwnerUid && existingOwnerUid !== ownerUid) {
        throw new HttpsError("already-exists", getConflictErrorMessage(p.type, p.masked));
      }

      // Plate numbers must be unique across all vehicles even within the same driver fleet
      if (p.type === "plate_number") {
        const targetEntity = p.entityId ?? params.entityId ?? ownerUid;
        if (existingEntityId && existingEntityId !== targetEntity) {
          throw new HttpsError("already-exists", getConflictErrorMessage(p.type, p.masked));
        }
      }
    }
  }

  // ── STEP 3: ALL WRITES AFTER READS ────────────────────────────────────────
  const now = admin.firestore.FieldValue.serverTimestamp();
  const newHashes = new Set(prepared.map((p) => p.hash));

  // Write new / updated entries
  for (let i = 0; i < prepared.length; i++) {
    const p = prepared[i];
    const snap = snapshots[i];
    const targetEntityId = p.entityId ?? params.entityId ?? ownerUid;

    tx.set(
      p.ref,
      {
        identifierHash: p.hash,
        identifierType: p.type,
        maskedValue: p.masked,
        ownerUid,
        ownerCollection,
        entityId: targetEntityId,
        updatedAt: now,
        createdAt: snap.exists ? (snap.data()?.createdAt ?? now) : now,
      },
      { merge: true }
    );
  }

  // Delete retired identifiers that are no longer present in the updated profile/vehicle
  for (const oldP of oldPrepared) {
    if (!newHashes.has(oldP.hash)) {
      tx.delete(oldP.ref);
    }
  }
}

// ── 3. Callable: checkIdentifierAvailability ─────────────────────────────────

interface CheckAvailabilityData {
  type: IdentifierType;
  value: string;
}

/**
 * Sliding-window rate limiter per UID for identifier availability lookups.
 */
interface IdentifierRateLimitBucket {
  timestamps: number[];
}
const identifierRateLimits = new Map<string, IdentifierRateLimitBucket>();
const IDENTIFIER_RATE_LIMIT_WINDOW_MS = 60 * 1000; // 1 minute
const IDENTIFIER_MAX_REQUESTS_PER_WINDOW = 30; // Max 30 requests/minute per UID

export function checkIdentifierRateLimit(uid: string): void {
  const now = Date.now();
  const bucket = identifierRateLimits.get(uid) ?? { timestamps: [] };
  const validTimestamps = bucket.timestamps.filter(
    (t) => now - t < IDENTIFIER_RATE_LIMIT_WINDOW_MS
  );
  if (validTimestamps.length >= IDENTIFIER_MAX_REQUESTS_PER_WINDOW) {
    throw new HttpsError(
      "resource-exhausted",
      "Too many identifier availability checks. Please wait a moment."
    );
  }
  validTimestamps.push(now);
  identifierRateLimits.set(uid, { timestamps: validTimestamps });

  if (identifierRateLimits.size > 10000) {
    for (const [key, val] of identifierRateLimits.entries()) {
      if (
        val.timestamps.length === 0 ||
        now - val.timestamps[val.timestamps.length - 1] > IDENTIFIER_RATE_LIMIT_WINDOW_MS
      ) {
        identifierRateLimits.delete(key);
      }
    }
  }
}

/**
 * Callable: checkIdentifierAvailability
 * Fast O(1) pre-flight check for mobile and hub registration/editing forms.
 */
export const checkIdentifierAvailability = guardedOnCall<CheckAvailabilityData>(
  async (request) => {
    if (!request.auth) {
      throw new HttpsError(
        "unauthenticated",
        "Authentication required to check identifier availability."
      );
    }

    const callerUid = request.auth.uid;
    checkIdentifierRateLimit(callerUid);

    const { type, value } = request.data ?? {};
    if (!type || !value) {
      throw new HttpsError("invalid-argument", "type and value are required.");
    }

    const normalized = normalizeIdentifier(type, value);
    if (!normalized) {
      return { available: true, maskedValue: "••••" };
    }

    const isSensitiveType =
      type === "nin" ||
      type === "bvn" ||
      type === "passport" ||
      type === "drivers_license";

    if (isSensitiveType) {
      if (type === "nin" || type === "bvn") {
        if (!/^\d{11}$/.test(normalized)) {
          throw new HttpsError(
            "invalid-argument",
            `${type.toUpperCase()} must be exactly 11 digits.`
          );
        }
      } else if (type === "passport" || type === "drivers_license") {
        if (normalized.length < 6 || normalized.length > 20) {
          throw new HttpsError(
            "invalid-argument",
            `Invalid ${type} format.`
          );
        }
      }
    }

    const hash = hashIdentifier(type, normalized);
    const snap = await db().collection("unique_identifiers").doc(hash).get();
    const masked = maskIdentifier(type, normalized);

    if (!snap.exists) {
      return { available: true, maskedValue: masked };
    }

    const data = snap.data() ?? {};
    const ownerUid = String(data.ownerUid ?? "");

    if (ownerUid === callerUid) {
      return { available: true, selfOwned: true, maskedValue: masked };
    }

    // Never leak maskedValue, account existence, or colliding field name
    return {
      available: false,
      selfOwned: false,
      message: getConflictErrorMessage(),
    };
  }
);

// ── 4. Callable: registerUser ────────────────────────────────────────────────

export interface RegisterUserData {
  fullName: string;
  phoneNumber: string;
  email?: string;
  role?: "customer" | "driver" | "both";
  reserveOnly?: boolean;
  address?: string;
  ninNumber?: string;
  bvn?: string;
  passportNumber?: string;
  idType?: string;
  idNumber?: string;
  dateOfBirth?: string;
  gender?: string;
  occupation?: string;
  orgName?: string;
}

/**
 * Callable: registerUser
 * Atomically verifies and reserves user credentials in `unique_identifiers` while creating `users/{uid}`.
 */
export const registerUser = guardedOnCall<RegisterUserData>(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Authentication required to register user profile.");
  }

  const uid = request.auth.uid;
  const data = request.data ?? {};
  const fullName = String(data.fullName ?? "").trim();
  const rawPhone = String(data.phoneNumber ?? "").trim();
  const rawEmail = data.email ? String(data.email).trim() : "";
  const role = data.role === "driver" || data.role === "both" ? data.role : "customer";
  const reserveOnly = data.reserveOnly === true;

  if (!reserveOnly && !fullName) {
    throw new HttpsError("invalid-argument", "Full name is required.");
  }
  if (!rawPhone && !rawEmail) {
    throw new HttpsError("invalid-argument", "Phone number or email is required.");
  }

  const normPhone = rawPhone ? normalizeIdentifier("phone", rawPhone) : "";
  const normEmail = rawEmail ? normalizeIdentifier("email", rawEmail) : "";

  // Build list of unique identifiers to check and reserve
  const identifiers: IdentifierEntry[] = [];
  if (normPhone) {
    identifiers.push({ type: "phone", value: normPhone });
  }
  if (normEmail) {
    identifiers.push({ type: "email", value: normEmail });
  }
  if (data.ninNumber) {
    identifiers.push({ type: "nin", value: data.ninNumber });
  }
  if (data.bvn) {
    identifiers.push({ type: "bvn", value: data.bvn });
  }
  if (data.passportNumber) {
    identifiers.push({ type: "passport", value: data.passportNumber });
  }
  const mappedId = mapIdTypeToIdentifier(data.idType, data.idNumber);
  if (mappedId) {
    identifiers.push(mappedId);
  }

  const ownerCollection = role === "driver" ? "drivers" : "users";

  await db().runTransaction(async (tx) => {
    const userRef = db().collection("users").doc(uid);
    const driverRef = db().collection("drivers").doc(uid);
    const targetRef = ownerCollection === "drivers" ? driverRef : userRef;
    const targetSnap = await tx.get(targetRef);

    // Extract previous identifiers if target doc already existed
    const oldIdentifiers: IdentifierEntry[] = [];
    if (targetSnap.exists) {
      const old = targetSnap.data() ?? {};
      const oldPhone = String(old.phoneNumber ?? old.phone ?? "").trim();
      if (oldPhone) oldIdentifiers.push({ type: "phone", value: oldPhone });
      const oldEmail = String(old.email ?? "").trim();
      if (oldEmail) oldIdentifiers.push({ type: "email", value: oldEmail });
      if (old.ninNumber) oldIdentifiers.push({ type: "nin", value: String(old.ninNumber) });
      if (old.bvn) oldIdentifiers.push({ type: "bvn", value: String(old.bvn) });
      if (old.passportNumber) oldIdentifiers.push({ type: "passport", value: String(old.passportNumber) });
      const oldMapped = mapIdTypeToIdentifier(old.idType as string, old.idNumber as string);
      if (oldMapped) oldIdentifiers.push(oldMapped);
    }

    // Uniqueness reservation (reads uniqueness records, verifies, queues writes)
    await assertAndReserveIdentifiersTx({
      tx,
      ownerUid: uid,
      ownerCollection,
      identifiers,
      oldIdentifiers,
    });

    if (reserveOnly) {
      return;
    }

    const now = admin.firestore.FieldValue.serverTimestamp();
    const isNew = !targetSnap.exists;
    const nameParts = fullName.split(/\s+/).filter(Boolean);
    const derivedFirstName = nameParts[0] ?? "";
    const derivedLastName =
      nameParts.length >= 2 ? nameParts[nameParts.length - 1] : "";
    const derivedMiddleName =
      nameParts.length >= 3 ? nameParts.slice(1, -1).join(" ") : "";
    const residentialAddress = String(data.address ?? "").trim();
    const normNin = data.ninNumber ? normalizeIdentifier("nin", data.ninNumber) : "";

    tx.set(
      userRef,
      {
        uid,
        firstName: derivedFirstName,
        middleName: derivedMiddleName,
        lastName: derivedLastName,
        fullName,
        ...(normPhone ? { phoneNumber: normPhone, phoneNumberE164: normPhone } : {}),
        ...(normEmail ? { email: normEmail } : {}),
        role,
        residentialAddress,
        ...(normNin ? { nationalIdentificationNumber: normNin } : {}),
        ...(data.bvn ? { bvn: normalizeIdentifier("bvn", data.bvn) } : {}),
        ...(data.passportNumber ? { passportNumber: normalizeIdentifier("passport", data.passportNumber) } : {}),
        ...(data.dateOfBirth ? { dateOfBirth: data.dateOfBirth } : {}),
        ...(data.gender ? { gender: data.gender } : {}),
        ...(data.occupation ? { occupation: data.occupation } : {}),
        ...(data.orgName ? { orgName: data.orgName } : {}),
        updatedAt: now,
        ...(isNew
          ? {
              createdAt: now,
              verificationStatus: "unverified",
              customerVerificationStatus: "unverified",
              isPendingReview: false,
              isProfileVerified: false,
              isVerifiedCustomer: false,
            }
          : {}),
      },
      { merge: true }
    );

    if (role === "driver" || role === "both") {
      tx.set(
        driverRef,
        {
          driverId: uid,
          firstName: derivedFirstName,
          middleName: derivedMiddleName,
          lastName: derivedLastName,
          fullName,
          ...(normPhone ? { phoneNumber: normPhone, phoneNumberE164: normPhone } : {}),
          ...(normEmail ? { email: normEmail, normalizedEmail: normEmail } : {}),
          updatedAt: now,
          ...(isNew
            ? {
                createdAt: now,
                verificationStatus: "unverified",
                isPendingReview: false,
                isProfileVerified: false,
                isVehicleVerified: false,
                canGoOnline: false,
                isActive: false,
              }
            : {}),
        },
        { merge: true }
      );
    }
  });

  if (!reserveOnly) {
    try {
      const userSnap = await db().collection("users").doc(uid).get();
      const referrerUid = String(
        userSnap.data()?.referredBy ?? userSnap.data()?.referrerUid ?? ""
      ).trim();
      await grantSignupBonusesIfEligible({
        uid,
        role: role === "driver" ? "driver" : "customer",
        referrerUid: referrerUid || null,
      });
    } catch (e) {
      console.warn(`registerUser[${uid}] welcome bonus grant skipped:`, e);
    }
  }

  return {
    success: true,
    uid,
    message: "User profile registered successfully.",
  };
});

// ── 5. Callable: updateProfile ───────────────────────────────────────────────

export interface UpdateProfileData {
  firstName?: string;
  middleName?: string;
  lastName?: string;
  fullName?: string;
  phoneNumber?: string;
  secondaryPhoneNumber?: string;
  secondaryPhone?: string;
  email?: string;
  residentialAddress?: string;
  address?: string;
  nationalIdentificationNumber?: string;
  ninNumber?: string;
  bvn?: string;
  passportNumber?: string;
  idType?: string;
  idNumber?: string;
  dateOfBirth?: string;
  gender?: string;
  occupation?: string;
  orgName?: string;
  photoUrl?: string;
  resubmit?: boolean;
  kycData?: Record<string, any>;
}

/**
 * Callable: updateProfile
 * Atomically validates any changed sensitive credentials, releases retired identifiers,
 * and updates user/driver profile records.
 */
export const updateProfile = guardedOnCall<UpdateProfileData>(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Authentication required to update profile.");
  }
  const uid = request.auth.uid;
  await requireAccountActive(uid);

  const data = request.data ?? {};
  let stagedProfileEdit = false;

  await db().runTransaction(async (tx) => {
    const userRef = db().collection("users").doc(uid);
    const driverRef = db().collection("drivers").doc(uid);
    const [userSnap, driverSnap] = await Promise.all([
      tx.get(userRef),
      tx.get(driverRef),
    ]);
    const current = userSnap.exists ? (userSnap.data() ?? {}) : {};

    const isVerifiedAccount =
      current.isVerifiedCustomer === true ||
      current.isProfileVerified === true ||
      current.customerVerificationStatus === "verified" ||
      current.verificationStatus === "approved";

    const existingNinVal = String(
      current.nationalIdentificationNumber ?? current.ninNumber ?? ""
    ).trim();
    const existingBvnVal = String(current.bvn ?? "").trim();
    const existingPassportVal = String(current.passportNumber ?? "").trim();
    const existingIdNumVal = String(
      current.idNumber ?? current.kycData?.idNumber ?? ""
    ).trim();

    const incomingNinInput = data.nationalIdentificationNumber ?? data.ninNumber;
    const modifyingLockedIdentity =
      (incomingNinInput !== undefined && existingNinVal.length > 0) ||
      (data.bvn !== undefined && existingBvnVal.length > 0) ||
      (data.passportNumber !== undefined && existingPassportVal.length > 0) ||
      ((data.idNumber !== undefined || data.idType !== undefined) &&
        existingIdNumVal.length > 0);

    if (isVerifiedAccount && modifyingLockedIdentity) {
      throw new HttpsError(
        "failed-precondition",
        "Verified identity documents are locked. Contact support or release the document before replacing it."
      );
    }

    const tokenEmailRaw = String(request.auth?.token.email ?? "").trim();
    const normTokenEmail = tokenEmailRaw
      ? normalizeIdentifier("email", tokenEmailRaw)
      : "";

    const targetPhone =
      data.phoneNumber !== undefined
        ? normalizeIdentifier("phone", data.phoneNumber)
        : (current.phoneNumber ?? "");
    const targetEmail =
      data.email !== undefined
        ? normalizeIdentifier("email", data.email)
        : (current.email ?? "");
    if (
      data.email !== undefined &&
      targetEmail &&
      normTokenEmail &&
      targetEmail !== normTokenEmail &&
      request.auth?.token.email_verified !== true
    ) {
      throw new HttpsError(
        "permission-denied",
        "Verify your account email before linking or changing your email address."
      );
    }

    const targetNin =
      incomingNinInput !== undefined
        ? normalizeIdentifier("nin", incomingNinInput)
        : existingNinVal;
    const targetBvn = data.bvn !== undefined ? normalizeIdentifier("bvn", data.bvn) : (current.bvn ?? "");
    const targetPassport = data.passportNumber !== undefined ? normalizeIdentifier("passport", data.passportNumber) : (current.passportNumber ?? "");

    const newIdentifiers: IdentifierEntry[] = [];
    const oldIdentifiers: IdentifierEntry[] = [];

    // Track old vs new
    if (targetPhone) newIdentifiers.push({ type: "phone", value: targetPhone });
    if (current.phoneNumber) oldIdentifiers.push({ type: "phone", value: current.phoneNumber });

    if (targetEmail) newIdentifiers.push({ type: "email", value: targetEmail });
    if (current.email) oldIdentifiers.push({ type: "email", value: current.email });

    if (targetNin) newIdentifiers.push({ type: "nin", value: targetNin });
    if (existingNinVal) oldIdentifiers.push({ type: "nin", value: existingNinVal });

    if (targetBvn) newIdentifiers.push({ type: "bvn", value: targetBvn });
    if (current.bvn) oldIdentifiers.push({ type: "bvn", value: current.bvn });

    if (targetPassport) newIdentifiers.push({ type: "passport", value: targetPassport });
    if (current.passportNumber) oldIdentifiers.push({ type: "passport", value: current.passportNumber });

    // Track old KYC ID if previously recorded
    const prevMappedId = mapIdTypeToIdentifier(
      (current.idType ?? current.kycData?.idType) as string | undefined,
      (current.idNumber ?? current.kycData?.idNumber) as string | undefined
    );
    if (prevMappedId) {
      oldIdentifiers.push(prevMappedId);
    }

    // Handle KYC doc number update if present
    const nextMappedId = mapIdTypeToIdentifier(
      data.idType ?? (current.idType as string | undefined),
      data.idNumber ?? (current.idNumber as string | undefined)
    );
    if (nextMappedId) {
      newIdentifiers.push(nextMappedId);
    }

    // Perform atomic verification & reservation
    await assertAndReserveIdentifiersTx({
      tx,
      ownerUid: uid,
      ownerCollection: "users",
      identifiers: newIdentifiers,
      oldIdentifiers,
    });

    const now = admin.firestore.FieldValue.serverTimestamp();
    const updates: Record<string, any> = {
      updatedAt: now,
    };

    const incomingFirst = data.firstName !== undefined ? String(data.firstName).trim() : undefined;
    const incomingMiddle = data.middleName !== undefined ? String(data.middleName).trim() : undefined;
    const incomingLast = data.lastName !== undefined ? String(data.lastName).trim() : undefined;
    if (incomingFirst !== undefined) updates.firstName = incomingFirst;
    if (incomingMiddle !== undefined) updates.middleName = incomingMiddle;
    if (incomingLast !== undefined) updates.lastName = incomingLast;

    const computedFullName =
      incomingFirst !== undefined || incomingMiddle !== undefined || incomingLast !== undefined
        ? [
            incomingFirst ?? String(current.firstName ?? "").trim(),
            incomingMiddle ?? String(current.middleName ?? "").trim(),
            incomingLast ?? String(current.lastName ?? "").trim(),
          ]
            .filter(Boolean)
            .join(" ")
        : data.fullName
          ? data.fullName.trim()
          : "";
    if (computedFullName) updates.fullName = computedFullName;

    if (data.phoneNumber) {
      updates.phoneNumber = targetPhone;
      updates.phoneNumberE164 = targetPhone;
    }
    const rawSecPhone = data.secondaryPhoneNumber ?? data.secondaryPhone;
    if (rawSecPhone !== undefined) {
      updates.secondaryPhoneNumber = String(rawSecPhone ?? "").trim();
    }
    if (data.email !== undefined) updates.email = targetEmail;
    const rawAddress = data.residentialAddress ?? data.address;
    if (rawAddress !== undefined) {
      updates.residentialAddress = String(rawAddress).trim();
    }
    const rawNin = data.nationalIdentificationNumber ?? data.ninNumber;
    if (rawNin !== undefined) {
      updates.nationalIdentificationNumber = normalizeIdentifier("nin", rawNin);
    }
    if (data.bvn !== undefined) updates.bvn = targetBvn;
    if (data.passportNumber !== undefined) updates.passportNumber = targetPassport;
    if (data.dateOfBirth !== undefined) updates.dateOfBirth = data.dateOfBirth;
    if (data.gender !== undefined) updates.gender = data.gender;
    if (data.occupation !== undefined) updates.occupation = data.occupation;
    if (data.orgName !== undefined) updates.orgName = data.orgName;
    const incomingPhotoUrl =
      data.photoUrl !== undefined ? String(data.photoUrl).trim() : undefined;
    const existingUserPhoto = String(
      current.photoUrl ?? current.photoURL ?? ""
    ).trim();
    if (incomingPhotoUrl) {
      if (current.isPendingPhotoReview === true) {
        throw new HttpsError(
          "failed-precondition",
          "Your profile photo update is currently pending Hub approval."
        );
      }

      const photoCooldownMs = 180 * 24 * 60 * 60 * 1000;
      const hasApprovedPhoto =
        Boolean(current.lastPhotoApprovedAt) ||
        (existingUserPhoto.length > 0 && isVerifiedAccount);
      const rawLastPhotoTs =
        current.lastPhotoApprovedAt ??
        (hasApprovedPhoto
          ? (current.verificationReviewedAt ??
              current.profileApprovedAt ??
              current.reviewedAt)
          : null);
      if (rawLastPhotoTs && typeof rawLastPhotoTs.toMillis === "function") {
        const elapsedMs = Date.now() - rawLastPhotoTs.toMillis();
        if (elapsedMs < photoCooldownMs) {
          const daysLeft = Math.max(
            1,
            Math.ceil((photoCooldownMs - elapsedMs) / (24 * 60 * 60 * 1000))
          );
          throw new HttpsError(
            "failed-precondition",
            `Profile photo can only be changed once every 6 months. Next update available in ${daysLeft} day${daysLeft === 1 ? "" : "s"}.`
          );
        }
      }

      // Every photo addition or change requires Hub approval before going live.
      updates.pendingPhotoUrl = incomingPhotoUrl;
      updates.isPendingPhotoReview = true;
      updates.photoVerificationStatus = "pending_review";
      updates.photoRejectionReason = "";
      updates.photoResubmittedAt = now;
    }

    const canResubmit =
      data.resubmit === true &&
      (current.verificationStatus === "rejected" ||
        current.customerVerificationStatus === "rejected" ||
        !isVerifiedAccount);
    if (canResubmit) {
      updates.verificationStatus = "pending_review";
      updates.customerVerificationStatus = "pending_review";
      updates.isPendingReview = true;
      updates.isProfileVerified = false;
      updates.isVerifiedCustomer = false;
      updates.rejectionReason = "";
      updates.kycRejectionReason = "";
      updates.kycSubmittedAt = now;
      updates.submittedAt = now;
    }
    if (data.kycData && typeof data.kycData === "object") {
      // Merge with existing kycData so updating DOB/address/orgName never
      // clobbers verified KYC document URLs or ID metadata.
      const existingKyc =
        current.kycData && typeof current.kycData === "object"
          ? current.kycData
          : {};
      updates.kycData = { ...existingKyc, ...data.kycData };
    }

    if (isVerifiedAccount && data.resubmit !== true) {
      // Verified accounts NEVER overwrite their live approved profile directly.
      // Stage changed profile fields into `pendingProfileUpdates` for Hub review.
      const candidateFields: Record<string, any> = {};
      if (incomingFirst !== undefined) candidateFields.firstName = incomingFirst;
      if (incomingMiddle !== undefined) candidateFields.middleName = incomingMiddle;
      if (incomingLast !== undefined) candidateFields.lastName = incomingLast;
      if (computedFullName) candidateFields.fullName = computedFullName;
      if (data.phoneNumber) candidateFields.phoneNumber = targetPhone;
      if (rawSecPhone !== undefined) {
        candidateFields.secondaryPhoneNumber = String(rawSecPhone ?? "").trim();
      }
      if (data.email !== undefined) candidateFields.email = targetEmail;
      if (rawAddress !== undefined) {
        candidateFields.residentialAddress = String(rawAddress).trim();
      }
      if (rawNin !== undefined) {
        candidateFields.nationalIdentificationNumber = normalizeIdentifier("nin", rawNin);
      }
      if (data.dateOfBirth !== undefined) candidateFields.dateOfBirth = data.dateOfBirth;
      if (data.gender !== undefined) candidateFields.gender = data.gender;
      if (data.occupation !== undefined) candidateFields.occupation = data.occupation;
      if (data.orgName !== undefined) candidateFields.orgName = data.orgName;

      const diffFields: Record<string, any> = {};
      for (const [k, v] of Object.entries(candidateFields)) {
        const prev = String(current[k] ?? "").trim();
        const next = String(v ?? "").trim();
        if (next !== prev) {
          diffFields[k] = v;
        }
      }

      const stagedUserUpdates: Record<string, any> = { updatedAt: now };
      if (updates.pendingPhotoUrl) {
        stagedUserUpdates.pendingPhotoUrl = updates.pendingPhotoUrl;
        stagedUserUpdates.isPendingPhotoReview = true;
        stagedUserUpdates.photoVerificationStatus = "pending_review";
        stagedUserUpdates.photoRejectionReason = "";
        stagedUserUpdates.photoResubmittedAt = now;
      }
      if (Object.keys(diffFields).length > 0) {
        const existingPending =
          current.pendingProfileUpdates &&
          typeof current.pendingProfileUpdates === "object"
            ? current.pendingProfileUpdates
            : {};
        const mergedPending = {
          ...existingPending,
          ...diffFields,
        };
        stagedUserUpdates.pendingProfileUpdates = mergedPending;
        stagedUserUpdates.pendingProfileChanges = mergedPending;
        stagedUserUpdates.isPendingProfileUpdate = true;
        stagedUserUpdates.hasPendingProfileUpdate = true;
        stagedUserUpdates.hasPendingProfileEdit = true;
        stagedUserUpdates.pendingUpdateStatus = "pending";
        stagedUserUpdates.profileUpdateSubmittedAt = now;
        stagedUserUpdates.profileUpdateRejectionReason = "";
        stagedProfileEdit = true;
      }

      if (userSnap.exists) {
        tx.update(userRef, stagedUserUpdates);
      } else {
        tx.set(userRef, { ...stagedUserUpdates, createdAt: now }, { merge: true });
      }

      const role = String(current.role ?? "");
      const isDriverAccount =
        driverSnap.exists || role === "driver" || role === "both";
      if (isDriverAccount && Object.keys(diffFields).length > 0) {
        const existingDriverPending =
          driverSnap.exists &&
          driverSnap.data()?.pendingProfileUpdates &&
          typeof driverSnap.data()?.pendingProfileUpdates === "object"
            ? driverSnap.data()?.pendingProfileUpdates
            : {};
        const mergedDriverPending = {
          ...existingDriverPending,
          ...diffFields,
        };
        tx.set(
          driverRef,
          {
            pendingProfileUpdates: mergedDriverPending,
            pendingProfileChanges: mergedDriverPending,
            isPendingProfileUpdate: true,
            hasPendingProfileUpdate: true,
            hasPendingProfileEdit: true,
            pendingUpdateStatus: "pending",
            profileUpdateSubmittedAt: now,
            profileUpdateRejectionReason: "",
            updatedAt: now,
          },
          { merge: true }
        );
      }
      if (Object.keys(diffFields).length > 0) {
        const reqRef = db().collection("profile_edit_requests").doc(uid);
        const existingUserPending =
          stagedUserUpdates.pendingProfileUpdates ?? diffFields;
        tx.set(
          reqRef,
          {
            requestId: uid,
            userId: uid,
            userRole: isDriverAccount ? "driver" : "customer",
            customerId: String(current.sequentialId ?? "").trim(),
            driverId: String(driverSnap.data()?.sequentialId ?? "").trim(),
            userName: String(
              current.fullName ?? computedFullName ?? current.displayName ?? "SeSe User"
            ).trim(),
            status: "pending",
            changes: existingUserPending,
            submittedAt: now,
            updatedAt: now,
          },
          { merge: true }
        );
      }
      return;
    }

    if (userSnap.exists) {
      tx.update(userRef, updates);
    } else {
      tx.set(userRef, { ...updates, createdAt: now }, { merge: true });
    }

    // Sync canonical contact/name fields to driver doc whenever a driver profile exists
    // (covers dual-role users whose users/{uid}.role is still "customer").
    const role = String(current.role ?? "");
    if (driverSnap.exists || role === "driver" || role === "both") {
      const driverUpdates: Record<string, any> = { updatedAt: now };
      if (incomingFirst !== undefined) driverUpdates.firstName = incomingFirst;
      if (incomingMiddle !== undefined) driverUpdates.middleName = incomingMiddle;
      if (incomingLast !== undefined) driverUpdates.lastName = incomingLast;
      if (computedFullName) driverUpdates.fullName = computedFullName;
      if (data.phoneNumber) {
        driverUpdates.phoneNumber = targetPhone;
        driverUpdates.phoneNumberE164 = targetPhone;
      }
      if (rawSecPhone !== undefined) {
        driverUpdates.secondaryPhoneNumber = String(rawSecPhone ?? "").trim();
      }
      if (data.email !== undefined) driverUpdates.email = targetEmail;
      if (rawAddress !== undefined && String(rawAddress).trim()) {
        driverUpdates.residentialAddress = String(rawAddress).trim();
      }
      if (data.dateOfBirth !== undefined && String(data.dateOfBirth).trim()) {
        driverUpdates.dateOfBirth = String(data.dateOfBirth).trim();
      }
      if (rawNin !== undefined && String(rawNin).trim()) {
        driverUpdates.nationalIdentificationNumber = normalizeIdentifier("nin", rawNin);
      }
      tx.set(driverRef, driverUpdates, { merge: true });
    }
  });

  return {
    success: true,
    uid,
    staged: stagedProfileEdit,
    message: stagedProfileEdit
      ? "Your profile changes have been submitted for SeseHub approval. Your existing approved profile remains live until reviewed."
      : "Profile updated successfully with verified credentials.",
  };
});

// ── 6. Callable: registerVehicle ─────────────────────────────────────────────

export interface RegisterVehicleData {
  driverId: string;
  category: string;
  make: string;
  model: string;
  year: number;
  licensePlate: string;
  color: string;
  documents?: Record<string, string>;
  documentExpiries?: Record<string, string>;
  tier?: string;
}

/**
 * Callable: registerVehicle
 * Atomically verifies license plate uniqueness and registers a new vehicle in PENDING status.
 */
export const registerVehicle = guardedOnCall<RegisterVehicleData>(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Authentication required to register vehicle.");
  }

  const callerUid = request.auth.uid;
  const data = request.data ?? {};
  const driverId = String(data.driverId ?? "").trim() || callerUid;

  // Authorization: Driver registering their own vehicle, or verified Hub Admin staff
  if (driverId !== callerUid) {
    await assertHubStaffOrAdmin(request.auth);
  }

  await requireAccountActive(driverId, "driver");

  const category = String(data.category ?? "car").toLowerCase();
  const rawPlate = String(data.licensePlate ?? "").trim();
  const normPlate = normalizeIdentifier("plate_number", rawPlate);

  // Bicycles don't carry license plates in Nigeria; all motorized vehicles require one
  if (category !== "bicycle" && !normPlate) {
    throw new HttpsError("invalid-argument", "License plate number is required for motorized vehicles.");
  }

  const vCol = db().collection("drivers").doc(driverId).collection("vehicles");
  const vehicleId = vCol.doc().id;

  await db().runTransaction(async (tx) => {
    const driverRef = db().collection("drivers").doc(driverId);
    const driverSnap = await tx.get(driverRef);
    if (!driverSnap.exists) {
      throw new HttpsError("not-found", "Driver profile not found.");
    }

    if (normPlate) {
      // Uniqueness check: ensure plate is not registered to another vehicle in the entire fleet
      await assertAndReserveIdentifiersTx({
        tx,
        ownerUid: driverId,
        ownerCollection: "vehicles",
        entityId: vehicleId,
        identifiers: [{ type: "plate_number", value: normPlate, entityId: vehicleId }],
      });
    }

    const now = admin.firestore.FieldValue.serverTimestamp();
    const vRef = vCol.doc(vehicleId);

    // Single source of truth: vehicles/{vehicleId}
    tx.set(vRef, {
      id: vehicleId,
      driverId,
      category,
      make: data.make ?? "",
      model: data.model ?? "",
      year: data.year ?? new Date().getFullYear(),
      licensePlate: normPlate,
      color: data.color ?? "",
      tier: data.tier ?? null,
      verificationStatus: "PENDING",
      isVerified: false,
      status: "pending",
      lifecycleStatus: "ACTIVE",
      isActiveSelected: false,
      documents: data.documents ?? {},
      documentExpiries: data.documentExpiries ?? {},
      createdAt: now,
      updatedAt: now,
    });

    // Update root driver doc status
    tx.set(
      driverRef,
      {
        vehicleStatus: "pending_verification",
        isPendingReview: true,
        updatedAt: now,
      },
      { merge: true }
    );
  });

  return {
    success: true,
    driverId,
    vehicleId,
    licensePlate: normPlate,
    message: "Vehicle registered successfully and submitted for hub verification.",
  };
});

export interface ResubmitVehicleData extends RegisterVehicleData {
  vehicleId: string;
}

/**
 * Callable: resubmitVehicle
 * Atomically enforces plate-number uniqueness (releasing the vehicle's old
 * plate if edited) and moves a rejected/edited vehicle back to PENDING status.
 */
export const resubmitVehicle = guardedOnCall<ResubmitVehicleData>(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Authentication required to resubmit vehicle.");
  }

  const callerUid = request.auth.uid;
  const data = request.data ?? ({} as ResubmitVehicleData);
  const driverId = String(data.driverId ?? "").trim() || callerUid;
  const vehicleId = String(data.vehicleId ?? "").trim();

  if (!vehicleId) {
    throw new HttpsError("invalid-argument", "vehicleId is required.");
  }

  if (driverId !== callerUid) {
    await assertHubStaffOrAdmin(request.auth);
  }

  await requireAccountActive(driverId, "driver");

  const category = String(data.category ?? "car").toLowerCase();
  const rawPlate = String(data.licensePlate ?? "").trim();
  const normPlate = normalizeIdentifier("plate_number", rawPlate);

  if (category !== "bicycle" && !normPlate) {
    throw new HttpsError("invalid-argument", "License plate number is required for motorized vehicles.");
  }

  const driverRef = db().collection("drivers").doc(driverId);
  const vRef = driverRef.collection("vehicles").doc(vehicleId);

  await db().runTransaction(async (tx) => {
    const vSnap = await tx.get(vRef);
    if (!vSnap.exists) {
      throw new HttpsError("not-found", "Vehicle not found.");
    }
    const oldData = vSnap.data() ?? {};
    const oldPlate = normalizeIdentifier(
      "plate_number",
      String(oldData.licensePlate ?? oldData.plateNumber ?? "")
    );

    const identifiers: IdentifierEntry[] = [];
    const oldIdentifiers: IdentifierEntry[] = [];
    if (normPlate) {
      identifiers.push({ type: "plate_number", value: normPlate, entityId: vehicleId });
    }
    if (oldPlate) {
      oldIdentifiers.push({ type: "plate_number", value: oldPlate, entityId: vehicleId });
    }

    await assertAndReserveIdentifiersTx({
      tx,
      ownerUid: driverId,
      ownerCollection: "vehicles",
      entityId: vehicleId,
      identifiers,
      oldIdentifiers,
    });

    const now = admin.firestore.FieldValue.serverTimestamp();
    tx.set(
      vRef,
      {
        id: vehicleId,
        driverId,
        category,
        make: data.make ?? oldData.make ?? "",
        model: data.model ?? oldData.model ?? "",
        year: data.year ?? oldData.year ?? new Date().getFullYear(),
        licensePlate: normPlate,
        color: data.color ?? oldData.color ?? "",
        tier: data.tier ?? oldData.tier ?? null,
        verificationStatus: "PENDING",
        isVerified: false,
        status: "pending",
        rejectionReason: admin.firestore.FieldValue.delete(),
        documents: data.documents ?? oldData.documents ?? {},
        documentExpiries: data.documentExpiries ?? oldData.documentExpiries ?? {},
        updatedAt: now,
      },
      { merge: true }
    );

    tx.set(
      driverRef,
      {
        vehicleStatus: "pending_verification",
        isPendingReview: true,
        updatedAt: now,
      },
      { merge: true }
    );
  });

  return {
    success: true,
    driverId,
    vehicleId,
    licensePlate: normPlate,
    message: "Vehicle resubmitted successfully for verification.",
  };
});

const ACTIVE_TRIP_STATUSES_FOR_RELEASE = [
  "SEARCHING_DRIVER",
  "WAITING_FOR_ACCEPTANCE",
  "MARKETPLACE_OPEN",
  "MARKETPLACE_LIST",
  "DRIVER_ACCEPTED",
  "DRIVER_ARRIVING",
  "DRIVER_ARRIVED",
  "IN_PROGRESS",
];

/**
 * Callable: releaseIdentifier
 * Allows ONLY the verified, recently-authenticated current owner to explicitly
 * release/unlink an identifier (phone, email, government ID, or vehicle plate)
 * so another account may subsequently register it.
 */
export const releaseIdentifier = guardedOnCall<{
  type: IdentifierType;
  value: string;
}>(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Authentication required.");
  }
  const uid = request.auth.uid;
  await requireAccountActive(uid);

  const authTimeSec = Number(request.auth.token.auth_time ?? 0);
  const ageSec = Date.now() / 1000 - authTimeSec;
  if (!Number.isFinite(ageSec) || ageSec < 0 || ageSec > 15 * 60) {
    throw new HttpsError(
      "unauthenticated",
      "Please sign in again recently before releasing a verified identifier."
    );
  }

  const rawType = String(request.data?.type ?? "").trim() as IdentifierType;
  const rawValue = String(request.data?.value ?? "").trim();
  const validTypes: IdentifierType[] = [
    "phone",
    "email",
    "nin",
    "bvn",
    "passport",
    "plate_number",
    "drivers_license",
    "voters_card",
    "government_id",
  ];
  if (!validTypes.includes(rawType) || !rawValue) {
    throw new HttpsError("invalid-argument", "Valid identifier type and value are required.");
  }

  const normalized = normalizeIdentifier(rawType, rawValue);
  if (!normalized) {
    throw new HttpsError("invalid-argument", "Valid identifier value is required.");
  }

  // Prevent releasing the email/phone still pinned on the caller's active Firebase Auth token.
  if (rawType === "email") {
    const authEmail = String(request.auth.token.email ?? "").trim();
    if (authEmail && normalizeIdentifier("email", authEmail) === normalized) {
      throw new HttpsError(
        "failed-precondition",
        "Unlink or change your primary sign-in email before releasing it."
      );
    }
  } else if (rawType === "phone") {
    const authPhone = String(request.auth.token.phone_number ?? "").trim();
    if (authPhone && normalizeIdentifier("phone", authPhone) === normalized) {
      throw new HttpsError(
        "failed-precondition",
        "Unlink or change your primary sign-in phone number before releasing it."
      );
    }
  } else if (rawType === "plate_number") {
    const activeTrips = await db()
      .collection("trips")
      .where("driver.driverId", "==", uid)
      .where("status", "in", ACTIVE_TRIP_STATUSES_FOR_RELEASE)
      .limit(1)
      .get();
    if (!activeTrips.empty) {
      throw new HttpsError(
        "failed-precondition",
        "Cannot release a vehicle plate while you have an active trip in progress."
      );
    }
  }

  const hash = hashIdentifier(rawType, normalized);
  const idRef = db().collection("unique_identifiers").doc(hash);

  await db().runTransaction(async (tx) => {
    const idSnap = await tx.get(idRef);
    if (!idSnap.exists) {
      throw new HttpsError("not-found", "Identifier binding was not found.");
    }
    const idData = idSnap.data() ?? {};
    if (String(idData.ownerUid ?? "") !== uid) {
      throw new HttpsError(
        "permission-denied",
        "Only the current owner can release or unlink this identifier."
      );
    }

    const entityId = String(idData.entityId ?? "").trim();
    const userRef = db().collection("users").doc(uid);
    const driverRef = db().collection("drivers").doc(uid);
    const [userSnap, driverSnap] = await Promise.all([
      tx.get(userRef),
      tx.get(driverRef),
    ]);

    const now = admin.firestore.FieldValue.serverTimestamp();
    if (rawType === "plate_number" && entityId) {
      const vehicleRef = driverRef.collection("vehicles").doc(entityId);
      const vehicleSnap = await tx.get(vehicleRef);
      if (vehicleSnap.exists) {
        const vData = vehicleSnap.data() ?? {};
        if (vData.isActiveSelected === true && driverSnap.data()?.isOnline === true) {
          throw new HttpsError(
            "failed-precondition",
            "Go offline or switch your active vehicle before releasing its plate."
          );
        }
        tx.delete(vehicleRef);
      }
    }

    const fieldClear: Record<string, unknown> = { updatedAt: now };
    if (rawType === "phone") {
      fieldClear.phoneNumber = admin.firestore.FieldValue.delete();
      fieldClear.phoneNumberE164 = admin.firestore.FieldValue.delete();
      fieldClear.phone = admin.firestore.FieldValue.delete();
    } else if (rawType === "email") {
      fieldClear.email = admin.firestore.FieldValue.delete();
      fieldClear.normalizedEmail = admin.firestore.FieldValue.delete();
    } else if (rawType === "nin") {
      fieldClear.ninNumber = admin.firestore.FieldValue.delete();
      fieldClear.idNumber = admin.firestore.FieldValue.delete();
    } else if (rawType === "bvn") {
      fieldClear.bvn = admin.firestore.FieldValue.delete();
    } else if (rawType === "passport") {
      fieldClear.passportNumber = admin.firestore.FieldValue.delete();
      fieldClear.idNumber = admin.firestore.FieldValue.delete();
    } else if (
      rawType === "drivers_license" ||
      rawType === "voters_card" ||
      rawType === "government_id"
    ) {
      fieldClear.idNumber = admin.firestore.FieldValue.delete();
      fieldClear.idType = admin.firestore.FieldValue.delete();
    }

    if (userSnap.exists) {
      tx.update(userRef, fieldClear);
    }
    if (driverSnap.exists) {
      tx.update(driverRef, fieldClear);
    }

    tx.delete(idRef);
  });

  return {
    success: true,
    type: rawType,
    message: "Identifier unlinked and released successfully.",
  };
});

/**
 * Callable: releaseVehicle
 * Allows a driver (when offline with no active trips) to remove an unused vehicle
 * and release its license plate reservation in `unique_identifiers`.
 */
export const releaseVehicle = guardedOnCall<{ vehicleId: string }>(
  async (request) => {
    if (!request.auth) {
      throw new HttpsError("unauthenticated", "Authentication required.");
    }
    const uid = request.auth.uid;
    await requireAccountActive(uid, "driver");

    const vehicleId = String(request.data?.vehicleId ?? "").trim();
    if (!vehicleId) {
      throw new HttpsError("invalid-argument", "vehicleId is required.");
    }

    const activeTrips = await db()
      .collection("trips")
      .where("driver.driverId", "==", uid)
      .where("status", "in", ACTIVE_TRIP_STATUSES_FOR_RELEASE)
      .limit(1)
      .get();
    if (!activeTrips.empty) {
      throw new HttpsError(
        "failed-precondition",
        "Complete or cancel your active trip before removing a vehicle."
      );
    }

    const driverRef = db().collection("drivers").doc(uid);
    const vehicleRef = driverRef.collection("vehicles").doc(vehicleId);

    await db().runTransaction(async (tx) => {
      const [driverSnap, vehicleSnap] = await Promise.all([
        tx.get(driverRef),
        tx.get(vehicleRef),
      ]);
      if (!vehicleSnap.exists) {
        throw new HttpsError("not-found", "Vehicle was not found.");
      }
      const vData = vehicleSnap.data() ?? {};
      if (String(vData.driverId ?? uid) !== uid) {
        throw new HttpsError(
          "permission-denied",
          "You can only remove vehicles owned by your account."
        );
      }
      if (vData.isActiveSelected === true && driverSnap.data()?.isOnline === true) {
        throw new HttpsError(
          "failed-precondition",
          "Go offline before removing your currently active vehicle."
        );
      }

      const rawPlate = String(vData.licensePlate ?? "").trim();
      if (rawPlate) {
        const normPlate = normalizeIdentifier("plate_number", rawPlate);
        if (normPlate) {
          const plateRef = db()
            .collection("unique_identifiers")
            .doc(hashIdentifier("plate_number", normPlate));
          const plateSnap = await tx.get(plateRef);
          if (plateSnap.exists && String(plateSnap.data()?.ownerUid ?? "") === uid) {
            tx.delete(plateRef);
          }
        }
      }

      tx.delete(vehicleRef);
      if (driverSnap.exists && driverSnap.data()?.activeVehicleId === vehicleId) {
        tx.update(driverRef, {
          activeVehicleId: admin.firestore.FieldValue.delete(),
          activePlateNumber: admin.firestore.FieldValue.delete(),
          activeVehicleCategory: admin.firestore.FieldValue.delete(),
          activeVehicleTier: admin.firestore.FieldValue.delete(),
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        });
      }
    });

    return {
      success: true,
      vehicleId,
      message: "Vehicle removed and license plate released.",
    };
  }
);

export interface SubmitDriverOnboardingData {
  driverId?: string;
  firstName: string;
  lastName: string;
  phone: string;
  dateOfBirth: string;
  gender: string;
  country: string;
  stateOrRegion?: string | null;
  homeAddress: string;
  latitude: number;
  longitude: number;
  idType: string;
  idNumber: string;
  driversLicenseNumber?: string;
  vehicleType?: string;
  idExpiryDate?: string | null;
  idFrontUrl: string;
  idBackUrl: string;
  selfieUrl: string;
  kinName: string;
  kinRelationship: string;
  kinPhone: string;
  kinAddress?: string;
}

/**
 * Callable: submitDriverOnboarding
 * Atomically enforces uniqueness on phone + government ID (NIN, BVN, Passport,
 * Driver's License, Voter's Card) before saving driver onboarding KYC.
 */
export const submitDriverOnboarding = guardedOnCall<SubmitDriverOnboardingData>(
  async (request) => {
    if (!request.auth) {
      throw new HttpsError("unauthenticated", "Authentication required.");
    }
    const uid = request.auth.uid;
    const data = request.data ?? ({} as SubmitDriverOnboardingData);
    const driverId = String(data.driverId ?? "").trim() || uid;
    if (driverId !== uid) {
      throw new HttpsError("permission-denied", "Cannot submit onboarding for another driver.");
    }
    await requireAccountActive(driverId, "driver");

    // Server-side 18+ age verification for Driver / Commercial Partner accounts
    if (data.dateOfBirth) {
      const dob = new Date(String(data.dateOfBirth));
      if (!Number.isNaN(dob.getTime())) {
        const now = new Date();
        let age = now.getUTCFullYear() - dob.getUTCFullYear();
        const mDiff = now.getUTCMonth() - dob.getUTCMonth();
        if (mDiff < 0 || (mDiff === 0 && now.getUTCDate() < dob.getUTCDate())) {
          age--;
        }
        if (age < 18) {
          throw new HttpsError(
            "failed-precondition",
            "You must be at least 18 years old to register or verify a Driver / Commercial Partner account."
          );
        }
      }
    }

    const normPhone = normalizeIdentifier("phone", String(data.phone ?? ""));
    const idEntry = mapIdTypeToIdentifier(data.idType, data.idNumber);
    if (!normPhone) {
      throw new HttpsError("invalid-argument", "Phone number is required.");
    }
    if (!idEntry) {
      throw new HttpsError("invalid-argument", "Government ID type and number are required.");
    }

    const identifiers: IdentifierEntry[] = [
      { type: "phone", value: normPhone },
      idEntry,
    ];

    const driverRef = db().collection("drivers").doc(driverId);
    const userRef = db().collection("users").doc(driverId);

    await db().runTransaction(async (tx) => {
      const [driverSnap, userSnap] = await Promise.all([
        tx.get(driverRef),
        tx.get(userRef),
      ]);
      const old = driverSnap.exists ? driverSnap.data() ?? {} : {};
      const oldIdentifiers: IdentifierEntry[] = [];
      const oldPhone = String(old.phoneNumber ?? old.phone ?? "").trim();
      if (oldPhone) oldIdentifiers.push({ type: "phone", value: oldPhone });
      const oldId = mapIdTypeToIdentifier(old.idType as string, old.idNumber as string);
      if (oldId) oldIdentifiers.push(oldId);

      await assertAndReserveIdentifiersTx({
        tx,
        ownerUid: driverId,
        ownerCollection: "drivers",
        identifiers,
        oldIdentifiers,
      });

      const firstName = String(data.firstName ?? "").trim();
      const middleName = String((data as any).middleName ?? "").trim();
      const lastName = String(data.lastName ?? "").trim();
      const fullName = [firstName, middleName, lastName].filter(Boolean).join(" ");
      const nowServerTs = admin.firestore.FieldValue.serverTimestamp();
      const nowIso = new Date().toISOString();
      const idTypeStr = String(data.idType ?? "").trim();
      const isLicense = idTypeStr.toLowerCase().includes("license");
      const isNin = idTypeStr.toLowerCase().includes("nin") || idTypeStr.toLowerCase().includes("national");
      const rawIdNum = String(data.idNumber ?? "").trim();
      const residentialAddress = String((data as any).residentialAddress ?? data.homeAddress ?? "").trim();
      const normNin = isNin && rawIdNum
        ? normalizeIdentifier("nin", rawIdNum)
        : ((data as any).nationalIdentificationNumber
            ? normalizeIdentifier("nin", String((data as any).nationalIdentificationNumber))
            : "");

      const effectiveDriverEmail = String(
        request.auth?.token.email ??
          (userSnap.exists ? userSnap.data()?.email : "") ??
          old.email ??
          ""
      ).trim();

      tx.set(
        driverRef,
        {
          driverId,
          firstName,
          middleName,
          lastName,
          fullName,
          ...(effectiveDriverEmail ? { email: effectiveDriverEmail } : {}),
          phoneNumber: normPhone,
          phoneNumberE164: normPhone,
          phoneNormalized: normPhone,
          isMinor: false,
          dateOfBirth: data.dateOfBirth,
          gender: data.gender,
          country: data.country,
          stateOrRegion: data.stateOrRegion ?? null,
          residentialAddress,
          latitude: data.latitude,
          longitude: data.longitude,
          idType: idTypeStr,
          idNumber: rawIdNum,
          ...(normNin ? { nationalIdentificationNumber: normNin } : {}),
          ...(() => {
            const explicitLicense = String(data.driversLicenseNumber ?? "")
              .trim()
              .toUpperCase();
            const resolvedLicense =
              explicitLicense || (isLicense ? rawIdNum : "");
            return resolvedLicense
              ? {
                  driversLicenseNumber: resolvedLicense,
                  licenseNo: resolvedLicense,
                }
              : {};
          })(),
          ...(String(data.vehicleType ?? "").trim()
            ? {
                vehicleType: String(data.vehicleType).trim(),
                initialVehicleType: String(data.vehicleType).trim(),
              }
            : {}),
          ...(!old.createdAt ? { createdAt: nowServerTs } : {}),
          ...(data.idExpiryDate
            ? {
                idExpiryDate: data.idExpiryDate,
                ...(isLicense ? { licenseExpiry: data.idExpiryDate } : {}),
              }
            : {}),
          idFrontUrl: data.idFrontUrl,
          idBackUrl: data.idBackUrl,
          selfieUrl: data.selfieUrl,
          photoUrl: data.selfieUrl,
          emergencyContact: {
            name: data.kinName,
            relationship: data.kinRelationship,
            phoneNumber: normalizeIdentifier("phone", data.kinPhone),
            residentialAddress: data.kinAddress ?? "",
          },
          verificationStatus: "pending_review",
          isPendingReview: true,
          isProfileVerified: false,
          ...(old.roadsideOnboardingCompleted === true
            ? { canGoOnline: true }
            : { isVehicleVerified: false, canGoOnline: false, isActive: false }),
          rejectionReason: "",
          submittedAt: nowServerTs,
          onboardingStep2CompletedAt: nowIso,
          updatedAt: nowServerTs,
        },
        { merge: true }
      );

      if (data.selfieUrl && String(data.selfieUrl).trim() && userSnap.exists) {
        const userData = userSnap.data() ?? {};
        const userIsVerified =
          userData.isVerifiedCustomer === true ||
          userData.isProfileVerified === true ||
          userData.customerVerificationStatus === "verified";
        const existingUserPhoto = String(
          userData.photoUrl ?? userData.photoURL ?? ""
        ).trim();
        if (!userIsVerified || existingUserPhoto.length === 0) {
          tx.set(
            userRef,
            {
              photoUrl: String(data.selfieUrl).trim(),
              updatedAt: nowServerTs,
            },
            { merge: true }
          );
        }
      }
    });

    return { success: true };
  }
);

export interface SubmitCustomerKycData {
  userId?: string;
  email?: string;
  phoneNumber?: string;
  firstName: string;
  lastName: string;
  dateOfBirth: string;
  gender: string;
  address: string;
  proofOfAddressUrl?: string;
  occupation: string;
  orgName: string;
  orgAddress: string;
  idType: string;
  idNumber: string;
  idFrontUrl?: string;
  idBackUrl?: string;
  selfieUrl: string;
}

/**
 * Callable: submitCustomerKyc
 * Atomically verifies government ID uniqueness across accounts and persists
 * customer KYC to `users/{uid}` in `pending_review` state.
 */
export const submitCustomerKyc = guardedOnCall<SubmitCustomerKycData>(
  async (request) => {
    if (!request.auth) {
      throw new HttpsError("unauthenticated", "Authentication required.");
    }
    const uid = request.auth.uid;
    const data = request.data ?? ({} as SubmitCustomerKycData);
    const userId = String(data.userId ?? "").trim() || uid;
    if (userId !== uid) {
      throw new HttpsError("permission-denied", "Cannot submit KYC for another user.");
    }
    await requireAccountActive(userId, "customer");

    // Server-side age verification (13+ floor, 13-17 minor emergency contact requirement)
    let computedIsMinor = (data as any).isMinor === true;
    const rawDobStr = String(data.dateOfBirth ?? "").trim();
    if (rawDobStr) {
      const dob = new Date(rawDobStr);
      if (!Number.isNaN(dob.getTime())) {
        const now = new Date();
        let age = now.getUTCFullYear() - dob.getUTCFullYear();
        const mDiff = now.getUTCMonth() - dob.getUTCMonth();
        if (mDiff < 0 || (mDiff === 0 && now.getUTCDate() < dob.getUTCDate())) {
          age--;
        }
        if (age < 13) {
          throw new HttpsError(
            "failed-precondition",
            "You must be at least 13 years old to create a SeSe Ride customer account."
          );
        }
        computedIsMinor = age < 18;
      }
    }

    const rawEmergency = (data as any).emergencyContact;
    let sanitizedEmergencyContact: Record<string, unknown> | null = null;
    if (rawEmergency && typeof rawEmergency === "object") {
      const ec = rawEmergency as Record<string, unknown>;
      const ecName = String(ec.fullName ?? "").trim();
      const ecRel = String(ec.relationship ?? "Parent").trim() || "Parent";
      const ecPhone = String(ec.phoneNumber ?? "").trim();
      const ecNorm = String(ec.phoneNormalized ?? "").trim() || (ecPhone ? normalizeIdentifier("phone", ecPhone) : "");
      const ecConfirmed = ec.guardianConfirmed === true;
      if (ecName.length >= 2 && ecNorm) {
        sanitizedEmergencyContact = {
          fullName: ecName,
          relationship: ecRel,
          phoneNumber: ecPhone || ecNorm,
          phoneNormalized: ecNorm,
          guardianConfirmed: ecConfirmed,
          addedAt: admin.firestore.FieldValue.serverTimestamp(),
        };
      }
    }

    if (computedIsMinor && !sanitizedEmergencyContact) {
      throw new HttpsError(
        "failed-precondition",
        "Riders under 18 must provide a Parent / Guardian emergency contact before submitting verification."
      );
    }

    const idEntry = mapIdTypeToIdentifier(data.idType, data.idNumber);
    if (!idEntry) {
      throw new HttpsError("invalid-argument", "Government ID type and number are required.");
    }

    const userRef = db().collection("users").doc(userId);
    const driverRef = db().collection("drivers").doc(userId);

    await db().runTransaction(async (tx) => {
      const [userSnap, driverSnap] = await Promise.all([
        tx.get(userRef),
        tx.get(driverRef),
      ]);
      const old = userSnap.exists ? userSnap.data() ?? {} : {};
      const oldKyc = (old.kycData && typeof old.kycData === "object"
        ? old.kycData
        : {}) as Record<string, unknown>;
      const oldIdentifiers: IdentifierEntry[] = [];
      const oldId = mapIdTypeToIdentifier(
        (oldKyc.idType ?? old.idType) as string,
        (oldKyc.idNumber ?? old.idNumber) as string
      );
      if (oldId) oldIdentifiers.push(oldId);

      await assertAndReserveIdentifiersTx({
        tx,
        ownerUid: userId,
        ownerCollection: "users",
        identifiers: [idEntry],
        oldIdentifiers,
      });

      const firstName = String(data.firstName ?? "").trim();
      const middleName = String((data as any).middleName ?? "").trim();
      const lastName = String(data.lastName ?? "").trim();
      const fullName = [firstName, middleName, lastName].filter(Boolean).join(" ");
      const residentialAddress = String((data as any).residentialAddress ?? data.address ?? "").trim();
      const idTypeStr = String(data.idType ?? "").trim();
      const rawIdNum = String(data.idNumber ?? "").trim();
      const isNin = idTypeStr.toLowerCase().includes("nin") || idTypeStr.toLowerCase().includes("national");
      const normNin = isNin && rawIdNum
        ? normalizeIdentifier("nin", rawIdNum)
        : ((data as any).nationalIdentificationNumber
            ? normalizeIdentifier("nin", String((data as any).nationalIdentificationNumber))
            : "");

      const authEmail = String(request.auth?.token.email ?? "").trim();
      const payloadEmail = String(data.email ?? "").trim();
      const effectiveEmail = authEmail || payloadEmail || String(old.email ?? "").trim();

      const payloadPhone = String(data.phoneNumber ?? "").trim();
      const effectivePhone = payloadPhone || String(old.phoneNumber ?? old.phone ?? "").trim();

      const updates: Record<string, any> = {
        firstName,
        middleName,
        lastName,
        fullName,
        dateOfBirth: data.dateOfBirth,
        isMinor: computedIsMinor,
        ...(sanitizedEmergencyContact ? { emergencyContact: sanitizedEmergencyContact } : {}),
        residentialAddress,
        ...(normNin ? { nationalIdentificationNumber: normNin } : {}),
        ...(data.selfieUrl ? { photoUrl: data.selfieUrl } : {}),
        verificationStatus: "pending_review",
        customerVerificationStatus: "pending_review",
        isPendingReview: true,
        isProfileVerified: false,
        isVerifiedCustomer: false,
        rejectionReason: "",
        kycRejectionReason: "",
        kycData: {
          firstName,
          middleName,
          lastName,
          fullName,
          dateOfBirth: data.dateOfBirth,
          gender: data.gender,
          residentialAddress,
          proofOfAddressUrl: data.proofOfAddressUrl ?? "",
          occupation: data.occupation,
          orgName: data.orgName,
          orgAddress: data.orgAddress,
          idType: idTypeStr,
          idNumber: rawIdNum,
          ...(normNin ? { nationalIdentificationNumber: normNin } : {}),
          idFrontUrl: data.idFrontUrl ?? "",
          idBackUrl: data.idBackUrl ?? "",
          selfieUrl: data.selfieUrl,
        },
        submittedAt: admin.firestore.FieldValue.serverTimestamp(),
        kycSubmittedAt: admin.firestore.FieldValue.serverTimestamp(),
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      };

      if (effectiveEmail) {
        updates.email = effectiveEmail;
      }
      if (effectivePhone) {
        const normPhone = normalizeIdentifier("phone", effectivePhone);
        updates.phoneNumber = effectivePhone;
        updates.phoneNumberE164 = normPhone || effectivePhone;
        updates.phoneNormalized = normPhone || effectivePhone;
      }

      tx.set(userRef, updates, { merge: true });

      if (data.selfieUrl && String(data.selfieUrl).trim() && driverSnap.exists) {
        const driverData = driverSnap.data() ?? {};
        const driverIsVerified =
          driverData.isProfileVerified === true ||
          driverData.verificationStatus === "approved";
        const existingDriverPhoto = String(
          driverData.photoUrl ?? driverData.photoURL ?? ""
        ).trim();
        if (!driverIsVerified || existingDriverPhoto.length === 0) {
          tx.set(
            driverRef,
            {
              photoUrl: String(data.selfieUrl).trim(),
              updatedAt: admin.firestore.FieldValue.serverTimestamp(),
            },
            { merge: true }
          );
        }
      }
    });

    return { success: true };
  }
);

// ── 7. Callable: resolveUnifiedAccount ──────────────────────────────────────

function serializeDocData(data: Record<string, unknown>): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  for (const [k, v] of Object.entries(data)) {
    if (v && typeof (v as { toDate?: () => Date }).toDate === "function") {
      out[k] = (v as { toDate: () => Date }).toDate().toISOString();
    } else if (v && typeof v === "object" && !Array.isArray(v)) {
      out[k] = serializeDocData(v as Record<string, unknown>);
    } else {
      out[k] = v;
    }
  }
  return out;
}

/**
 * Callable: resolveUnifiedAccount
 * Server-side unified account lookup by normalized email and normalized phone
 * across `drivers` and `users`. Links secondary Auth UIDs to the canonical
 * profile via `linkedUid` so Email/Password and Google Sign-In always resolve
 * to one unified account without duplicate profiles.
 */
export const resolveUnifiedAccount = guardedOnCall<{
  email?: string;
  phoneNumber?: string;
  preferredRole?: "customer" | "driver";
}>(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Authentication required.");
  }

  const callerUid = request.auth.uid;
  const rawEmail = String(
    request.data?.email ?? request.auth.token.email ?? ""
  ).trim();
  const rawPhone = String(
    request.data?.phoneNumber ?? request.auth.token.phone_number ?? ""
  ).trim();
  const preferredRole = request.data?.preferredRole === "driver" ? "driver" : "customer";
  const signInProvider = String(
    (request.auth.token as { firebase?: { sign_in_provider?: string } })?.firebase
      ?.sign_in_provider ?? ""
  ).trim();

  const normEmail = rawEmail ? normalizeIdentifier("email", rawEmail) : "";
  const lowerEmail = rawEmail.toLowerCase();
  const normPhone = rawPhone ? normalizeIdentifier("phone", rawPhone) : "";

  const collectionsOrder: Array<"drivers" | "users"> =
    preferredRole === "driver" ? ["drivers", "users"] : ["drivers", "users"];

  let foundCol: "drivers" | "users" | null = null;
  let foundSnap: FirebaseFirestore.DocumentSnapshot | null = null;

  // 1. Check unique_identifiers registry first (O(1))
  for (const [type, val] of [
    ["email", normEmail],
    ["phone", normPhone],
  ] as const) {
    if (!val) continue;
    const hash = hashIdentifier(type, val);
    const idSnap = await db().collection("unique_identifiers").doc(hash).get();
    if (idSnap.exists) {
      const ownerUid = String(idSnap.data()?.ownerUid ?? "").trim();
      if (ownerUid) {
        for (const col of collectionsOrder) {
          const doc = await db().collection(col).doc(ownerUid).get();
          if (doc.exists && doc.data()) {
            foundCol = col;
            foundSnap = doc;
            break;
          }
        }
        if (foundSnap) break;
      }
    }
  }

  // 2. Fallback query by normalizedEmail, email, phoneNumber, phoneNumberE164
  if (!foundSnap) {
    for (const col of collectionsOrder) {
      if (normEmail) {
        for (const field of ["normalizedEmail", "email"]) {
          const val = field === "normalizedEmail" ? normEmail : lowerEmail;
          const q = await db().collection(col).where(field, "==", val).limit(1).get();
          if (!q.empty) {
            foundCol = col;
            foundSnap = q.docs[0];
            break;
          }
          if (rawEmail && rawEmail !== val) {
            const qRaw = await db().collection(col).where(field, "==", rawEmail).limit(1).get();
            if (!qRaw.empty) {
              foundCol = col;
              foundSnap = qRaw.docs[0];
              break;
            }
          }
        }
        if (foundSnap) break;
      }
      if (normPhone) {
        for (const field of ["phoneNumber", "phoneNumberE164"]) {
          const q = await db().collection(col).where(field, "==", normPhone).limit(1).get();
          if (!q.empty) {
            foundCol = col;
            foundSnap = q.docs[0];
            break;
          }
        }
        if (foundSnap) break;
      }
    }
  }

  if (!foundSnap || !foundCol || !foundSnap.data()) {
    return { found: false };
  }

  let canonicalDoc = foundSnap;
  let canonicalUid = canonicalDoc.id;
  const linked = String(canonicalDoc.data()?.linkedUid ?? "").trim();
  if (linked && linked !== canonicalUid) {
    const target = await db().collection(foundCol).doc(linked).get();
    if (target.exists && target.data()) {
      canonicalDoc = target;
      canonicalUid = target.id;
    }
  }

  const canonicalData: Record<string, unknown> = {
    ...(canonicalDoc.data() as Record<string, unknown>),
  };

  // Record auth provider + normalizedEmail on canonical doc
  const canonicalUpdate: Record<string, unknown> = {
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
  };
  if (signInProvider) {
    canonicalUpdate.authProviders = admin.firestore.FieldValue.arrayUnion(signInProvider);
  }
  if (normEmail && !canonicalData.normalizedEmail) {
    canonicalUpdate.normalizedEmail = normEmail;
  }
  await db().collection(foundCol).doc(canonicalUid).set(canonicalUpdate, { merge: true });

  // Link secondary UID -> canonicalUid if caller signed in under a different UID
  if (callerUid !== canonicalUid) {
    await db().collection(foundCol).doc(callerUid).set(
      {
        linkedUid: canonicalUid,
        email: rawEmail || canonicalData.email || "",
        normalizedEmail: normEmail || canonicalData.normalizedEmail || "",
        role: foundCol === "drivers" ? "driver" : "customer",
        ...(signInProvider
          ? { authProviders: admin.firestore.FieldValue.arrayUnion(signInProvider) }
          : {}),
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      },
      { merge: true }
    );
  }

  return {
    found: true,
    collection: foundCol,
    canonicalUid,
    data: serializeDocData({
      ...canonicalData,
      uid: canonicalUid,
      role: canonicalData.role ?? (foundCol === "drivers" ? "driver" : "customer"),
    }),
  };
});

// ── 9. Callable: hubFlagOrRevokeVerification ────────────────────────────────

export interface HubFlagOrRevokeVerificationData {
  targetCollection: "users" | "drivers";
  targetUid: string;
  action: "note" | "revoke_rejected" | "revoke_pending";
  reason?: string;
  note?: string;
  notifyUser?: boolean;
}

/**
 * Callable: hubFlagOrRevokeVerification
 * Allows authorized SeseHub admins/staff to inspect/log a compliance note or
 * revert/revoke verification status on a customer (`users`) or driver (`drivers`)
 * account so the user is notified and prompted to fix & resubmit.
 */
export const hubFlagOrRevokeVerification = hubAdminOnCall<
  HubFlagOrRevokeVerificationData
>(async (request) => {
  await assertHubStaffOrAdmin(request.auth);

  const actorUid = request.auth?.uid ?? "";
  const actorEmail = String(request.auth?.token.email ?? "").trim();
  const data = request.data ?? ({} as HubFlagOrRevokeVerificationData);

  const targetCollection = String(data.targetCollection ?? "").trim();
  if (targetCollection !== "users" && targetCollection !== "drivers") {
    throw new HttpsError(
      "invalid-argument",
      "targetCollection must be 'users' or 'drivers'."
    );
  }

  const targetUid = String(data.targetUid ?? "").trim();
  if (!targetUid) {
    throw new HttpsError("invalid-argument", "targetUid is required.");
  }

  const action = String(data.action ?? "").trim() as
    | "note"
    | "revoke_rejected"
    | "revoke_pending";
  if (
    action !== "note" &&
    action !== "revoke_rejected" &&
    action !== "revoke_pending"
  ) {
    throw new HttpsError(
      "invalid-argument",
      "action must be 'note', 'revoke_rejected', or 'revoke_pending'."
    );
  }

  const cleanedReason = String(data.reason ?? "").trim();
  const cleanedNote = String(data.note ?? cleanedReason).trim();

  if (action !== "note" && !cleanedReason) {
    throw new HttpsError(
      "invalid-argument",
      "A clear reason is required when revoking or reverting verification."
    );
  }
  if (action === "note" && !cleanedNote) {
    throw new HttpsError(
      "invalid-argument",
      "A compliance or complaint note cannot be empty."
    );
  }

  const targetRef = db().collection(targetCollection).doc(targetUid);
  const now = admin.firestore.FieldValue.serverTimestamp();

  await db().runTransaction(async (tx) => {
    const snap = await tx.get(targetRef);
    if (!snap.exists) {
      throw new HttpsError(
        "not-found",
        `Account ${targetCollection}/${targetUid} was not found.`
      );
    }

    const updates: Record<string, any> = {
      complianceNote: cleanedNote,
      complianceUpdatedAt: now,
      complianceUpdatedBy: actorEmail || actorUid,
      updatedAt: now,
    };

    if (action === "revoke_rejected") {
      updates.verificationStatus = "rejected";
      updates.isProfileVerified = false;
      updates.isPendingReview = false;
      updates.rejectionReason = cleanedReason;
      updates.complianceBlocked = true;
      updates.complianceBlockedReason = cleanedReason;
      updates.revokedAt = now;
      updates.revokedBy = actorEmail || actorUid;

      if (targetCollection === "users") {
        updates.customerVerificationStatus = "rejected";
        updates.isVerifiedCustomer = false;
        updates.kycRejectionReason = cleanedReason;
      } else {
        updates.canGoOnline = false;
        updates.isActive = false;
        updates.isOnline = false;
      }
    } else if (action === "revoke_pending") {
      updates.verificationStatus = "pending_review";
      updates.isProfileVerified = false;
      updates.isPendingReview = true;
      updates.rejectionReason = cleanedReason;
      updates.complianceBlocked = true;
      updates.complianceBlockedReason = cleanedReason;
      updates.revokedAt = now;
      updates.revokedBy = actorEmail || actorUid;

      if (targetCollection === "users") {
        updates.customerVerificationStatus = "pending_review";
        updates.isVerifiedCustomer = false;
        updates.kycRejectionReason = cleanedReason;
      } else {
        updates.canGoOnline = false;
        updates.isActive = false;
        updates.isOnline = false;
      }
    }

    tx.set(targetRef, updates, { merge: true });
    if (targetCollection === "drivers" && action !== "note") {
      tx.set(
        db().collection("driver_status").doc(targetUid),
        {
          isOnline: false,
          canGoOnline: false,
          complianceBlocked: true,
          complianceBlockedReason: cleanedReason,
          updatedAt: now,
        },
        { merge: true }
      );
    }
  });

  if (data.notifyUser !== false) {
    const isRejected = action === "revoke_rejected";
    const isPending = action === "revoke_pending";
    const title = isRejected
      ? "Verification Revoked — Action Required ⚠️"
      : isPending
        ? "Account Under Compliance Re-Review"
        : "Account Compliance Notice";
    const body = isRejected
      ? `Your verification was revoked and access is paused until resolved: ${cleanedReason}`
      : isPending
        ? `Your account was moved back to review and access is paused: ${cleanedReason}`
        : cleanedNote;

    // Always write to users/{uid}/notifications because sese_ride's
    // NotificationInboxScreen reads from users/{uid}/notifications for all roles.
    await db()
      .collection("users")
      .doc(targetUid)
      .collection("notifications")
      .add({
        title,
        body,
        type: "verification_compliance",
        action,
        isRead: false,
        createdAt: now,
      });

    const fcmTopic =
      targetCollection === "drivers"
        ? `driver_${targetUid}`
        : `user_${targetUid}`;
    await admin
      .messaging()
      .send({
        topic: fcmTopic,
        notification: { title, body },
        android: {
          priority: "high",
          notification: { sound: "sese_alert_chime", channelId: "sese_system" },
        },
        apns: { payload: { aps: { sound: "default" } } },
        data: {
          type: "verification_compliance",
          action,
          reason: cleanedReason || cleanedNote,
        },
      })
      .catch(() => {});
  }

  await writeOperationalAuditLog({
    actorUid,
    actorEmail,
    action: `verification_${action}`,
    targetCollection,
    targetDocId: targetUid,
    reason: cleanedReason || cleanedNote,
  });

  return {
    success: true,
    targetCollection,
    targetUid,
    action,
  };
});

// ── 10. Callable: hubReviewProfileUpdate ────────────────────────────────────

export interface HubReviewProfileUpdateData {
  targetCollection: "users" | "drivers";
  targetUid: string;
  approved: boolean;
  rejectionReason?: string;
}

/**
 * Callable: hubReviewProfileUpdate
 * Approves or rejects staged `pendingProfileUpdates` submitted by an already
 * verified user or driver. Live approved fields remain untouched until approved.
 */
export const hubReviewProfileUpdate = hubAdminOnCall<
  HubReviewProfileUpdateData
>(async (request) => {
  await assertHubStaffOrAdmin(request.auth);

  const actorUid = request.auth?.uid ?? "";
  const actorEmail = String(request.auth?.token.email ?? "").trim();
  const data = request.data ?? ({} as HubReviewProfileUpdateData);

  const targetCollection = String(data.targetCollection ?? "").trim();
  if (targetCollection !== "users" && targetCollection !== "drivers") {
    throw new HttpsError(
      "invalid-argument",
      "targetCollection must be 'users' or 'drivers'."
    );
  }
  const targetUid = String(data.targetUid ?? "").trim();
  if (!targetUid) {
    throw new HttpsError("invalid-argument", "targetUid is required.");
  }

  const approved = data.approved === true;
  const reason = String(data.rejectionReason ?? "").trim();
  const now = admin.firestore.FieldValue.serverTimestamp();

  const userRef = db().collection("users").doc(targetUid);
  const driverRef = db().collection("drivers").doc(targetUid);

  let appliedFields: Record<string, any> = {};

  await db().runTransaction(async (tx) => {
    const [userSnap, driverSnap] = await Promise.all([
      tx.get(userRef),
      tx.get(driverRef),
    ]);
    const primarySnap = targetCollection === "drivers" ? driverSnap : userSnap;
    if (!primarySnap.exists) {
      throw new HttpsError(
        "not-found",
        `Account ${targetCollection}/${targetUid} was not found.`
      );
    }

    const primaryData = primarySnap.data() ?? {};
    const pendingRaw =
      primaryData.pendingProfileChanges &&
      typeof primaryData.pendingProfileChanges === "object" &&
      Object.keys(primaryData.pendingProfileChanges as Record<string, any>).length > 0
        ? (primaryData.pendingProfileChanges as Record<string, any>)
        : primaryData.pendingProfileUpdates &&
            typeof primaryData.pendingProfileUpdates === "object"
          ? (primaryData.pendingProfileUpdates as Record<string, any>)
          : {};
    const pending = pendingRaw;

    if (approved) {
      if (Object.keys(pending).length === 0) {
        throw new HttpsError(
          "failed-precondition",
          "No staged profile updates found to approve."
        );
      }
      appliedFields = { ...pending };
      const existingLocked =
        primaryData.lockedFields && typeof primaryData.lockedFields === "object"
          ? (primaryData.lockedFields as Record<string, boolean>)
          : {};
      const nextLocked: Record<string, boolean> = { ...existingLocked };
      for (const k of Object.keys(appliedFields)) {
        nextLocked[k] = true;
      }
      const clearMeta = {
        pendingProfileUpdates: admin.firestore.FieldValue.delete(),
        pendingProfileChanges: admin.firestore.FieldValue.delete(),
        isPendingProfileUpdate: false,
        hasPendingProfileUpdate: false,
        hasPendingProfileEdit: false,
        pendingUpdateStatus: "approved",
        profileUpdateRejectionReason: "",
        lockedFields: nextLocked,
        reviewedAt: now,
        reviewedBy: actorEmail || actorUid,
        updatedAt: now,
      };
      const SAFE_PROFILE_UPDATE_KEYS = new Set([
        "firstName", "lastName", "middleName", "fullName", "displayName",
        "phoneNumber", "email", "photoUrl", "homeAddress", "address",
        "city", "state", "country", "dateOfBirth", "gender",
        "occupation", "orgName", "orgAddress", "licenseNumber", "nextOfKin",
      ]);
      const sanitizedApplied: Record<string, any> = {};
      for (const [k, v] of Object.entries(appliedFields ?? {})) {
        if (SAFE_PROFILE_UPDATE_KEYS.has(k)) {
          sanitizedApplied[k] = v;
        }
      }
      const liveUpdate: Record<string, any> = {
        ...sanitizedApplied,
        ...(sanitizedApplied.phoneNumber
          ? { phoneNumberE164: sanitizedApplied.phoneNumber }
          : {}),
        ...clearMeta,
      };

      if (userSnap.exists) {
        tx.set(userRef, liveUpdate, { merge: true });
      }
      if (driverSnap.exists) {
        tx.set(driverRef, liveUpdate, { merge: true });
      }
      tx.set(
        db().collection("profile_edit_requests").doc(targetUid),
        {
          status: "approved",
          reviewedAt: now,
          reviewedBy: actorEmail || actorUid,
          updatedAt: now,
        },
        { merge: true }
      );
    } else {
      const rejectMeta = {
        pendingProfileUpdates: admin.firestore.FieldValue.delete(),
        pendingProfileChanges: admin.firestore.FieldValue.delete(),
        isPendingProfileUpdate: false,
        hasPendingProfileUpdate: false,
        hasPendingProfileEdit: false,
        pendingUpdateStatus: "rejected",
        profileUpdateRejectionReason:
          reason || "Your requested profile changes were not approved.",
        updatedAt: now,
      };
      if (userSnap.exists) tx.set(userRef, rejectMeta, { merge: true });
      if (driverSnap.exists) tx.set(driverRef, rejectMeta, { merge: true });
      tx.set(
        db().collection("profile_edit_requests").doc(targetUid),
        {
          status: "rejected",
          rejectionReason:
            reason || "Your requested profile changes were not approved.",
          reviewedAt: now,
          reviewedBy: actorEmail || actorUid,
          updatedAt: now,
        },
        { merge: true }
      );
    }
  });

  if (approved && appliedFields.fullName) {
    await userRef
      .collection("public")
      .doc("profile")
      .set(
        {
          fullName: String(appliedFields.fullName),
          displayName: String(appliedFields.fullName),
          updatedAt: now,
        },
        { merge: true }
      )
      .catch(() => {});
  }

  const title = approved
    ? "Profile Changes Approved ✅"
    : "Profile Changes Not Approved ⚠️";
  const body = approved
    ? "Your requested profile updates have been approved by SeseHub and are now live."
    : `Your requested profile updates were not approved: ${reason || "Check your profile details and resubmit."}`;

  await userRef.collection("notifications").add({
    title,
    body,
    type: approved ? "profile_update_approved" : "profile_update_rejected",
    isRead: false,
    createdAt: now,
  });

  const fcmTopic =
    targetCollection === "drivers"
      ? `driver_${targetUid}`
      : `user_${targetUid}`;
  await admin
    .messaging()
    .send({
      topic: fcmTopic,
      notification: { title, body },
      android: {
        priority: "high",
        notification: { sound: "sese_alert_chime", channelId: "sese_system" },
      },
      apns: { payload: { aps: { sound: "default" } } },
      data: {
        type: approved ? "profile_update_approved" : "profile_update_rejected",
      },
    })
    .catch(() => {});

  await writeOperationalAuditLog({
    actorUid,
    actorEmail,
    action: approved ? "profile_update_approved" : "profile_update_rejected",
    targetCollection,
    targetDocId: targetUid,
    reason: approved
      ? `Approved fields: ${Object.keys(appliedFields).join(", ")}`
      : reason || "Rejected staged profile edits",
  });

  return { success: true, approved };
});
