import * as admin from "firebase-admin";
import * as crypto from "crypto";
import { onDocumentUpdated } from "firebase-functions/v2/firestore";
import { HttpsError, onRequest } from "firebase-functions/v2/https";
import { guardedOnCall, requireAccountActive } from "./accountGuard";

const db = () => admin.firestore();

// Default to the live `sese-ride` Firebase Hosting origin where `/track/**`
// and `/api/shared-trip` are deployed (`sesetech.com` is hosted separately by
// the `sesetech-web` corporate site). Override via `TRIP_SHARE_BASE_URL` if a
// custom domain is later bound directly to Firebase project `sese-ride`.
const SHARE_BASE_URL = (process.env.TRIP_SHARE_BASE_URL ?? "https://sese-ride.web.app").replace(/\/+$/, "");
const SHARE_FALLBACK_URL = "https://sese-ride.firebaseapp.com";
const SHARE_TTL_MS = 24 * 60 * 60 * 1000; // 24 hours max ceiling
const TOKEN_REGEX = /^[A-Za-z0-9_-]{16,64}$/;

const TERMINAL_STATUSES = new Set([
  "COMPLETED",
  "CANCELLED",
  "CANCELLED_WAITING_CASH_SETTLEMENT",
  "EXPIRED",
  "RETURNED_TO_CUSTOMER",
]);

const ACTIVE_DRIVER_STATUSES = new Set([
  "DRIVER_ACCEPTED",
  "DRIVER_ARRIVING",
  "DRIVER_ARRIVED",
  "IN_PROGRESS",
  "pending_customer_approval",
]);

function firstNameOnly(raw: unknown, fallback: string): string {
  const s = String(raw ?? "").trim();
  if (!s) return fallback;
  return s.split(/\s+/)[0] || fallback;
}

function toFiniteNumber(raw: unknown): number | null {
  if (typeof raw === "number" && Number.isFinite(raw)) return raw;
  if (typeof raw === "string" && raw.trim() !== "") {
    const n = Number(raw);
    if (Number.isFinite(n)) return n;
  }
  return null;
}

function toMillis(raw: unknown): number {
  if (typeof raw === "number" && Number.isFinite(raw)) return raw;
  if (raw && typeof (raw as { toMillis?: () => number }).toMillis === "function") {
    return (raw as { toMillis: () => number }).toMillis();
  }
  if (raw instanceof Date) return raw.getTime();
  return 0;
}

function humanStatusLabel(status: string, serviceType: string): string {
  const isDelivery = serviceType !== "ride";
  switch (status) {
    case "SEARCHING_DRIVER":
    case "WAITING_FOR_ACCEPTANCE":
    case "MARKETPLACE_OPEN":
    case "MARKETPLACE_LIST":
    case "NEEDS_CUSTOMER_ACTION":
      return isDelivery ? "Finding a courier" : "Finding a driver";
    case "DRIVER_ACCEPTED":
      return isDelivery ? "Courier assigned" : "Driver assigned";
    case "DRIVER_ARRIVING":
      return isDelivery ? "Courier on the way to pickup" : "Driver on the way";
    case "DRIVER_ARRIVED":
      return isDelivery ? "Courier arrived at pickup" : "Driver has arrived";
    case "IN_PROGRESS":
    case "pending_customer_approval":
      return isDelivery ? "Package in transit" : "Trip in progress";
    case "COMPLETED":
      return isDelivery ? "Delivered" : "Trip completed";
    case "CANCELLED":
    case "CANCELLED_WAITING_CASH_SETTLEMENT":
      return "Trip cancelled";
    case "EXPIRED":
    case "RETURNED_TO_CUSTOMER":
      return "Trip ended";
    default:
      return "Live trip";
  }
}

function resolveParticipantRole(
  uid: string,
  tripData: admin.firestore.DocumentData
): "customer" | "driver" | "sender" | "recipient" | null {
  const customerId = String(tripData.customerId ?? "");
  if (customerId && customerId === uid) return "customer";

  const driverId = String(tripData.driver?.driverId ?? tripData.driverId ?? "");
  if (driverId && driverId === uid) return "driver";

  const participantUids = Array.isArray(tripData.participantUids)
    ? tripData.participantUids.map((v: unknown) => String(v))
    : [];
  if (participantUids.includes(uid)) {
    if (String(tripData.senderUid ?? "") === uid) return "sender";
    if (String(tripData.recipientUid ?? "") === uid) return "recipient";
    return "recipient";
  }
  return null;
}

function buildPublicDriverSummary(
  tripData: admin.firestore.DocumentData
): Record<string, unknown> | null {
  const driverMap =
    tripData.driver && typeof tripData.driver === "object"
      ? (tripData.driver as Record<string, unknown>)
      : null;
  const driverId = String(driverMap?.driverId ?? tripData.driverId ?? "").trim();
  if (!driverId) return null;

  const fullName = String(driverMap?.fullName ?? tripData.driverName ?? "Driver");
  const make = String(driverMap?.vehicleMake ?? driverMap?.make ?? "").trim();
  const model = String(driverMap?.vehicleModel ?? driverMap?.model ?? "").trim();
  const labelRaw = String(driverMap?.vehicleLabel ?? "").trim();
  const vehicleLabel = labelRaw || `${make} ${model}`.trim() || "SeSe Vehicle";
  const vehicleCategory = String(
    driverMap?.vehicleCategory ?? tripData.vehicleCategory ?? "car"
  )
    .trim()
    .toLowerCase();
  const plateNumber = String(
    driverMap?.plateNumber ?? driverMap?.licensePlate ?? tripData.vehiclePlate ?? ""
  ).trim();
  const vehicleColor = String(
    driverMap?.vehicleColor ?? driverMap?.color ?? ""
  ).trim();
  const rating = toFiniteNumber(driverMap?.rating ?? driverMap?.averageRating);
  const photoUrl = String(
    driverMap?.photoUrl ?? driverMap?.selfieUrl ?? ""
  ).trim();

  // Strictly public-safe fields — NEVER phone, email, UID, or license number.
  return {
    firstName: firstNameOnly(fullName, "Driver"),
    vehicleCategory: vehicleCategory || "car",
    vehicleLabel,
    vehicleColor,
    plateNumber,
    rating: rating !== null && rating > 0 ? Math.round(rating * 10) / 10 : null,
    photoUrl: photoUrl.startsWith("https://") ? photoUrl : "",
  };
}

/**
 * Callable: creates (or reuses) a secure, unguessable live-tracking link
 * for an active trip. Usable by the customer, linked sender/recipient, or
 * assigned driver.
 */
export const createTripShareLink = guardedOnCall<{ tripId?: string }>(
  async (request) => {
    if (!request.auth) {
      throw new HttpsError("unauthenticated", "Please sign in to share a trip.");
    }
    const uid = request.auth.uid;
    await requireAccountActive(uid);

    const tripId = String(request.data?.tripId ?? "").trim();
    if (!tripId) {
      throw new HttpsError("invalid-argument", "tripId is required.");
    }

    const tripSnap = await db().collection("trips").doc(tripId).get();
    if (!tripSnap.exists) {
      throw new HttpsError("not-found", "Trip not found.");
    }
    const tripData = tripSnap.data()!;
    const role = resolveParticipantRole(uid, tripData);
    if (!role) {
      throw new HttpsError(
        "permission-denied",
        "You are not authorized to share this trip."
      );
    }

    const status = String(tripData.status ?? "SEARCHING_DRIVER");
    if (TERMINAL_STATUSES.has(status)) {
      throw new HttpsError(
        "failed-precondition",
        "This trip has already ended and can no longer be shared."
      );
    }

    const now = Date.now();
    // Single-field query on `tripId` (zero composite index required).
    const existingSnap = await db()
      .collection("trip_shares")
      .where("tripId", "==", tripId)
      .limit(50)
      .get();

    for (const doc of existingSnap.docs) {
      const d = doc.data();
      const exp = toMillis(d.expiresAt);
      if (
        d.createdByUid === uid &&
        d.active === true &&
        d.revoked !== true &&
        exp > now
      ) {
        return {
          token: doc.id,
          shareUrl: `${SHARE_BASE_URL}/track/${doc.id}`,
          fallbackUrl: `${SHARE_FALLBACK_URL}/track/${doc.id}`,
          expiresAt: exp,
          sharedByRole: String(d.sharedByRole ?? role),
        };
      }
    }

    // Resolve sharer's first name only for privacy-friendly display.
    let sharedByName = role === "driver" ? "Driver" : "SeSe User";
    try {
      const userSnap = await db().collection("users").doc(uid).get();
      if (userSnap.exists) {
        sharedByName = firstNameOnly(
          userSnap.data()?.fullName ?? userSnap.data()?.name,
          sharedByName
        );
      } else if (role === "driver") {
        sharedByName = firstNameOnly(
          tripData.driver?.fullName ?? tripData.driverName,
          "Driver"
        );
      } else if (role === "customer") {
        sharedByName = firstNameOnly(
          tripData.customer?.name ?? tripData.customerName,
          "SeSe User"
        );
      }
    } catch {
      // Non-fatal fallback.
    }

    // 192 bits of cryptographic entropy — URL-safe & non-guessable.
    const token = crypto.randomBytes(24).toString("base64url");
    const expiresAtMs = now + SHARE_TTL_MS;
    const serviceType = String(tripData.serviceType ?? "ride");

    await db()
      .collection("trip_shares")
      .doc(token)
      .set({
        token,
        tripId,
        orderCode: String(tripData.orderCode ?? tripData.displayOrderId ?? ""),
        serviceType,
        status,
        sharedByRole: role,
        sharedByName,
        createdByUid: uid,
        active: true,
        revoked: false,
        expiresAt: expiresAtMs,
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      });

    return {
      token,
      shareUrl: `${SHARE_BASE_URL}/track/${token}`,
      fallbackUrl: `${SHARE_FALLBACK_URL}/track/${token}`,
      expiresAt: expiresAtMs,
      sharedByRole: role,
    };
  }
);

/**
 * Callable: immediately revokes an active share link (or all links created by
 * the caller for `tripId`) so live tracking stops at once.
 */
export const revokeTripShareLink = guardedOnCall<{
  tripId?: string;
  token?: string;
}>(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Please sign in first.");
  }
  const uid = request.auth.uid;
  const token = String(request.data?.token ?? "").trim();
  const tripId = String(request.data?.tripId ?? "").trim();

  if (!token && !tripId) {
    throw new HttpsError("invalid-argument", "tripId or token is required.");
  }

  let targets: admin.firestore.QueryDocumentSnapshot[] = [];
  if (token) {
    if (!TOKEN_REGEX.test(token)) {
      throw new HttpsError("invalid-argument", "Invalid share token.");
    }
    const snap = await db().collection("trip_shares").doc(token).get();
    if (!snap.exists) return { ok: true, revokedCount: 0 };
    const d = snap.data()!;
    const tripSnap = await db().collection("trips").doc(String(d.tripId ?? "")).get();
    const role = tripSnap.exists ? resolveParticipantRole(uid, tripSnap.data()!) : null;
    if (d.createdByUid !== uid && role !== "customer" && role !== "driver") {
      throw new HttpsError("permission-denied", "Cannot revoke another user's share link.");
    }
    await snap.ref.set(
      {
        revoked: true,
        active: false,
        driverLocation: null,
        revokedAt: admin.firestore.FieldValue.serverTimestamp(),
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      },
      { merge: true }
    );
    return { ok: true, revokedCount: 1 };
  }

  const tripSnap = await db().collection("trips").doc(tripId).get();
  if (!tripSnap.exists) {
    throw new HttpsError("not-found", "Trip not found.");
  }
  const role = resolveParticipantRole(uid, tripSnap.data()!);
  if (!role) {
    throw new HttpsError("permission-denied", "Not authorized for this trip.");
  }

  const querySnap = await db()
    .collection("trip_shares")
    .where("tripId", "==", tripId)
    .limit(50)
    .get();
  targets = querySnap.docs.filter(
    (d) => d.data().createdByUid === uid && d.data().active === true
  );

  if (targets.length === 0) return { ok: true, revokedCount: 0 };

  const batch = db().batch();
  for (const doc of targets) {
    batch.set(
      doc.ref,
      {
        revoked: true,
        active: false,
        driverLocation: null,
        revokedAt: admin.firestore.FieldValue.serverTimestamp(),
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      },
      { merge: true }
    );
  }
  await batch.commit();
  return { ok: true, revokedCount: targets.length };
});

/**
 * Public read-only HTTP endpoint for third-party web browsers (`/track/<token>`).
 * Returns strictly filtered trip status and live driver movement while active,
 * and automatically scrubs live coordinates once the trip completes, cancels,
 * expires, or is revoked.
 */
export const getSharedTrip = onRequest({ cors: true }, async (req, res) => {
  res.setHeader("Cache-Control", "no-store, no-cache, must-revalidate, max-age=0");
  res.setHeader("X-Content-Type-Options", "nosniff");
  res.setHeader("Referrer-Policy", "no-referrer");

  if (req.method !== "GET") {
    res.status(405).json({ error: "method_not_allowed", message: "Use GET." });
    return;
  }

  const rawToken = String(req.query.token ?? "").trim();
  if (!TOKEN_REGEX.test(rawToken)) {
    res.status(400).json({
      error: "invalid_token",
      message: "This trip tracking link is malformed or incomplete.",
    });
    return;
  }

  try {
    const shareRef = db().collection("trip_shares").doc(rawToken);
    const shareSnap = await shareRef.get();
    if (!shareSnap.exists) {
      res.status(404).json({
        error: "not_found",
        message: "This trip link is invalid or no longer exists.",
      });
      return;
    }

    const shareData = shareSnap.data()!;
    const now = Date.now();
    const expiresAt = toMillis(shareData.expiresAt);

    if (shareData.revoked === true) {
      res.status(200).json({
        active: false,
        ended: true,
        reason: "revoked",
        message: "Live tracking was stopped by the person who shared this trip.",
        status: String(shareData.status ?? "ENDED"),
        statusLabel: "Sharing stopped",
        serviceType: String(shareData.serviceType ?? "ride"),
        orderCode: String(shareData.orderCode ?? ""),
        sharedByRole: String(shareData.sharedByRole ?? "customer"),
        sharedByName: String(shareData.sharedByName ?? ""),
        driver: null,
        driverLocation: null,
        pickup: null,
        dropoff: null,
      });
      return;
    }

    if (expiresAt > 0 && now > expiresAt) {
      if (shareData.active === true) {
        await shareRef.set(
          { active: false, driverLocation: null, updatedAt: admin.firestore.FieldValue.serverTimestamp() },
          { merge: true }
        );
      }
      res.status(200).json({
        active: false,
        ended: true,
        reason: "expired",
        message: "This trip tracking link has expired for privacy.",
        status: "EXPIRED",
        statusLabel: "Link expired",
        serviceType: String(shareData.serviceType ?? "ride"),
        orderCode: String(shareData.orderCode ?? ""),
        sharedByRole: String(shareData.sharedByRole ?? "customer"),
        sharedByName: String(shareData.sharedByName ?? ""),
        driver: null,
        driverLocation: null,
        pickup: null,
        dropoff: null,
      });
      return;
    }

    const tripId = String(shareData.tripId ?? "").trim();
    const tripSnap = tripId ? await db().collection("trips").doc(tripId).get() : null;
    if (!tripSnap || !tripSnap.exists) {
      res.status(404).json({
        error: "not_found",
        message: "This trip is no longer available.",
      });
      return;
    }

    const tripData = tripSnap.data()!;
    const status = String(tripData.status ?? "SEARCHING_DRIVER");
    const serviceType = String(tripData.serviceType ?? shareData.serviceType ?? "ride");
    const orderCode = String(
      tripData.orderCode ?? tripData.displayOrderId ?? shareData.orderCode ?? ""
    );
    const pickupAddr = String(tripData.pickup?.address ?? tripData.pickupAddress ?? "");
    const dropoffAddr = String(tripData.dropoff?.address ?? tripData.dropoffAddress ?? "");

    // Automatic privacy cutoff once the trip is completed, cancelled, or expired.
    if (TERMINAL_STATUSES.has(status) || shareData.active !== true) {
      if (shareData.active === true) {
        await shareRef.set(
          {
            active: false,
            status,
            driverLocation: null,
            endedAt: admin.firestore.FieldValue.serverTimestamp(),
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          },
          { merge: true }
        );
      }
      const driverSummary = buildPublicDriverSummary(tripData);
      res.status(200).json({
        active: false,
        ended: true,
        reason: status === "COMPLETED" ? "completed" : "cancelled",
        message:
          status === "COMPLETED"
            ? "This trip has been completed. Live location tracking has stopped for privacy."
            : "This trip is no longer active. Live location tracking has stopped.",
        status,
        statusLabel: humanStatusLabel(status, serviceType),
        serviceType,
        orderCode,
        sharedByRole: String(shareData.sharedByRole ?? "customer"),
        sharedByName: String(shareData.sharedByName ?? ""),
        pickup: { address: pickupAddr },
        dropoff: { address: dropoffAddr },
        driver: driverSummary
          ? {
              firstName: driverSummary.firstName,
              vehicleCategory: driverSummary.vehicleCategory,
              vehicleLabel: driverSummary.vehicleLabel,
            }
          : null,
        driverLocation: null,
        updatedAt: now,
      });
      return;
    }

    // Active trip: resolve freshest driver coordinates from trips + driver_status.
    const driverSummary = buildPublicDriverSummary(tripData);
    const driverId = String(tripData.driver?.driverId ?? tripData.driverId ?? "").trim();
    let driverLocation: {
      lat: number;
      lng: number;
      heading: number | null;
      updatedAt: number;
    } | null = null;

    if (driverId && ACTIVE_DRIVER_STATUSES.has(status)) {
      const tripLoc = tripData.driverLocation as Record<string, unknown> | undefined;
      const tripLat = toFiniteNumber(tripLoc?.lat ?? tripLoc?.latitude);
      const tripLng = toFiniteNumber(tripLoc?.lng ?? tripLoc?.longitude);
      const tripHeading = toFiniteNumber(tripLoc?.heading);
      const tripLocUpdatedAt = toMillis(tripLoc?.updatedAt);

      if (tripLat !== null && tripLng !== null && (tripLat !== 0 || tripLng !== 0)) {
        driverLocation = {
          lat: tripLat,
          lng: tripLng,
          heading: tripHeading,
          updatedAt: tripLocUpdatedAt,
        };
      }

      try {
        const dsSnap = await db().collection("driver_status").doc(driverId).get();
        if (dsSnap.exists) {
          const ds = dsSnap.data()!;
          const fix = (ds.lastFix && typeof ds.lastFix === "object"
            ? ds.lastFix
            : ds) as Record<string, unknown>;
          const dsLat = toFiniteNumber(fix.latitude ?? fix.lat);
          const dsLng = toFiniteNumber(fix.longitude ?? fix.lng);
          const dsHeading = toFiniteNumber(fix.heading);
          const dsUpdatedAt = toMillis(fix.updatedAt ?? ds.lastSeen ?? ds.updatedAt);

          if (
            dsLat !== null &&
            dsLng !== null &&
            (dsLat !== 0 || dsLng !== 0) &&
            (!driverLocation || dsUpdatedAt >= driverLocation.updatedAt)
          ) {
            driverLocation = {
              lat: dsLat,
              lng: dsLng,
              heading: dsHeading ?? driverLocation?.heading ?? null,
              updatedAt: dsUpdatedAt || now,
            };
          }
        }
      } catch {
        // Non-fatal; keep tripData.driverLocation.
      }
    }

    const pickupLat = toFiniteNumber(tripData.pickup?.lat);
    const pickupLng = toFiniteNumber(tripData.pickup?.lng);
    const dropoffLat = toFiniteNumber(tripData.dropoff?.lat);
    const dropoffLng = toFiniteNumber(tripData.dropoff?.lng);

    res.status(200).json({
      active: true,
      ended: false,
      status,
      statusLabel: humanStatusLabel(status, serviceType),
      serviceType,
      orderCode,
      sharedByRole: String(shareData.sharedByRole ?? "customer"),
      sharedByName: String(shareData.sharedByName ?? ""),
      pickup: {
        address: pickupAddr,
        lat: pickupLat,
        lng: pickupLng,
      },
      dropoff: {
        address: dropoffAddr,
        lat: dropoffLat,
        lng: dropoffLng,
      },
      driver: driverSummary,
      driverLocation,
      distanceKm: toFiniteNumber(tripData.distanceKm),
      durationMins: toFiniteNumber(tripData.durationMins),
      expiresAt,
      updatedAt: now,
    });
  } catch (err) {
    console.error("getSharedTrip error:", err);
    res.status(500).json({
      error: "internal_error",
      message: "Unable to load live trip right now. Please try again.",
    });
  }
});

/**
 * Firestore Trigger:
 * 1. Immediately expires & scrubs live coordinates from all `trip_shares`
 *    documents as soon as a trip completes, cancels, or expires.
 * 2. Keeps linked 3-way sender/recipient app users notified across key trip
 *    milestones (driver accepted, arrived, in progress, completed, cancelled).
 */
export const onTripStatusSyncShares = onDocumentUpdated(
  "trips/{tripId}",
  async (event) => {
    const before = event.data?.before.data();
    const after = event.data?.after.data();
    if (!before || !after) return;

    const beforeStatus = String(before.status ?? "");
    const afterStatus = String(after.status ?? "");
    if (beforeStatus === afterStatus) return;

    const tripId = event.params.tripId;

    // 1. Auto-scrub share docs on terminal transition.
    if (TERMINAL_STATUSES.has(afterStatus)) {
      try {
        const sharesSnap = await db()
          .collection("trip_shares")
          .where("tripId", "==", tripId)
          .limit(50)
          .get();

        const activeShares = sharesSnap.docs.filter(
          (doc) => doc.data().active === true
        );
        if (activeShares.length > 0) {
          const batch = db().batch();
          for (const doc of activeShares) {
            batch.set(
              doc.ref,
              {
                active: false,
                status: afterStatus,
                driverLocation: null,
                endedAt: admin.firestore.FieldValue.serverTimestamp(),
                updatedAt: admin.firestore.FieldValue.serverTimestamp(),
              },
              { merge: true }
            );
          }
          await batch.commit();
        }
      } catch (e) {
        console.warn(`onTripStatusSyncShares: scrub failed for ${tripId}: ${e}`);
      }
    }

    // 2. Notify linked 3-way participants (sender/recipient who are NOT the booker)
    //    on key milestones so their app updates immediately.
    const customerId = String(after.customerId ?? "");
    const participantUids = Array.isArray(after.participantUids)
      ? after.participantUids
          .map((v: unknown) => String(v))
          .filter((id: string) => id.length > 0 && id !== customerId)
      : [];

    if (participantUids.length === 0) return;

    const driverFirstName = firstNameOnly(
      after.driver?.fullName ?? after.driverName,
      "Your driver"
    );
    const serviceType = String(after.serviceType ?? "ride");
    const isDelivery = serviceType !== "ride";

    let title = "";
    let body = "";
    switch (afterStatus) {
      case "DRIVER_ACCEPTED":
        title = isDelivery ? "Courier Assigned" : "Driver Assigned";
        body = `${driverFirstName} accepted this trip. Open SeSe to track live.`;
        break;
      case "DRIVER_ARRIVED":
        title = isDelivery ? "Courier at Pickup" : "Driver Arrived";
        body = `${driverFirstName} has arrived at the pickup location.`;
        break;
      case "IN_PROGRESS":
        title = isDelivery ? "Package On the Way" : "Trip Started";
        body = `${driverFirstName} is now heading to the drop-off. Track live in SeSe.`;
        break;
      case "COMPLETED":
        title = isDelivery ? "Delivery Completed" : "Trip Completed";
        body = isDelivery
          ? "The package has been delivered."
          : "This shared trip has been completed.";
        break;
      case "CANCELLED":
      case "CANCELLED_WAITING_CASH_SETTLEMENT":
        title = "Trip Cancelled";
        body = "This shared trip was cancelled.";
        break;
      default:
        return;
    }

    await Promise.all(
      participantUids.map(async (uid: string) => {
        try {
          await admin.messaging().send({
            topic: `user_${uid}`,
            notification: { title, body },
            data: {
              type: "shared_trip_update",
              tripId,
              status: afterStatus,
            },
            android: {
              priority: "high",
              notification: {
                channelId: "sese_orders",
                sound: "default",
              },
            },
            apns: {
              payload: {
                aps: { sound: "default" },
              },
            },
          });
        } catch (e) {
          console.warn(`onTripStatusSyncShares: push to ${uid} failed: ${e}`);
        }
      })
    );
  }
);
