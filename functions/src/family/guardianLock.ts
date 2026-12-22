import * as crypto from "crypto";
import * as admin from "firebase-admin";
import { HttpsError } from "firebase-functions/v2/https";
import { guardedOnCall } from "../accountGuard";
import { sendUserNotificationAndPush } from "../sos/emergencyContacts";

const PIN_REGEX = /^\d{4}$/;
const MAX_FAILED_PIN_ATTEMPTS = 5;
const PIN_COOLDOWN_MS = 15 * 60 * 1000; // 15 minutes

function hashPinWithSalt(pin: string, saltHex: string): string {
  return crypto.scryptSync(pin, saltHex, 32).toString("hex");
}

function timingSafeCompareHex(aHex: string, bHex: string): boolean {
  if (!aHex || !bHex || aHex.length !== bHex.length) return false;
  try {
    const aBuf = Buffer.from(aHex, "hex");
    const bBuf = Buffer.from(bHex, "hex");
    if (aBuf.length !== bBuf.length) return false;
    return crypto.timingSafeEqual(aBuf, bBuf);
  } catch {
    return false;
  }
}

function resolveGuardianUid(linkData: Record<string, unknown>): string {
  const g = String(linkData.guardianUid ?? "").trim();
  if (g) return g;
  return String(linkData.parentUid ?? "").trim();
}

function parseTimestampMillis(raw: unknown): number | null {
  if (!raw) return null;
  if (raw instanceof admin.firestore.Timestamp) {
    return raw.toMillis();
  }
  if (typeof raw === "object" && raw !== null && "toMillis" in raw) {
    const fn = (raw as { toMillis?: () => number }).toMillis;
    if (typeof fn === "function") return fn();
  }
  if (raw instanceof Date) return raw.getTime();
  return null;
}

/**
 * Sets or resets the 4-digit Guardian Lock PIN for a confirmed `family_links/{linkId}`
 * document and locks the link so the child cannot remove or edit it without the PIN.
 *
 * Zero-Trust Rules:
 * - Allowed ONLY when `request.auth.uid === (link.guardianUid || link.parentUid)`.
 * - Stores a per-record salted scrypt hash in server-only `familyLinksPrivate/{linkId}`.
 * - Never stores plaintext PINs anywhere in Firestore.
 */
export const setOrResetGuardianPin = guardedOnCall(async (request) => {
  const uid = request.auth?.uid;
  if (!uid) {
    throw new HttpsError("unauthenticated", "Sign in to manage Guardian Lock.");
  }

  const data = (request.data ?? {}) as Record<string, unknown>;
  const linkId = String(data.linkId ?? "").trim();
  const newPin = String(data.newPin ?? "").trim();

  if (!linkId) {
    throw new HttpsError("invalid-argument", "linkId is required.");
  }
  if (!PIN_REGEX.test(newPin)) {
    throw new HttpsError(
      "invalid-argument",
      "Guardian PIN must be exactly 4 numeric digits."
    );
  }

  const db = admin.firestore();
  const linkRef = db.collection("family_links").doc(linkId);
  const privateRef = db.collection("familyLinksPrivate").doc(linkId);

  const linkSnap = await linkRef.get();
  if (!linkSnap.exists) {
    throw new HttpsError("not-found", "Family link not found.");
  }

  const linkData = (linkSnap.data() ?? {}) as Record<string, unknown>;
  const guardianUid = resolveGuardianUid(linkData);
  if (!guardianUid || guardianUid !== uid) {
    throw new HttpsError(
      "permission-denied",
      "Only the linked Parent / Guardian can set or reset the Guardian PIN."
    );
  }

  const status = String(linkData.status ?? "").trim().toLowerCase();
  if (status === "declined") {
    throw new HttpsError(
      "failed-precondition",
      "Cannot lock a declined family link."
    );
  }

  const saltHex = crypto.randomBytes(16).toString("hex");
  const pinHash = hashPinWithSalt(newPin, saltHex);

  const batch = db.batch();
  batch.set(
    privateRef,
    {
      linkId,
      guardianUid,
      pinSalt: saltHex,
      pinHash,
      hashAlgorithm: "scrypt-32",
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    },
    { merge: true }
  );
  batch.set(
    linkRef,
    {
      guardianUid,
      isLockedByGuardian: true,
      guardianPinSet: true,
      failedPinAttempts: 0,
      pinLockedUntil: null,
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    },
    { merge: true }
  );
  await batch.commit();

  return {
    ok: true,
    linkId,
    isLockedByGuardian: true,
    guardianPinSet: true,
  };
});

/**
 * Verifies a 4-digit Guardian PIN server-side against `familyLinksPrivate/{linkId}`
 * and either unlocks (`action: "unlock"`) or removes (`action: "remove"`) the link.
 *
 * Brute-Force Protection:
 * - Tracks `failedPinAttempts` and `pinLockedUntil` strictly server-side.
 * - After 5 failed attempts, enforces a 15-minute cooldown and sends a security
 *   push + in-app alert to `guardianUid`.
 */
export const verifyAndUnlockGuardianLink = guardedOnCall(async (request) => {
  const uid = request.auth?.uid;
  if (!uid) {
    throw new HttpsError("unauthenticated", "Sign in to unlock a Guardian Link.");
  }

  const data = (request.data ?? {}) as Record<string, unknown>;
  const linkId = String(data.linkId ?? "").trim();
  const pin = String(data.pin ?? "").trim();
  const actionRaw = String(data.action ?? "remove").trim().toLowerCase();
  const action: "unlock" | "remove" = actionRaw === "unlock" ? "unlock" : "remove";

  if (!linkId) {
    throw new HttpsError("invalid-argument", "linkId is required.");
  }
  if (!PIN_REGEX.test(pin)) {
    throw new HttpsError(
      "invalid-argument",
      "Enter a valid 4-digit numeric Guardian PIN."
    );
  }

  const db = admin.firestore();
  const linkRef = db.collection("family_links").doc(linkId);
  const privateRef = db.collection("familyLinksPrivate").doc(linkId);

  const [linkSnap, privateSnap] = await Promise.all([
    linkRef.get(),
    privateRef.get(),
  ]);

  if (!linkSnap.exists) {
    throw new HttpsError("not-found", "Family link not found.");
  }

  const linkData = (linkSnap.data() ?? {}) as Record<string, unknown>;
  const guardianUid = resolveGuardianUid(linkData);
  const childUid = String(linkData.childUid ?? "").trim();
  const parentUid = String(linkData.parentUid ?? "").trim();

  if (uid !== childUid && uid !== parentUid && uid !== guardianUid) {
    throw new HttpsError(
      "permission-denied",
      "You are not a participant in this family link."
    );
  }

  // Enforce server-side cooldown window
  const nowMs = Date.now();
  const lockedUntilMs = parseTimestampMillis(linkData.pinLockedUntil);
  if (lockedUntilMs !== null && lockedUntilMs > nowMs) {
    const remainingSec = Math.ceil((lockedUntilMs - nowMs) / 1000);
    const remainingMin = Math.max(1, Math.ceil(remainingSec / 60));
    throw new HttpsError(
      "resource-exhausted",
      `Too many incorrect PIN attempts. Try again in ${remainingMin} minute${remainingMin === 1 ? "" : "s"}.`,
      {
        code: "GUARDIAN_PIN_COOLDOWN",
        remainingSeconds: remainingSec,
        pinLockedUntilMs: lockedUntilMs,
      }
    );
  }

  if (!privateSnap.exists) {
    throw new HttpsError(
      "failed-precondition",
      "Guardian PIN is not configured for this link. Ask your Parent/Guardian to manage it from their account."
    );
  }

  const priv = (privateSnap.data() ?? {}) as Record<string, unknown>;
  const pinSalt = String(priv.pinSalt ?? "");
  const storedHash = String(priv.pinHash ?? "");
  const computedHash = hashPinWithSalt(pin, pinSalt);
  const isMatch = timingSafeCompareHex(computedHash, storedHash);

  if (!isMatch) {
    // If a previous cooldown has expired, start a fresh attempt counter
    const prevAttempts =
      lockedUntilMs !== null && lockedUntilMs <= nowMs
        ? 0
        : Number(linkData.failedPinAttempts ?? 0);
    const nextAttempts = prevAttempts + 1;
    const remainingAttempts = Math.max(0, MAX_FAILED_PIN_ATTEMPTS - nextAttempts);

    if (nextAttempts >= MAX_FAILED_PIN_ATTEMPTS) {
      const nextLockUntilMs = nowMs + PIN_COOLDOWN_MS;
      await linkRef.set(
        {
          failedPinAttempts: nextAttempts,
          pinLockedUntil: admin.firestore.Timestamp.fromMillis(nextLockUntilMs),
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );

      // Alert guardian of repeated failed unlock attempts
      if (guardianUid && guardianUid !== uid) {
        const childName = String(linkData.childName ?? "Your linked family member").trim();
        await sendUserNotificationAndPush({
          db,
          targetUid: guardianUid,
          title: "Guardian Lock Security Alert",
          body: `${MAX_FAILED_PIN_ATTEMPTS} failed PIN attempts were made to unlock ${childName}'s Family Link. PIN entry is locked for 15 minutes.`,
          type: "guardian_lock_alert",
          data: {
            linkId,
            event: "pin_cooldown_triggered",
          },
          inboxExtra: {
            linkId,
            failedPinAttempts: nextAttempts,
          },
        });
      }

      throw new HttpsError(
        "resource-exhausted",
        "Too many incorrect PIN attempts. Guardian PIN entry is locked for 15 minutes.",
        {
          code: "GUARDIAN_PIN_COOLDOWN",
          failedPinAttempts: nextAttempts,
          remainingAttempts: 0,
          remainingSeconds: Math.ceil(PIN_COOLDOWN_MS / 1000),
          pinLockedUntilMs: nextLockUntilMs,
        }
      );
    }

    await linkRef.set(
      {
        failedPinAttempts: nextAttempts,
        pinLockedUntil: null,
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      },
      { merge: true }
    );

    throw new HttpsError(
      "permission-denied",
      `Incorrect 4-digit Guardian PIN. ${remainingAttempts} attempt${remainingAttempts === 1 ? "" : "s"} remaining.`,
      {
        code: "GUARDIAN_PIN_INVALID",
        failedPinAttempts: nextAttempts,
        remainingAttempts,
      }
    );
  }

  // PIN verified — execute requested action
  if (action === "remove") {
    const batch = db.batch();
    batch.delete(linkRef);
    batch.delete(privateRef);
    await batch.commit();

    if (guardianUid && guardianUid !== uid) {
      const childName = String(linkData.childName ?? "Your linked family member").trim();
      await sendUserNotificationAndPush({
        db,
        targetUid: guardianUid,
        title: "Family Link Removed",
        body: `${childName} removed the Guardian-locked Family Link using the 4-digit Guardian PIN.`,
        type: "guardian_lock_removed",
        data: { linkId },
        inboxExtra: { linkId },
      });
    }

    return { ok: true, linkId, action: "remove" };
  }

  await linkRef.set(
    {
      isLockedByGuardian: false,
      failedPinAttempts: 0,
      pinLockedUntil: null,
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    },
    { merge: true }
  );

  return { ok: true, linkId, action: "unlock", isLockedByGuardian: false };
});

/**
 * Parent Account Override (Forgot PIN / Direct Management):
 * Allows the authenticated Parent / Guardian (`auth.uid === guardianUid`) to
 * directly unlock, re-lock, edit relationship, or remove the link WITHOUT
 * needing the 4-digit PIN.
 */
export const parentOverrideGuardianLink = guardedOnCall(async (request) => {
  const uid = request.auth?.uid;
  if (!uid) {
    throw new HttpsError("unauthenticated", "Sign in to manage Guardian Lock.");
  }

  const data = (request.data ?? {}) as Record<string, unknown>;
  const linkId = String(data.linkId ?? "").trim();
  const action = String(data.action ?? "").trim().toLowerCase();

  if (!linkId) {
    throw new HttpsError("invalid-argument", "linkId is required.");
  }
  if (!["unlock", "lock", "remove", "edit"].includes(action)) {
    throw new HttpsError(
      "invalid-argument",
      "action must be one of 'unlock', 'lock', 'remove', or 'edit'."
    );
  }

  const db = admin.firestore();
  const linkRef = db.collection("family_links").doc(linkId);
  const privateRef = db.collection("familyLinksPrivate").doc(linkId);

  const linkSnap = await linkRef.get();
  if (!linkSnap.exists) {
    throw new HttpsError("not-found", "Family link not found.");
  }

  const linkData = (linkSnap.data() ?? {}) as Record<string, unknown>;
  const guardianUid = resolveGuardianUid(linkData);
  if (!guardianUid || guardianUid !== uid) {
    throw new HttpsError(
      "permission-denied",
      "Only the authenticated Parent / Guardian can override this link."
    );
  }

  if (action === "remove") {
    const batch = db.batch();
    batch.delete(linkRef);
    batch.delete(privateRef);
    await batch.commit();
    return { ok: true, linkId, action: "remove" };
  }

  if (action === "unlock") {
    await linkRef.set(
      {
        isLockedByGuardian: false,
        failedPinAttempts: 0,
        pinLockedUntil: null,
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      },
      { merge: true }
    );
    return { ok: true, linkId, action: "unlock", isLockedByGuardian: false };
  }

  if (action === "lock") {
    const privateSnap = await privateRef.get();
    if (!privateSnap.exists) {
      throw new HttpsError(
        "failed-precondition",
        "Set a 4-digit Guardian PIN before locking this link."
      );
    }
    await linkRef.set(
      {
        guardianUid,
        isLockedByGuardian: true,
        guardianPinSet: true,
        failedPinAttempts: 0,
        pinLockedUntil: null,
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      },
      { merge: true }
    );
    return { ok: true, linkId, action: "lock", isLockedByGuardian: true };
  }

  // action === "edit"
  const relationship = String(data.relationship ?? "").trim();
  if (!relationship || relationship.length > 64) {
    throw new HttpsError(
      "invalid-argument",
      "Provide a valid relationship (1–64 characters)."
    );
  }
  await linkRef.set(
    {
      relationship,
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    },
    { merge: true }
  );
  return { ok: true, linkId, action: "edit", relationship };
});
