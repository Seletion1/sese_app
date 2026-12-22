import * as admin from "firebase-admin";
import { onRequest, HttpsError } from "firebase-functions/v2/https";
import { onDocumentUpdated } from "firebase-functions/v2/firestore";
import { onSchedule } from "firebase-functions/v2/scheduler";
import { guardedOnCall } from "./accountGuard";
import { computeFares } from "./pricing";
import {
  advanceSequentialDispatch,
  buildTripContact,
  getDispatchTuning,
  hidePhonesEnabled,
  maskPhone,
  resolveAndSyncUserPhotoUrl,
} from "./trips";

const db = () => admin.firestore();

interface RequestAddressConfig {
  enabled: boolean;
  holdTimeoutMinutes: number;
  maxActiveRequestsPerUser: number;
  allowWebPinAdjustment: boolean;
}

const DEFAULT_CONFIG: RequestAddressConfig = {
  enabled: true,
  holdTimeoutMinutes: 30,
  maxActiveRequestsPerUser: 3,
  allowWebPinAdjustment: true,
};

async function getRequestAddressConfig(): Promise<RequestAddressConfig> {
  try {
    const snap = await db()
      .collection("system_configs")
      .doc("request_address")
      .get();
    const d = snap.data();
    if (!d) return DEFAULT_CONFIG;
    return {
      enabled: typeof d.enabled === "boolean" ? d.enabled : true,
      holdTimeoutMinutes:
        typeof d.holdTimeoutMinutes === "number"
          ? Math.min(120, Math.max(5, Math.round(d.holdTimeoutMinutes)))
          : 30,
      maxActiveRequestsPerUser:
        typeof d.maxActiveRequestsPerUser === "number"
          ? Math.min(10, Math.max(1, Math.round(d.maxActiveRequestsPerUser)))
          : 3,
      allowWebPinAdjustment:
        typeof d.allowWebPinAdjustment === "boolean"
          ? d.allowWebPinAdjustment
          : true,
    };
  } catch {
    return DEFAULT_CONFIG;
  }
}

function normalizePhone(raw: unknown): string {
  const digits = String(raw ?? "").replace(/\D/g, "");
  if (digits.startsWith("0") && digits.length === 11) {
    return `234${digits.slice(1)}`;
  }
  return digits;
}

async function resolveRegisteredUidByPhone(rawPhone: string): Promise<string | null> {
  const norm = normalizePhone(rawPhone);
  if (norm.length < 7) return null;
  const e164 = norm.startsWith("234") ? `+${norm}` : `+${norm}`;
  const local = norm.startsWith("234") && norm.length === 13 ? `0${norm.slice(3)}` : norm;

  const queries = [
    db().collection("users").where("phoneNumberE164", "==", e164).limit(1).get(),
    db().collection("users").where("phoneNumber", "==", local).limit(1).get(),
    db().collection("users").where("phoneNumber", "==", e164).limit(1).get(),
    db().collection("users").where("phoneNumber", "==", norm).limit(1).get(),
    db().collection("users").where("phone", "==", local).limit(1).get(),
    db().collection("users").where("phone", "==", e164).limit(1).get(),
  ];
  const snaps = await Promise.all(queries);
  for (const s of snaps) {
    if (!s.empty) return s.docs[0].id;
  }
  return null;
}

async function sendUserFcmPush(
  uid: string,
  title: string,
  body: string,
  data: Record<string, string>
): Promise<void> {
  if (!uid) return;
  try {
    const userSnap = await db().collection("users").doc(uid).get();
    const u = userSnap.data() ?? {};
    const tokens = new Set<string>();
    if (typeof u.fcmToken === "string" && u.fcmToken.trim()) {
      tokens.add(u.fcmToken.trim());
    }
    if (Array.isArray(u.fcmTokens)) {
      for (const t of u.fcmTokens) {
        if (typeof t === "string" && t.trim()) tokens.add(t.trim());
      }
    }
    if (tokens.size === 0) return;
    await admin.messaging().sendEachForMulticast({
      tokens: Array.from(tokens),
      notification: { title, body },
      data,
      android: {
        priority: "high",
        notification: { channelId: "sese_high_priority", sound: "default" },
      },
      apns: {
        payload: { aps: { sound: "default", contentAvailable: true } },
      },
    });
  } catch (e) {
    console.warn(`pinRequests: FCM push failed for ${uid}:`, e);
  }
}

function haversineKm(lat1: number, lng1: number, lat2: number, lng2: number): number {
  const R = 6371;
  const toRad = (deg: number) => (deg * Math.PI) / 180;
  const dLat = toRad(lat2 - lat1);
  const dLng = toRad(lng2 - lng1);
  const a =
    Math.sin(dLat / 2) ** 2 +
    Math.cos(toRad(lat1)) * Math.cos(toRad(lat2)) * Math.sin(dLng / 2) ** 2;
  return R * 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a));
}

function setCors(res: any) {
  res.set("Access-Control-Allow-Origin", "*");
  res.set("Access-Control-Allow-Methods", "GET, POST, OPTIONS");
  res.set("Access-Control-Allow-Headers", "Content-Type");
}

// ── 1. Create Pending Pin Request (Callable) ─────────────────────────────────

export const createPendingPinRequest = guardedOnCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Sign in to request an address.");
  }
  const initiatorId = request.auth.uid;
  const cfg = await getRequestAddressConfig();
  if (!cfg.enabled) {
    throw new HttpsError(
      "failed-precondition",
      "Request Address is currently unavailable."
    );
  }

  const d = (request.data ?? {}) as Record<string, any>;
  const serviceTypeRaw = String(d.serviceType ?? "send_item").toLowerCase();
  const serviceType: "ride" | "send_item" | "receive_item" =
    serviceTypeRaw === "ride"
      ? "ride"
      : serviceTypeRaw === "receive_item"
        ? "receive_item"
        : "send_item";

  const selectedVehicleTypes: string[] = Array.isArray(d.selectedVehicleTypes)
    ? d.selectedVehicleTypes
        .map((v: unknown) => String(v ?? "").trim().toLowerCase())
        .filter(Boolean)
    : [];
  if (selectedVehicleTypes.length === 0) {
    throw new HttpsError(
      "invalid-argument",
      "Select at least one vehicle type."
    );
  }

  const coords = d.initiatorCoords ?? {};
  const initLat = Number(coords.lat);
  const initLng = Number(coords.lng);
  if (!Number.isFinite(initLat) || !Number.isFinite(initLng)) {
    throw new HttpsError("invalid-argument", "Valid GPS coordinates are required.");
  }

  const targetPhoneRaw = String(d.targetPhone ?? "").trim();
  const targetPhoneNorm = normalizePhone(targetPhoneRaw);
  if (targetPhoneNorm.length < 7) {
    throw new HttpsError("invalid-argument", "Enter a valid phone number.");
  }

  // Enforce maxActiveRequestsPerUser
  const now = new Date();
  const activeSnap = await db()
    .collection("pending_pin_requests")
    .where("initiatorId", "==", initiatorId)
    .where("status", "==", "awaiting_pin")
    .get();
  const unexpiredActive = activeSnap.docs.filter((doc) => {
    const exp = doc.data().expiresAt?.toDate?.();
    return !exp || exp > now;
  });
  if (unexpiredActive.length >= cfg.maxActiveRequestsPerUser) {
    throw new HttpsError(
      "resource-exhausted",
      `You already have ${cfg.maxActiveRequestsPerUser} active address requests. Wait for one to be accepted or expire.`
    );
  }

  const [initUserSnap, targetUserId] = await Promise.all([
    db().collection("users").doc(initiatorId).get(),
    resolveRegisteredUidByPhone(targetPhoneRaw),
  ]);
  const initUser = initUserSnap.data() ?? {};
  const initiatorName = String(
    initUser.fullName ??
      initUser.displayName ??
      [initUser.firstName, initUser.lastName].filter(Boolean).join(" ") ??
      "SeSe User"
  ).trim() || "SeSe User";
  const initiatorPhone = String(
    initUser.phoneNumberE164 ?? initUser.phoneNumber ?? ""
  ).trim();

  const payerRole =
    serviceType === "ride"
      ? "sender"
      : String(d.payerRole ?? "sender").toLowerCase() === "receiver"
        ? "receiver"
        : "sender";

  const expiresAt = new Date(now.getTime() + cfg.holdTimeoutMinutes * 60 * 1000);
  const ref = db().collection("pending_pin_requests").doc();

  await ref.set({
    requestId: ref.id,
    initiatorId,
    initiatorName,
    initiatorPhone,
    initiatorCoords: { lat: initLat, lng: initLng },
    initiatorAddress: String(d.initiatorAddress ?? "").trim(),
    serviceType,
    selectedVehicleTypes,
    paymentMethod: "cash",
    payerRole,
    targetPhone: targetPhoneRaw,
    targetPhoneNormalized: targetPhoneNorm,
    targetName: String(d.targetName ?? "").trim(),
    targetUserId: targetUserId && targetUserId !== initiatorId ? targetUserId : null,
    targetCoords: null,
    targetAddress: null,
    status: "awaiting_pin",
    holdTimeoutMinutes: cfg.holdTimeoutMinutes,
    allowWebPinAdjustment: cfg.allowWebPinAdjustment,
    tripId: null,
    createdAt: admin.firestore.FieldValue.serverTimestamp(),
    expiresAt: admin.firestore.Timestamp.fromDate(expiresAt),
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
  });

  // Ring registered SeSe Ride recipient immediately via high-priority FCM
  const registeredRecipientUid =
    targetUserId && targetUserId !== initiatorId ? targetUserId : null;
  if (registeredRecipientUid) {
    const kindLabel =
      serviceType === "ride"
        ? "Ride Destination"
        : serviceType === "receive_item"
          ? "Package Pickup"
          : "Package Drop-off";
    await sendUserFcmPush(
      registeredRecipientUid,
      `${initiatorName} requested your location`,
      `Tap to share your pin for ${kindLabel} on SeSe Ride.`,
      {
        type: "incoming_pin_request",
        requestId: ref.id,
        serviceType,
        initiatorName,
      }
    );
  }

  return {
    requestId: ref.id,
    shareUrl: `https://sesetech.com/pin/${ref.id}`,
    holdTimeoutMinutes: cfg.holdTimeoutMinutes,
    recipientRegistered: Boolean(registeredRecipientUid),
  };
});

/**
 * Callable: retryPendingPinRequest
 * Resets an awaiting or expired `pending_pin_requests/{requestId}` owned by
 * the authenticated initiator, extends `expiresAt`, and re-rings any registered
 * recipient via FCM.
 */
export const retryPendingPinRequest = guardedOnCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Authentication required.");
  }
  const uid = request.auth.uid;
  const requestId = String(request.data?.requestId ?? "").trim();
  if (!requestId) {
    throw new HttpsError("invalid-argument", "requestId is required.");
  }

  const cfg = await getRequestAddressConfig();
  if (!cfg.enabled) {
    throw new HttpsError("failed-precondition", "Request Address is currently disabled.");
  }

  const ref = db().collection("pending_pin_requests").doc(requestId);
  const now = new Date();
  const expiresAt = new Date(now.getTime() + cfg.holdTimeoutMinutes * 60 * 1000);

  let reqData: Record<string, any> = {};
  await db().runTransaction(async (tx) => {
    const snap = await tx.get(ref);
    if (!snap.exists) {
      throw new HttpsError("not-found", "Address request not found.");
    }
    const d = snap.data() ?? {};
    if (String(d.initiatorId ?? "") !== uid) {
      throw new HttpsError("permission-denied", "Only the sender can retry this request.");
    }
    const st = String(d.status ?? "");
    if (st !== "awaiting_pin" && st !== "expired") {
      throw new HttpsError(
        "failed-precondition",
        "This address request can no longer be retried."
      );
    }
    reqData = d;
    tx.update(ref, {
      status: "awaiting_pin",
      holdTimeoutMinutes: cfg.holdTimeoutMinutes,
      createdAt: admin.firestore.FieldValue.serverTimestamp(),
      expiresAt: admin.firestore.Timestamp.fromDate(expiresAt),
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    });
  });

  const targetUserId = String(reqData.targetUserId ?? "").trim();
  if (targetUserId && targetUserId !== uid) {
    const initiatorName = String(reqData.initiatorName ?? "SeSe User").trim() || "SeSe User";
    const serviceType = String(reqData.serviceType ?? "send_item");
    const kindLabel =
      serviceType === "ride"
        ? "Ride Destination"
        : serviceType === "receive_item"
          ? "Package Pickup"
          : "Package Drop-off";
    await sendUserFcmPush(
      targetUserId,
      `${initiatorName} requested your location`,
      `Tap to share your pin for ${kindLabel} on SeSe Ride.`,
      {
        type: "incoming_pin_request",
        requestId,
        serviceType,
        initiatorName,
      }
    ).catch(() => {});
  }

  return {
    requestId,
    holdTimeoutMinutes: cfg.holdTimeoutMinutes,
    expiresAtMs: expiresAt.getTime(),
  };
});

// ── 2. Public Web GET Metadata (`/pin/:requestId`) ───────────────────────────

export const getPublicPinRequest = onRequest(async (req, res) => {
  setCors(res);
  if (req.method === "OPTIONS") {
    res.status(204).send("");
    return;
  }
  const requestId = String(req.query.id ?? "").trim();
  if (!requestId) {
    res.status(400).json({ error: "Missing request id." });
    return;
  }
  const snap = await db().collection("pending_pin_requests").doc(requestId).get();
  if (!snap.exists) {
    res.status(404).json({ error: "Location request not found." });
    return;
  }
  const d = snap.data()!;
  const expiresAtDate: Date | null = d.expiresAt?.toDate?.() ?? null;
  const isExpired = expiresAtDate != null && Date.now() > expiresAtDate.getTime();
  // Return ONLY non-sensitive metadata
  res.status(200).json({
    requestId: snap.id,
    initiatorName: String(d.initiatorName ?? "SeSe User"),
    serviceType: String(d.serviceType ?? "send_item"),
    payerRole: String(d.payerRole ?? "sender"),
    status: isExpired && d.status === "awaiting_pin" ? "expired" : String(d.status ?? "awaiting_pin"),
    isExpired,
    expiresAt: expiresAtDate ? expiresAtDate.toISOString() : null,
    allowWebPinAdjustment: d.allowWebPinAdjustment !== false,
  });
});

// ── 3. Public Web POST Confirm (`/pin/:requestId`) ───────────────────────────

export const confirmPublicPinRequest = onRequest(async (req, res) => {
  setCors(res);
  if (req.method === "OPTIONS") {
    res.status(204).send("");
    return;
  }
  if (req.method !== "POST") {
    res.status(405).json({ error: "Method not allowed." });
    return;
  }
  const body = (req.body ?? {}) as Record<string, any>;
  const requestId = String(body.requestId ?? "").trim();
  const targetLat = Number(body.targetCoords?.lat);
  const targetLng = Number(body.targetCoords?.lng);
  const targetAddress = String(body.targetAddress ?? "").trim().slice(0, 300);
  const targetName = String(body.targetName ?? "").trim().slice(0, 120);

  if (
    !requestId ||
    !Number.isFinite(targetLat) ||
    !Number.isFinite(targetLng) ||
    targetLat < -90 || targetLat > 90 ||
    targetLng < -180 || targetLng > 180 ||
    (targetLat === 0 && targetLng === 0)
  ) {
    res.status(400).json({ error: "Valid requestId and GPS coordinates are required." });
    return;
  }

  const ref = db().collection("pending_pin_requests").doc(requestId);
  try {
    await db().runTransaction(async (tx) => {
      const snap = await tx.get(ref);
      if (!snap.exists) throw new Error("NOT_FOUND");
      const d = snap.data()!;
      if (d.status !== "awaiting_pin") throw new Error("ALREADY_HANDLED");
      if (d.allowWebPinAdjustment === false) throw new Error("WEB_DISABLED");
      const exp: Date | null = d.expiresAt?.toDate?.() ?? null;
      if (exp && Date.now() > exp.getTime()) {
        tx.update(ref, {
          status: "expired",
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        });
        throw new Error("EXPIRED");
      }
      tx.update(ref, {
        targetCoords: { lat: targetLat, lng: targetLng },
        targetAddress:
          targetAddress || `${targetLat.toFixed(5)}, ${targetLng.toFixed(5)}`,
        ...(targetName ? { targetName } : {}),
        status: "accepted",
        acceptedAt: admin.firestore.FieldValue.serverTimestamp(),
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      });
    });
    res.status(200).json({ ok: true });
  } catch (e: any) {
    const msg = String(e?.message ?? "");
    if (msg === "NOT_FOUND") {
      res.status(404).json({ error: "Location request not found." });
    } else if (msg === "EXPIRED") {
      res.status(410).json({ error: "This location request has expired." });
    } else if (msg === "ALREADY_HANDLED") {
      res.status(409).json({ error: "This location request has already been handled." });
    } else if (msg === "WEB_DISABLED") {
      res.status(403).json({ error: "Web pin adjustment is disabled for this request." });
    } else {
      console.error("confirmPublicPinRequest error:", e);
      res.status(500).json({ error: "Could not confirm location." });
    }
  }
});

// ── 4. Auto-Fare & Immediate Driver Broadcast (`onPinRequestAccepted`) ───────

export const onPinRequestAccepted = onDocumentUpdated(
  "pending_pin_requests/{requestId}",
  async (event) => {
    const before = event.data?.before.data();
    const after = event.data?.after.data();
    if (!before || !after) return;

    if (before.status !== "awaiting_pin" || after.status !== "accepted") {
      return;
    }

    const requestId = event.params.requestId;
    const reqRef = db().collection("pending_pin_requests").doc(requestId);

    const cfg = await getRequestAddressConfig();
    if (!cfg.enabled) {
      console.warn(`onPinRequestAccepted(${requestId}): feature disabled.`);
      return;
    }

    // Verify expiry & claim idempotently inside a transaction
    const tripRef = db().collection("trips").doc();
    const claimed = await db().runTransaction(async (tx) => {
      const snap = await tx.get(reqRef);
      const cur = snap.data();
      if (!cur || cur.status !== "accepted" || cur.tripId) return false;
      const exp: Date | null = cur.expiresAt?.toDate?.() ?? null;
      if (exp && Date.now() > exp.getTime()) {
        tx.update(reqRef, {
          status: "expired",
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        });
        return false;
      }
      tx.update(reqRef, {
        tripId: tripRef.id,
        status: "broadcasted",
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      });
      return true;
    });
    if (!claimed) return;

    const serviceType: "ride" | "send_item" | "receive_item" =
      after.serviceType === "ride"
        ? "ride"
        : after.serviceType === "receive_item"
          ? "receive_item"
          : "send_item";

    const initCoords = after.initiatorCoords ?? { lat: 6.5244, lng: 3.3792 };
    const tgtCoords = after.targetCoords ?? { lat: 6.5244, lng: 3.3792 };

    // Assign Pickup & Drop-off
    const isReceive = serviceType === "receive_item";
    const pickupCoords = isReceive ? tgtCoords : initCoords;
    const dropoffCoords = isReceive ? initCoords : tgtCoords;
    const pickupAddress = String(
      isReceive ? after.targetAddress : after.initiatorAddress
    ).trim() || `${pickupCoords.lat}, ${pickupCoords.lng}`;
    const dropoffAddress = String(
      isReceive ? after.initiatorAddress : after.targetAddress
    ).trim() || `${dropoffCoords.lat}, ${dropoffCoords.lng}`;
    const pickupPhone = String(
      isReceive ? after.targetPhone : after.initiatorPhone
    ).trim();
    const dropoffPhone = String(
      isReceive ? after.initiatorPhone : after.targetPhone
    ).trim();
    const pickupName = String(
      isReceive ? after.targetName : after.initiatorName
    ).trim();
    const dropoffName = String(
      isReceive ? after.initiatorName : after.targetName
    ).trim();

    // Compute route distance/duration & per-vehicle fixed upfront fares
    const straightKm = haversineKm(
      Number(pickupCoords.lat),
      Number(pickupCoords.lng),
      Number(dropoffCoords.lat),
      Number(dropoffCoords.lng)
    );
    const distanceKm = Math.max(0.5, Math.round(straightKm * 1.3 * 10) / 10);
    const durationMins = Math.max(2, Math.round((distanceKm / 25) * 60));

    const selectedVehicleTypes: string[] = Array.isArray(after.selectedVehicleTypes) &&
      after.selectedVehicleTypes.length > 0
      ? after.selectedVehicleTypes.map((v: unknown) => String(v).toLowerCase())
      : [serviceType === "ride" ? "comfort" : "motorcycle"];

    const computedTiers = await computeFares({
      serviceType,
      selectedTiers: selectedVehicleTypes,
      distanceKm,
      durationMins,
    });

    // Check initiator negative wallet balance + phone privacy + counterparty match
    const initiatorId = String(after.initiatorId ?? "");
    let recoveredDebt = 0;
    let initUserData: Record<string, unknown> = {};
    try {
      const [uSnap, wSnap] = await Promise.all([
        db().collection("users").doc(initiatorId).get(),
        db().collection("wallets").doc(initiatorId).get(),
      ]);
      initUserData = (uSnap.data() ?? {}) as Record<string, unknown>;
      const uDebt = Math.max(0, Number(initUserData.outstandingNegativeBalance ?? 0));
      const wData = wSnap.data() ?? {};
      const creditBal =
        typeof wData.seseCredits === "number" ? wData.seseCredits : 0;
      const wDebt = creditBal < 0 ? Math.abs(creditBal) : 0;
      recoveredDebt = Math.max(uDebt, wDebt);
    } catch (_) {}

    const rawCounterpartyCandidate = String(
      after.targetUserId ?? after.acceptedByUid ?? ""
    ).trim();
    const resolvedCounterparty =
      rawCounterpartyCandidate && rawCounterpartyCandidate !== initiatorId
        ? rawCounterpartyCandidate
        : await resolveRegisteredUidByPhone(String(after.targetPhone ?? ""));
    const counterpartyUserId =
      resolvedCounterparty && resolvedCounterparty !== initiatorId
        ? resolvedCounterparty
        : null;

    const [hidePhone, customerPhotoUrl] = await Promise.all([
      hidePhonesEnabled(initiatorId),
      resolveAndSyncUserPhotoUrl(
        initiatorId,
        initUserData,
        String(after.initiatorName ?? "Customer")
      ),
    ]);

    const [pickupContact, dropoffContact] = await Promise.all([
      isReceive
        ? buildTripContact({
            uid: counterpartyUserId,
            fallbackName: pickupName || "Pickup Contact",
            fallbackPhone: pickupPhone,
            hidePhone,
            preferFallbackName: Boolean(pickupName),
          })
        : buildTripContact({
            uid: initiatorId,
            fallbackName: pickupName || String(after.initiatorName ?? "Customer"),
            fallbackPhone: pickupPhone,
            fallbackPhotoUrl: customerPhotoUrl,
            hidePhone,
          }),
      isReceive
        ? buildTripContact({
            uid: initiatorId,
            fallbackName: dropoffName || String(after.initiatorName ?? "Customer"),
            fallbackPhone: dropoffPhone,
            fallbackPhotoUrl: customerPhotoUrl,
            hidePhone,
          })
        : buildTripContact({
            uid: counterpartyUserId,
            fallbackName: dropoffName || "Drop-off Contact",
            fallbackPhone: dropoffPhone,
            hidePhone,
            preferFallbackName: Boolean(dropoffName),
          }),
    ]);

    const rawInitiatorPhone = String(after.initiatorPhone ?? "").trim();
    const safeCustomerPhone =
      hidePhone && rawInitiatorPhone ? maskPhone(rawInitiatorPhone) : rawInitiatorPhone;
    const rawTargetPhone = String(after.targetPhone ?? "").trim();
    const safeCounterpartyPhone =
      hidePhone && rawTargetPhone ? maskPhone(rawTargetPhone) : rawTargetPhone;
    const safePickupPhone = pickupContact.phone;
    const safeDropoffPhone = dropoffContact.phone;

    const vehicleBaseFares: Record<string, number> = {};
    const vehicleTotalFares: Record<string, number> = {};
    for (const vKey of selectedVehicleTypes) {
      const match = computedTiers.find(
        (t) => String(t.tierId).toLowerCase() === vKey
      );
      const base = Number(match?.fareAmount ?? computedTiers[0]?.fareAmount ?? 1000);
      vehicleBaseFares[vKey] = base;
      vehicleTotalFares[vKey] = base + recoveredDebt;
    }
    const primaryKey = selectedVehicleTypes[0];
    const baseFare = vehicleBaseFares[primaryKey] ?? 1000;
    const totalFare = vehicleTotalFares[primaryKey] ?? (baseFare + recoveredDebt);

    const payerRole =
      serviceType === "ride"
        ? "sender"
        : String(after.payerRole ?? "sender") === "receiver"
          ? "receiver"
          : "sender";
    const paymentMode = payerRole === "receiver" ? "receiver_pays" : "sender_pays";
    const collectAt = payerRole === "receiver" ? "dropoff" : "pickup";

    const participantUids = Array.from(
      new Set([initiatorId, ...(counterpartyUserId ? [counterpartyUserId] : [])])
    );

    if (counterpartyUserId && after.targetUserId !== counterpartyUserId) {
      await reqRef.update({ targetUserId: counterpartyUserId }).catch(() => {});
    }

    const tripDoc: Record<string, any> = {
      customerId: initiatorId,
      senderUid: isReceive && counterpartyUserId ? counterpartyUserId : initiatorId,
      ...(counterpartyUserId && !isReceive ? { recipientUid: counterpartyUserId } : {}),
      ...(counterpartyUserId ? { counterpartyUserId } : {}),
      ...(safeCounterpartyPhone ? { counterpartyPhone: safeCounterpartyPhone } : {}),
      participantUids,
      pickupContact,
      dropoffContact,
      phoneMasked: hidePhone,
      customerName: String(after.initiatorName ?? "Customer"),
      ...(customerPhotoUrl ? { customerPhotoUrl } : {}),
      customerPhone: safeCustomerPhone,
      pickupAddress,
      dropoffAddress,
      pickupLat: Number(pickupCoords.lat),
      pickupLng: Number(pickupCoords.lng),
      dropoffLat: Number(dropoffCoords.lat),
      dropoffLng: Number(dropoffCoords.lng),
      pickup: {
        lat: Number(pickupCoords.lat),
        lng: Number(pickupCoords.lng),
        address: pickupAddress,
        name: pickupContact.name,
        phone: safePickupPhone,
      },
      dropoff: {
        lat: Number(dropoffCoords.lat),
        lng: Number(dropoffCoords.lng),
        address: dropoffAddress,
        name: dropoffContact.name,
        phone: safeDropoffPhone,
      },
      pickupName: pickupContact.name,
      dropoffName: dropoffContact.name,
      pickupPhone: safePickupPhone,
      dropoffPhone: safeDropoffPhone,
      serviceType,
      status: "SEARCHING_DRIVER",
      broadcastReady: true,
      paymentMethod: "cash",
      paymentMode,
      paymentStatus: "cash",
      chargeStatus: "cash",
      payerRole,
      collectAt,
      cashToCollect: totalFare,
      selectedTiers: selectedVehicleTypes,
      selectedVehicleTypes,
      vehicleCategory: primaryKey,
      fareTiers: computedTiers,
      vehicleBaseFares,
      vehicleTotalFares,
      negativeWalletDebt: recoveredDebt,
      outstandingBalance: recoveredDebt,
      outstanding_debt: recoveredDebt,
      outstandingDebt: recoveredDebt,
      recoveredDebt,
      base_trip_fare: baseFare,
      baseTripFare: baseFare,
      baseFare,
      broadcast_fare: baseFare,
      broadcastFare: baseFare,
      fareAmount: baseFare,
      proposedFare: baseFare,
      baselineFare: baseFare,
      total_collectible_fare: totalFare,
      totalCollectibleFare: totalFare,
      totalFare,
      fareFormatted: `₦${baseFare.toLocaleString()}`,
      broadcastFareFormatted: `₦${baseFare.toLocaleString()}`,
      totalCollectibleFareFormatted: `₦${totalFare.toLocaleString()}`,
      distanceKm,
      durationMins,
      allowBidding: true,
      allow_bidding: true,
      sourcePinRequestId: requestId,
      declineCount: 0,
      reassignmentCount: 0,
      attemptedDriverIds: [],
      driver: null,
      driverLocation: null,
      createdAt: admin.firestore.FieldValue.serverTimestamp(),
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    };

    await tripRef.set(tripDoc);

    // Trigger existing driver broadcast pipeline immediately
    try {
      const tuning = await getDispatchTuning();
      await advanceSequentialDispatch(tripRef, tripDoc, tuning);
    } catch (e) {
      console.error(`onPinRequestAccepted(${requestId}): broadcast trigger error:`, e);
    }

    // Notify initiator (and registered recipient) immediately
    const fareValues = Object.values(vehicleTotalFares);
    const minFare = Math.min(...fareValues);
    const maxFare = Math.max(...fareValues);
    const fareSummary =
      minFare === maxFare
        ? `₦${minFare.toLocaleString()}`
        : `₦${minFare.toLocaleString()} – ₦${maxFare.toLocaleString()}`;

    await sendUserFcmPush(
      initiatorId,
      "Location Confirmed — Finding Driver!",
      `Address confirmed! Expected fare: ${fareSummary} (Cash). Broadcasting to nearby drivers now.`,
      { type: "pin_request_broadcasted", tripId: tripRef.id, requestId }
    );

    if (counterpartyUserId && counterpartyUserId !== initiatorId) {
      await sendUserFcmPush(
        counterpartyUserId,
        "Location Shared — Driver Search Started",
        `We're matching a nearby driver now. Expected fare: ${fareSummary} (Cash).`,
        { type: "pin_request_broadcasted", tripId: tripRef.id, requestId }
      );
    }
  }
);

// ── 5. Automatic Dynamic Expiration Cleanup (Every 5 Minutes) ────────────────

export const expirePendingPinRequests = onSchedule(
  {
    schedule: "every 5 minutes",
    timeZone: "UTC",
    timeoutSeconds: 120,
    memory: "256MiB",
  },
  async () => {
    const nowTs = admin.firestore.Timestamp.now();
    const expiredSnap = await db()
      .collection("pending_pin_requests")
      .where("status", "==", "awaiting_pin")
      .where("expiresAt", "<=", nowTs)
      .limit(100)
      .get();

    if (expiredSnap.empty) return;

    for (const doc of expiredSnap.docs) {
      const d = doc.data();
      try {
        await doc.ref.update({
          status: "expired",
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        });
        const initiatorId = String(d.initiatorId ?? "");
        const targetPhone = String(d.targetPhone ?? "the recipient");
        const holdMins = Number(d.holdTimeoutMinutes ?? 30);
        if (initiatorId) {
          await sendUserFcmPush(
            initiatorId,
            "Address Request Expired",
            `Your address request to ${targetPhone} expired after ${holdMins} minutes.`,
            { type: "pin_request_expired", requestId: doc.id }
          );
        }
      } catch (e) {
        console.warn(`expirePendingPinRequests error for ${doc.id}:`, e);
      }
    }
  }
);
