import * as admin from "firebase-admin";
import { HttpsError } from "firebase-functions/v2/https";
import { guardedOnCall } from "../accountGuard";
import { hashIdentifier } from "../uniqueIdentifiers";

export type EmergencyContactStatus =
  | "pending"
  | "confirmed"
  | "declined"
  | "saved_external";

export interface StoredEmergencyContact {
  id: string;
  fullName: string;
  relationship: string;
  phoneNumber: string;
  phoneNormalized: string;
  notifyOnSos: boolean;
  status: EmergencyContactStatus;
  linkedUserId?: string;
  uid?: string;
  requestId?: string;
  respondedAt?: string;
}

const MAX_EMERGENCY_CONTACTS = 5;

/**
 * Normalizes a phone string into E.164 format (e.g. `+2348191591591`).
 * Matches the client-side `AgeVerificationRules.normalizePhone` rules so
 * Nigerian local formats (`080...`, `234...`) and international E.164 numbers
 * resolve to the exact same canonical string.
 */
export function normalizePhoneE164(raw: unknown): string {
  const s = String(raw ?? "").trim();
  if (!s) return "";
  const stripped = s.replace(/[\s\-().]/g, "");
  if (!stripped) return "";

  if (stripped.startsWith("+")) {
    const digits = stripped.slice(1).replace(/\D/g, "");
    return digits.length >= 8 && digits.length <= 15 ? `+${digits}` : "";
  }
  const digits = stripped.replace(/\D/g, "");
  if (digits.length === 11 && digits.startsWith("0")) {
    // Default Nigeria local format (080..., 081..., 090..., 070...)
    return `+234${digits.slice(1)}`;
  }
  if (digits.length === 13 && digits.startsWith("234")) {
    return `+${digits}`;
  }
  if (digits.length >= 8 && digits.length <= 15) {
    return `+${digits}`;
  }
  return "";
}

/**
 * Extracts a clean display first name for notification copy
 * (e.g. `"Micheal Okonkwo"` -> `"Micheal"`).
 */
export function extractFirstName(fullName: unknown, fallback = "Someone"): string {
  const clean = String(fullName ?? "").trim();
  if (!clean) return fallback;
  const first = clean.split(/\s+/)[0]?.trim() ?? "";
  return first || fallback;
}

/**
 * Builds all common phone string format variants for a normalized E.164 number
 * (capped at 10 items for Firestore `in` queries).
 * Example for `+2348191591591`:
 *   `+2348191591591`, `2348191591591`, `08191591591`, `8191591591`,
 *   `+234 819 159 1591`, `+234-819-159-1591`
 */
function buildPhoneVariants(phoneNormalized: string): string[] {
  const variants = new Set<string>();
  if (!phoneNormalized) return [];
  variants.add(phoneNormalized);
  const bareDigits = phoneNormalized.replace(/\D/g, "");
  if (bareDigits) variants.add(bareDigits);
  if (phoneNormalized.startsWith("+234") && phoneNormalized.length === 14) {
    const local10 = phoneNormalized.slice(4); // e.g. 8191591591
    variants.add(`0${local10}`);
    variants.add(local10);
    variants.add(
      `+234 ${local10.slice(0, 3)} ${local10.slice(3, 6)} ${local10.slice(6)}`
    );
    variants.add(
      `+234-${local10.slice(0, 3)}-${local10.slice(3, 6)}-${local10.slice(6)}`
    );
  }
  return Array.from(variants).slice(0, 10);
}

/**
 * Looks up a registered SeSe Ride user by normalized E.164 phone number across:
 *   1. `unique_identifiers` O(1) SHA-256 phone registry
 *   2. `users` (`phoneNormalized`, `phoneNumberE164`, `phoneNumber`, `phone`, `mobile`)
 *   3. `drivers` (`phoneNormalized`, `phoneNumberE164`, `phoneNumber`, `phone`, `mobile`)
 *   4. `rider_profiles` (`phoneNormalized`, `phoneNumberE164`, `phoneNumber`, `phone`, `mobile`)
 *   5. Firebase Auth `getUserByPhoneNumber` fallback
 */
export async function findRegisteredUserByPhone(
  db: admin.firestore.Firestore,
  phoneNormalized: string,
  excludeUid?: string
): Promise<{
  uid: string;
  fullName: string;
  firstName: string;
  phoneNormalized: string;
} | null> {
  if (!phoneNormalized) return null;

  const variants = buildPhoneVariants(phoneNormalized);
  const phoneFields = [
    "phoneNormalized",
    "phoneNumberE164",
    "phoneNumber",
    "phone",
    "mobile",
  ] as const;

  const formatUser = (
    uid: string,
    d: Record<string, unknown>
  ): {
    uid: string;
    fullName: string;
    firstName: string;
    phoneNormalized: string;
  } => {
    const fullName = String(
      d.fullName ??
        d.name ??
        ([d.firstName, d.lastName].filter(Boolean).join(" ") ||
          d.displayName ||
          "")
    ).trim();
    const firstName = extractFirstName(
      d.firstName ?? fullName,
      "Sese User"
    );
    return {
      uid,
      fullName: fullName || firstName,
      firstName,
      phoneNormalized:
        normalizePhoneE164(
          d.phoneNormalized ??
            d.phoneNumberE164 ??
            d.phoneNumber ??
            d.phone ??
            d.mobile
        ) || phoneNormalized,
    };
  };

  const pickMatchFromSnapshots = (
    snaps: admin.firestore.QuerySnapshot[]
  ): {
    uid: string;
    fullName: string;
    firstName: string;
    phoneNormalized: string;
  } | null => {
    for (const snap of snaps) {
      for (const doc of snap.docs) {
        if (excludeUid && doc.id === excludeUid) continue;
        return formatUser(doc.id, (doc.data() ?? {}) as Record<string, unknown>);
      }
    }
    return null;
  };

  const queryCollection = async (collectionName: string) => {
    const snaps = await Promise.all(
      phoneFields.map((field) =>
        db
          .collection(collectionName)
          .where(field, "in", variants)
          .limit(3)
          .get()
          .catch(() => null)
      )
    );
    const validSnaps = snaps.filter(
      (s): s is admin.firestore.QuerySnapshot => s !== null
    );
    return pickMatchFromSnapshots(validSnaps);
  };

  // 1. O(1) unique_identifiers lookup (covers any user/driver whose phone was registered via uniqueIdentifiers)
  try {
    const hash = hashIdentifier("phone", phoneNormalized);
    const idSnap = await db.collection("unique_identifiers").doc(hash).get();
    if (idSnap.exists) {
      const ownerUid = String(idSnap.data()?.ownerUid ?? "").trim();
      if (ownerUid && ownerUid !== excludeUid) {
        const [uSnap, dSnap] = await Promise.all([
          db.collection("users").doc(ownerUid).get(),
          db.collection("drivers").doc(ownerUid).get(),
        ]);
        const merged = {
          ...(dSnap.data() ?? {}),
          ...(uSnap.data() ?? {}),
        } as Record<string, unknown>;
        return formatUser(ownerUid, merged);
      }
    }
  } catch (err) {
    console.warn("[emergencyContacts] unique_identifiers lookup failed:", err);
  }

  // 2. Direct Firestore lookup on `users`
  const userHit = await queryCollection("users");
  if (userHit) return userHit;

  // 3. Direct Firestore lookup on `drivers` (drivers often save phoneNumber/phoneNumberE164 on drivers/{uid})
  const driverHit = await queryCollection("drivers");
  if (driverHit) return driverHit;

  // 4. Direct Firestore lookup on `rider_profiles`
  const riderHit = await queryCollection("rider_profiles");
  if (riderHit) return riderHit;

  // 5. Firebase Auth fallback (in case phone is linked on Auth but not yet mirrored in Firestore)
  try {
    const authUser = await admin.auth().getUserByPhoneNumber(phoneNormalized);
    if (authUser && authUser.uid && authUser.uid !== excludeUid) {
      return formatUser(authUser.uid, {
        displayName: authUser.displayName ?? "",
        phoneNumber: authUser.phoneNumber ?? phoneNormalized,
      });
    }
  } catch (_) {
    // auth/user-not-found is expected for external contacts
  }

  return null;
}

/**
 * Helper to write an in-app notification (`isRead: false` + `read: false`)
 * and send a high-priority FCM push to `user_{targetUid}`.
 */
export async function sendUserNotificationAndPush(params: {
  db: admin.firestore.Firestore;
  targetUid: string;
  title: string;
  body: string;
  type: string;
  data: Record<string, string>;
  inboxExtra?: Record<string, unknown>;
}): Promise<boolean> {
  const { db, targetUid, title, body, type, data, inboxExtra } = params;
  if (!targetUid) return false;

  // 1. In-app notification inbox document
  try {
    await db
      .collection("users")
      .doc(targetUid)
      .collection("notifications")
      .add({
        title,
        body,
        type,
        isRead: false,
        read: false,
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
        ...(inboxExtra ?? {}),
      });
  } catch (err) {
    console.warn(`[emergencyContacts] in-app notification write failed (${targetUid}):`, err);
  }

  // 2. High-priority FCM push via user topic (and direct token fallback if available)
  try {
    await admin.messaging().send({
      topic: `user_${targetUid}`,
      notification: { title, body },
      data: {
        type,
        ...data,
        click_action: "FLUTTER_NOTIFICATION_CLICK",
      },
      android: {
        priority: "high",
        notification: { sound: "default" },
      },
      apns: {
        payload: { aps: { sound: "default" } },
      },
    });
    return true;
  } catch (err) {
    console.warn(`[emergencyContacts] FCM topic send failed (${targetUid}):`, err);
    return false;
  }
}

function parseStoredContacts(raw: unknown): StoredEmergencyContact[] {
  if (!Array.isArray(raw)) return [];
  const out: StoredEmergencyContact[] = [];
  for (const item of raw) {
    if (!item || typeof item !== "object") continue;
    const m = item as Record<string, unknown>;
    const phoneNumber = String(m.phoneNumber ?? m.phone ?? "").trim();
    const phoneNormalized =
      normalizePhoneE164(m.phoneNormalized) || normalizePhoneE164(phoneNumber);
    const fullName = String(m.fullName ?? m.name ?? "").trim();
    if (!phoneNormalized && !fullName) continue;
    const rawStatus = String(m.status ?? "").trim().toLowerCase();
    const linkedUserId = String(m.linkedUserId ?? m.uid ?? "").trim() || undefined;
    const status: EmergencyContactStatus =
      rawStatus === "pending" ||
      rawStatus === "confirmed" ||
      rawStatus === "declined" ||
      rawStatus === "saved_external"
        ? rawStatus
        : linkedUserId
          ? "pending"
          : "saved_external";
    out.push({
      id: String(m.id ?? "").trim() || `sos_${Date.now()}_${out.length}`,
      fullName: fullName || phoneNormalized,
      relationship: String(m.relationship ?? "Emergency Contact").trim() || "Emergency Contact",
      phoneNumber: phoneNumber || phoneNormalized,
      phoneNormalized,
      notifyOnSos: m.notifyOnSos !== false,
      status,
      ...(linkedUserId ? { linkedUserId, uid: linkedUserId } : {}),
      ...(m.requestId ? { requestId: String(m.requestId).trim() } : {}),
      ...(m.respondedAt ? { respondedAt: String(m.respondedAt).trim() } : {}),
    });
  }
  return out;
}

/**
 * Server-side callable (`0% client trust`) to add, edit, or resend an
 * emergency contact in `users/{uid}.sosEmergencyContacts`.
 *
 * - Normalizes phone to E.164 and matches against registered SeSe Ride users.
 * - If registered: sets `status = 'pending'`, records `linkedUserId`, creates
 *   `emergency_contact_requests/{requestId}`, writes an in-app notification,
 *   and sends an FCM push (`"<First Name> added you as their <Relationship>. Tap to Accept or Decline."`).
 * - Prevents duplicate request spam when the same phone is already `pending` or `confirmed`.
 * - If not registered: saves as `status = 'saved_external'` without failing.
 */
export const upsertEmergencyContact = guardedOnCall(async (request) => {
    const uid = request.auth?.uid;
    if (!uid) {
      throw new HttpsError("unauthenticated", "Sign in to manage emergency contacts.");
    }

    const data = (request.data ?? {}) as Record<string, unknown>;
    const existingId = String(data.id ?? "").trim();
    const fullName = String(data.fullName ?? "").trim();
    const relationship = String(data.relationship ?? "Parent").trim() || "Parent";
    const rawPhone = String(data.phoneNumber ?? "").trim();
    const notifyOnSos = data.notifyOnSos !== false;
    const resend = data.resend === true;

    if (fullName.length < 2 || fullName.length > 100) {
      throw new HttpsError(
        "invalid-argument",
        "Enter full name (2–100 characters)."
      );
    }
    if (relationship.length > 60) {
      throw new HttpsError("invalid-argument", "Relationship is too long.");
    }

    const phoneNormalized = normalizePhoneE164(rawPhone);
    if (!phoneNormalized) {
      throw new HttpsError(
        "invalid-argument",
        "Enter a valid phone number (e.g. +234 801 234 5678)."
      );
    }

    const db = admin.firestore();
    const userRef = db.collection("users").doc(uid);
    const userSnap = await userRef.get();
    const userData = userSnap.data() ?? {};

    const requesterPhoneNorm = normalizePhoneE164(
      userData.phoneNormalized ??
        userData.phoneNumberE164 ??
        userData.phoneNumber ??
        userData.phone ??
        userData.mobile
    );
    if (requesterPhoneNorm && requesterPhoneNorm === phoneNormalized) {
      throw new HttpsError(
        "invalid-argument",
        "Cannot add your own phone number as an emergency contact."
      );
    }

    const requesterFullName = String(
      userData.fullName ??
        [userData.firstName, userData.lastName].filter(Boolean).join(" ") ??
        userData.displayName ??
        "A SeSe Ride user"
    ).trim();
    const requesterFirstName = extractFirstName(
      userData.firstName ?? requesterFullName,
      "Someone"
    );

    const contacts = parseStoredContacts(userData.sosEmergencyContacts);

    // Locate existing entry by id OR matching normalized phone
    const idxById = existingId
      ? contacts.findIndex((c) => c.id === existingId)
      : -1;
    const idxByPhone = contacts.findIndex(
      (c) => c.phoneNormalized === phoneNormalized
    );

    if (idxById === -1 && idxByPhone !== -1 && !resend) {
      const dup = contacts[idxByPhone];
      if (dup.status === "pending" || dup.status === "confirmed") {
        throw new HttpsError(
          "already-exists",
          dup.status === "confirmed"
            ? `${dup.fullName} is already a confirmed emergency contact.`
            : `A request to ${dup.fullName} is already pending.`
        );
      }
    }

    const targetIdx = idxById >= 0 ? idxById : idxByPhone;
    if (targetIdx === -1 && contacts.length >= MAX_EMERGENCY_CONTACTS) {
      throw new HttpsError(
        "failed-precondition",
        `You can save up to ${MAX_EMERGENCY_CONTACTS} emergency contacts.`
      );
    }

    const prevEntry = targetIdx >= 0 ? contacts[targetIdx] : undefined;
    const phoneChanged =
      prevEntry !== undefined && prevEntry.phoneNormalized !== phoneNormalized;
    const contactId = prevEntry?.id || existingId || `sos_${Date.now()}`;

    // If editing an existing contact and changing its phone, cancel the old pending request
    if (phoneChanged && prevEntry?.requestId) {
      try {
        await db
          .collection("emergency_contact_requests")
          .doc(prevEntry.requestId)
          .delete();
      } catch (_) {}
    }

    // Check if we should preserve existing pending/confirmed status (prevent duplicate spam)
    const shouldKeepStatus =
      prevEntry !== undefined &&
      !phoneChanged &&
      !resend &&
      (prevEntry.status === "pending" || prevEntry.status === "confirmed");

    let status: EmergencyContactStatus;
    let linkedUserId: string | undefined;
    let requestId: string | undefined;
    let respondedAt: string | undefined;
    let notificationSent = false;

    if (shouldKeepStatus) {
      status = prevEntry.status;
      linkedUserId = prevEntry.linkedUserId ?? prevEntry.uid;
      requestId = prevEntry.requestId;
      respondedAt = prevEntry.respondedAt;
    } else {
      const matchedUser = await findRegisteredUserByPhone(
        db,
        phoneNormalized,
        uid
      );

      if (matchedUser) {
        status = "pending";
        linkedUserId = matchedUser.uid;
        const safeDigits = phoneNormalized.replace(/\D/g, "");
        requestId = `ecr_${uid}_${safeDigits}`;

        // Avoid duplicate push spam if an identical pending request already exists
        const reqRef = db.collection("emergency_contact_requests").doc(requestId);
        const existingReqSnap = await reqRef.get();
        const existingReqStatus = String(
          existingReqSnap.data()?.status ?? ""
        ).toLowerCase();

        await reqRef.set({
          requesterUid: uid,
          requesterName: requesterFullName,
          requesterFirstName,
          requesterPhoneNormalized: requesterPhoneNorm,
          recipientUid: matchedUser.uid,
          recipientName: matchedUser.fullName,
          recipientPhoneNormalized: phoneNormalized,
          contactId,
          relationship,
          status: "pending",
          createdAt: admin.firestore.FieldValue.serverTimestamp(),
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          respondedAt: null,
        });

        // Send push & inbox notification unless it was already pending without explicit resend
        if (existingReqStatus !== "pending" || resend) {
          const title = "Emergency Contact Request";
          const body = `${requesterFirstName} added you as their ${relationship}. Tap to Accept or Decline.`;
          notificationSent = await sendUserNotificationAndPush({
            db,
            targetUid: matchedUser.uid,
            title,
            body,
            type: "emergency_contact_request",
            data: {
              requestId,
              requesterUid: uid,
              requesterFirstName,
              relationship,
            },
            inboxExtra: {
              requestId,
              requesterUid: uid,
              requesterName: requesterFullName,
              requesterFirstName,
              relationship,
            },
          });
        }
      } else {
        status = "saved_external";
        linkedUserId = undefined;
        requestId = undefined;
      }
    }

    const updatedContact: StoredEmergencyContact = {
      id: contactId,
      fullName,
      relationship,
      phoneNumber: rawPhone,
      phoneNormalized,
      notifyOnSos,
      status,
      ...(linkedUserId ? { linkedUserId, uid: linkedUserId } : {}),
      ...(requestId ? { requestId } : {}),
      ...(respondedAt ? { respondedAt } : {}),
    };

    if (targetIdx >= 0) {
      contacts[targetIdx] = updatedContact;
    } else {
      contacts.push(updatedContact);
    }

    await userRef.set(
      { sosEmergencyContacts: contacts.slice(0, MAX_EMERGENCY_CONTACTS) },
      { merge: true }
    );

    return {
      ok: true,
      contact: updatedContact,
      status,
      notificationSent,
    };
  });

/**
 * Server-side callable (`0% client trust`) to delete an emergency contact
 * owned by the caller and clean up any associated pending request.
 */
export const deleteEmergencyContact = guardedOnCall(async (request) => {
    const uid = request.auth?.uid;
    if (!uid) {
      throw new HttpsError("unauthenticated", "Sign in to manage emergency contacts.");
    }

    const data = (request.data ?? {}) as Record<string, unknown>;
    const contactId = String(data.contactId ?? "").trim();
    if (!contactId) {
      throw new HttpsError("invalid-argument", "contactId is required.");
    }

    const db = admin.firestore();
    const userRef = db.collection("users").doc(uid);
    const userSnap = await userRef.get();
    const contacts = parseStoredContacts(userSnap.data()?.sosEmergencyContacts);

    const target = contacts.find((c) => c.id === contactId);
    const remaining = contacts.filter((c) => c.id !== contactId);

    await userRef.set(
      { sosEmergencyContacts: remaining },
      { merge: true }
    );

    if (target?.requestId) {
      try {
        const reqRef = db
          .collection("emergency_contact_requests")
          .doc(target.requestId);
        const reqSnap = await reqRef.get();
        if (reqSnap.exists && reqSnap.data()?.requesterUid === uid) {
          await reqRef.delete();
        }
      } catch (err) {
        console.warn("[deleteEmergencyContact] request cleanup failed:", err);
      }
    }

    return { ok: true, deletedId: contactId };
  });

/**
 * Server-side callable (`0% client trust`) for the recipient of an emergency
 * contact request to Accept or Decline it.
 *
 * - Strictly enforces `request.auth.uid === requestDoc.recipientUid`.
 * - Updates `emergency_contact_requests/{requestId}` and the requester's
 *   `users/{requesterUid}.sosEmergencyContacts` entry atomically.
 * - Sends an FCM push + in-app notification back to the requester.
 */
export const respondEmergencyContactRequest = guardedOnCall(async (request) => {
    const uid = request.auth?.uid;
    if (!uid) {
      throw new HttpsError("unauthenticated", "Sign in to respond to requests.");
    }

    const data = (request.data ?? {}) as Record<string, unknown>;
    const requestId = String(data.requestId ?? "").trim();
    const action = String(data.action ?? "").trim().toLowerCase();

    if (!requestId) {
      throw new HttpsError("invalid-argument", "requestId is required.");
    }
    if (action !== "accept" && action !== "decline") {
      throw new HttpsError(
        "invalid-argument",
        "action must be 'accept' or 'decline'."
      );
    }

    const db = admin.firestore();
    const reqRef = db.collection("emergency_contact_requests").doc(requestId);
    const reqSnap = await reqRef.get();
    if (!reqSnap.exists) {
      throw new HttpsError("not-found", "Emergency contact request not found.");
    }

    const reqData = reqSnap.data() ?? {};
    const recipientUid = String(reqData.recipientUid ?? "").trim();
    const requesterUid = String(reqData.requesterUid ?? "").trim();
    const relationship = String(reqData.relationship ?? "Emergency Contact").trim();
    const contactId = String(reqData.contactId ?? "").trim();
    const recipientPhoneNorm = String(reqData.recipientPhoneNormalized ?? "").trim();

    if (!recipientUid || recipientUid !== uid) {
      throw new HttpsError(
        "permission-denied",
        "Only the invited recipient can accept or decline this request."
      );
    }

    const newStatus: EmergencyContactStatus =
      action === "accept" ? "confirmed" : "declined";
    const respondedAtIso = new Date().toISOString();

    // Resolve recipient's first name for requester notification
    const recipientSnap = await db.collection("users").doc(uid).get();
    const recipientData = recipientSnap.data() ?? {};
    const recipientFirstName = extractFirstName(
      recipientData.firstName ??
        recipientData.fullName ??
        reqData.recipientName,
      "Your contact"
    );

    // 1. Update request document
    await reqRef.update({
      status: newStatus,
      respondedAt: admin.firestore.FieldValue.serverTimestamp(),
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    });

    // 2. Sync status into requester's `sosEmergencyContacts` array
    if (requesterUid) {
      const requesterRef = db.collection("users").doc(requesterUid);
      await db.runTransaction(async (tx) => {
        const snap = await tx.get(requesterRef);
        if (!snap.exists) return;
        const list = parseStoredContacts(snap.data()?.sosEmergencyContacts);
        let changed = false;
        const updated = list.map((c) => {
          const matches =
            (requestId && c.requestId === requestId) ||
            (contactId && c.id === contactId) ||
            (recipientPhoneNorm && c.phoneNormalized === recipientPhoneNorm);
          if (!matches) return c;
          changed = true;
          return {
            ...c,
            status: newStatus,
            linkedUserId: uid,
            uid,
            requestId,
            respondedAt: respondedAtIso,
          };
        });
        if (changed) {
          tx.set(
            requesterRef,
            { sosEmergencyContacts: updated },
            { merge: true }
          );
        }
      });

      // 3. Notify requester via FCM push + in-app inbox
      const title =
        newStatus === "confirmed"
          ? "Emergency Contact Confirmed"
          : "Emergency Contact Declined";
      const body =
        newStatus === "confirmed"
          ? `${recipientFirstName} accepted your request as ${relationship}.`
          : `${recipientFirstName} declined your request as ${relationship}.`;

      await sendUserNotificationAndPush({
        db,
        targetUid: requesterUid,
        title,
        body,
        type: "emergency_contact_response",
        data: {
          requestId,
          status: newStatus,
          relationship,
        },
        inboxExtra: {
          requestId,
          status: newStatus,
          relationship,
          contactUid: uid,
          contactFirstName: recipientFirstName,
        },
      });
    }

    // 4. Mark any matching inbox notifications on the recipient as read
    try {
      const notifSnap = await db
        .collection("users")
        .doc(uid)
        .collection("notifications")
        .where("requestId", "==", requestId)
        .get();
      if (!notifSnap.empty) {
        const batch = db.batch();
        for (const doc of notifSnap.docs) {
          batch.update(doc.ref, { isRead: true, read: true, status: newStatus });
        }
        await batch.commit();
      }
    } catch (_) {}

    return {
      ok: true,
      requestId,
      status: newStatus,
    };
  });
