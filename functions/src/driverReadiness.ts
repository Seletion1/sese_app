import * as admin from "firebase-admin";
import { HttpsError } from "firebase-functions/v2/https";
import { guardedOnCall, hubAdminOnCall } from "./accountGuard";

export interface DriverReadinessConfig {
  enabled: boolean;
  acceptTimeoutSeconds: number;
  retryCooldownSeconds: number;
  maxConsecutiveAutoRetries: number;
  requireWalletCheck: boolean;
  sampleCustomerNames: string[];
  samplePickupLabel: string;
  sampleDropoffLabel: string;
}

export const DEFAULT_DRIVER_READINESS_CONFIG: DriverReadinessConfig = {
  enabled: true,
  acceptTimeoutSeconds: 30,
  retryCooldownSeconds: 120,
  maxConsecutiveAutoRetries: 3,
  requireWalletCheck: true,
  sampleCustomerNames: [
    "Amina O.",
    "Chinedu K.",
    "Tunde B.",
    "Zainab M.",
    "Emeka A.",
    "Funke D.",
  ],
  samplePickupLabel: "Your Current Location (Practice Pickup)",
  sampleDropoffLabel: "Your Current Location (Practice Drop-off)",
};

const VALID_TRANSITIONS: Record<string, string> = {
  pending: "accepted",
  accepted: "arrived",
  arrived: "picked_up",
  picked_up: "delivered",
};

const CLOSED_STATUSES = new Set([
  "delivered",
  "rejected",
  "expired",
  "cancelled_ineligible",
]);
const ACTIVE_STATUSES = new Set(["pending", "accepted", "arrived", "picked_up"]);

function db() {
  return admin.firestore();
}

function parseTimestampMillis(raw: unknown): number | null {
  if (!raw) return null;
  if (raw instanceof admin.firestore.Timestamp) return raw.toMillis();
  if (typeof raw === "object" && raw !== null && "toMillis" in raw) {
    const fn = (raw as { toMillis?: () => number }).toMillis;
    if (typeof fn === "function") return fn();
  }
  if (raw instanceof Date) return raw.getTime();
  return null;
}

export async function getDriverReadinessConfig(): Promise<DriverReadinessConfig> {
  try {
    const snap = await db().collection("appConfig").doc("driverReadiness").get();
    if (!snap.exists) return { ...DEFAULT_DRIVER_READINESS_CONFIG };
    const d = (snap.data() ?? {}) as Record<string, unknown>;
    const names = Array.isArray(d.sampleCustomerNames)
      ? d.sampleCustomerNames
          .map((n) => String(n ?? "").trim())
          .filter((n) => n.length > 0)
      : [];
    return {
      enabled: d.enabled !== false,
      acceptTimeoutSeconds:
        typeof d.acceptTimeoutSeconds === "number" &&
        Number.isFinite(d.acceptTimeoutSeconds) &&
        d.acceptTimeoutSeconds >= 10
          ? Math.min(120, Math.round(d.acceptTimeoutSeconds))
          : DEFAULT_DRIVER_READINESS_CONFIG.acceptTimeoutSeconds,
      retryCooldownSeconds:
        typeof d.retryCooldownSeconds === "number" &&
        Number.isFinite(d.retryCooldownSeconds) &&
        d.retryCooldownSeconds >= 10
          ? Math.min(3600, Math.round(d.retryCooldownSeconds))
          : DEFAULT_DRIVER_READINESS_CONFIG.retryCooldownSeconds,
      maxConsecutiveAutoRetries:
        typeof d.maxConsecutiveAutoRetries === "number" &&
        Number.isFinite(d.maxConsecutiveAutoRetries) &&
        d.maxConsecutiveAutoRetries >= 1
          ? Math.min(10, Math.round(d.maxConsecutiveAutoRetries))
          : DEFAULT_DRIVER_READINESS_CONFIG.maxConsecutiveAutoRetries,
      requireWalletCheck: d.requireWalletCheck !== false,
      sampleCustomerNames:
        names.length > 0
          ? names
          : [...DEFAULT_DRIVER_READINESS_CONFIG.sampleCustomerNames],
      samplePickupLabel:
        String(d.samplePickupLabel ?? "").trim() ||
        DEFAULT_DRIVER_READINESS_CONFIG.samplePickupLabel,
      sampleDropoffLabel:
        String(d.sampleDropoffLabel ?? "").trim() ||
        DEFAULT_DRIVER_READINESS_CONFIG.sampleDropoffLabel,
    };
  } catch {
    return { ...DEFAULT_DRIVER_READINESS_CONFIG };
  }
}

/**
 * Backward-compatible readiness gate:
 * - Legacy / existing drivers with missing `readinessCompleted` are exempt (`false`).
 * - Whenever `config.enabled === false`, nobody is blocked (`false`).
 * - Only newly approved or admin-reset drivers with `readinessCompleted === false`
 *   are blocked from live orders until they pass the 1-order practice ride.
 */
export function isDriverBlockedByReadiness(
  driverData: Record<string, unknown>,
  config: DriverReadinessConfig
): boolean {
  if (!config.enabled) return false;
  return driverData.readinessCompleted === false;
}

async function getMinWalletBalanceToOnline(): Promise<number> {
  try {
    const snap = await db().collection("system_configs").doc("financials").get();
    const raw =
      snap.data()?.minCreditUnitsToOnline ??
      snap.data()?.minWalletBalanceToOnline;
    if (typeof raw === "number" && Number.isFinite(raw)) return raw;
  } catch (_) {}
  return 0.0;
}

function isDriverApproved(driverData: Record<string, unknown>): boolean {
  const vStatus = String(driverData.verificationStatus ?? "").toLowerCase();
  const pStatus = String(driverData.profileStatus ?? "").toLowerCase();
  return (
    driverData.isProfileVerified === true ||
    vStatus === "approved" ||
    vStatus === "verified" ||
    pStatus === "approved" ||
    pStatus === "verified"
  );
}

function isDriverSuspendedOrBlocked(
  driverData: Record<string, unknown>,
  userData: Record<string, unknown>
): boolean {
  return (
    driverData.isSuspended === true ||
    driverData.isBanned === true ||
    driverData.accountStatus === "suspended" ||
    driverData.accountStatus === "banned" ||
    userData.isSuspended === true ||
    userData.isBanned === true ||
    userData.accountStatus === "suspended" ||
    userData.accountStatus === "banned"
  );
}

function serializeTrainingRide(
  rideId: string,
  d: Record<string, unknown>
): Record<string, unknown> {
  return {
    rideId,
    driverUid: String(d.driverUid ?? ""),
    sampleCustomerName: String(d.sampleCustomerName ?? "Practice Rider"),
    pickupLabel: String(d.pickupLabel ?? DEFAULT_DRIVER_READINESS_CONFIG.samplePickupLabel),
    dropoffLabel: String(d.dropoffLabel ?? DEFAULT_DRIVER_READINESS_CONFIG.sampleDropoffLabel),
    pickupLat: typeof d.pickupLat === "number" ? d.pickupLat : 0,
    pickupLng: typeof d.pickupLng === "number" ? d.pickupLng : 0,
    dropoffLat: typeof d.dropoffLat === "number" ? d.dropoffLat : 0,
    dropoffLng: typeof d.dropoffLng === "number" ? d.dropoffLng : 0,
    status: String(d.status ?? "pending"),
    pushSent: d.pushSent === true,
    pushError: d.pushError ?? null,
    createdAtMs: parseTimestampMillis(d.createdAt),
    expiresAtMs: parseTimestampMillis(d.expiresAt),
    completedAtMs: parseTimestampMillis(d.completedAt),
    failureReason: d.failureReason ?? null,
  };
}

/**
 * Starts or resumes the Driver Readiness Check 1-order practice ride.
 * - Uses driver's live `(lat, lng)` for BOTH pickup and drop-off (zero travel).
 * - Enforces all real-time eligibility rules (verified, non-suspended, read-only wallet check).
 * - Never writes to real `trips` / `orders` or deducts/credits wallet funds.
 */
export const startDriverReadinessRide = guardedOnCall(async (request) => {
  const uid = request.auth?.uid;
  if (!uid) {
    throw new HttpsError("unauthenticated", "Sign in to start the readiness check.");
  }

  const data = (request.data ?? {}) as Record<string, unknown>;
  const lat = Number(data.lat);
  const lng = Number(data.lng);
  const addressLabel = String(data.addressLabel ?? "").trim().slice(0, 140);
  const manualStart = data.manualStart === true;

  if (!Number.isFinite(lat) || !Number.isFinite(lng) || (lat === 0 && lng === 0)) {
    try {
      await db().collection("drivers").doc(uid).set(
        {
          readinessConsecutiveMisses: 0,
          readinessPaused: false,
          readinessRetryAvailableAt: null,
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );
    } catch (_) {}
    return {
      required: true,
      code: "needs_action",
      reason: "location_missing",
      message:
        "Almost ready — enable location access so we can start your same-location practice ride.",
    };
  }

  const config = await getDriverReadinessConfig();
  if (!config.enabled) {
    return { required: false, completed: true };
  }

  const minBalance = config.requireWalletCheck
    ? await getMinWalletBalanceToOnline()
    : 0;

  const firestore = db();
  const driverRef = firestore.collection("drivers").doc(uid);
  const userRef = firestore.collection("users").doc(uid);
  const walletRef = firestore.collection("wallets").doc(uid);

  const txResult = await firestore.runTransaction(async (tx) => {
    const [driverSnap, userSnap, walletSnap] = await Promise.all([
      tx.get(driverRef),
      tx.get(userRef),
      tx.get(walletRef),
    ]);

    if (!driverSnap.exists) {
      throw new HttpsError("not-found", "Driver profile not found.");
    }

    const driverData = (driverSnap.data() ?? {}) as Record<string, unknown>;
    const userData = (userSnap.data() ?? {}) as Record<string, unknown>;

    if (isDriverSuspendedOrBlocked(driverData, userData)) {
      throw new HttpsError(
        "permission-denied",
        "Your driver account is currently suspended or inactive."
      );
    }
    if (!isDriverApproved(driverData)) {
      throw new HttpsError(
        "failed-precondition",
        "Complete driver verification before starting the Readiness Check."
      );
    }

    // Legacy / already completed drivers are exempt
    if (driverData.readinessCompleted !== false) {
      return { kind: "not_required" as const };
    }

    const nowMs = Date.now();
    const activeRideId = String(driverData.readinessActiveRideId ?? "").trim();

    if (activeRideId) {
      const existingRef = firestore.collection("trainingRides").doc(activeRideId);
      const existingSnap = await tx.get(existingRef);
      if (existingSnap.exists) {
        const existingData = (existingSnap.data() ?? {}) as Record<string, unknown>;
        const st = String(existingData.status ?? "");
        const expMs = parseTimestampMillis(existingData.expiresAt);

        if (
          st === "accepted" ||
          st === "arrived" ||
          st === "picked_up" ||
          (st === "pending" && expMs !== null && expMs > nowMs)
        ) {
          return {
            kind: "resumed" as const,
            ride: serializeTrainingRide(activeRideId, existingData),
          };
        }

        // Stale pending ride whose accept window already elapsed (e.g. phone died mid-ring)
        if (st === "pending" && (expMs === null || expMs <= nowMs)) {
          const prevMisses =
            typeof driverData.readinessConsecutiveMisses === "number"
              ? driverData.readinessConsecutiveMisses
              : 0;
          const nextMisses = prevMisses + 1;
          const shouldPause = nextMisses >= config.maxConsecutiveAutoRetries;
          const retryMs = nowMs + config.retryCooldownSeconds * 1000;
          tx.set(
            existingRef,
            {
              status: "expired",
              failureReason: "Accept timer expired",
              completedAt: admin.firestore.FieldValue.serverTimestamp(),
              updatedAt: admin.firestore.FieldValue.serverTimestamp(),
            },
            { merge: true }
          );
          tx.set(
            driverRef,
            {
              readinessActiveRideId: null,
              readinessRejections: admin.firestore.FieldValue.increment(1),
              readinessConsecutiveMisses: nextMisses,
              readinessPaused: shouldPause,
              readinessRetryAvailableAt: shouldPause
                ? null
                : admin.firestore.Timestamp.fromMillis(retryMs),
              updatedAt: admin.firestore.FieldValue.serverTimestamp(),
            },
            { merge: true }
          );
          if (shouldPause) {
            return {
              kind: "paused" as const,
              consecutiveMisses: nextMisses,
            };
          }
          return {
            kind: "cooldown" as const,
            retryAvailableAtMs: retryMs,
            retryCooldownSeconds: config.retryCooldownSeconds,
          };
        }
      }
    }

    // If paused after repeated misses, block auto-retry until driver taps manual Start
    if (driverData.readinessPaused === true && !manualStart) {
      return {
        kind: "paused" as const,
        consecutiveMisses:
          typeof driverData.readinessConsecutiveMisses === "number"
            ? driverData.readinessConsecutiveMisses
            : config.maxConsecutiveAutoRetries,
      };
    }

    // Cooldown gate after a recent reject or timeout
    const retryUntilMs = parseTimestampMillis(
      driverData.readinessRetryAvailableAt
    );
    if (retryUntilMs !== null && retryUntilMs > nowMs && !manualStart) {
      return {
        kind: "cooldown" as const,
        retryAvailableAtMs: retryUntilMs,
        retryCooldownSeconds: config.retryCooldownSeconds,
      };
    }

    // Real-time read-only minimum wallet balance check (exact same rule as live orders).
    // ZERO-PENALTY RULE: Do NOT increment readinessRejections, do NOT set cooldown,
    // and reset consecutive misses so driver can top up and continue immediately.
    if (config.requireWalletCheck) {
      const wData = walletSnap.exists ? (walletSnap.data() ?? {}) : {};
      const uData = userSnap.exists ? (userSnap.data() ?? {}) : {};
      const driverCredits =
        typeof wData.seseCredits === "number" ? wData.seseCredits : 0;
      const driverReferralBonus =
        typeof wData.referralBalance === "number"
          ? wData.referralBalance
          : typeof uData.referralBalance === "number"
            ? uData.referralBalance
            : 0;
      if (driverReferralBonus <= 0 && driverCredits < minBalance) {
        tx.set(
          driverRef,
          {
            readinessConsecutiveMisses: 0,
            readinessPaused: false,
            readinessRetryAvailableAt: null,
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          },
          { merge: true }
        );
        return {
          kind: "needs_action" as const,
          reason: "insufficient_wallet_balance",
          currentBalance: driverCredits,
          minBalance,
          message:
            "Almost ready — top up your wallet to continue your practice ride. No money is deducted for this test.",
        };
      }
    }

    const newRideRef = firestore.collection("trainingRides").doc();
    const names = config.sampleCustomerNames;
    const sampleCustomerName =
      names[Math.floor(Math.random() * names.length)] || "Practice Rider";
    const expiresAtMs = nowMs + config.acceptTimeoutSeconds * 1000;
    const pickupLabel = addressLabel
      ? `${addressLabel} (Practice Pickup)`
      : config.samplePickupLabel;
    const dropoffLabel = addressLabel
      ? `${addressLabel} (Practice Drop-off)`
      : config.sampleDropoffLabel;

    const rideDoc: Record<string, unknown> = {
      driverUid: uid,
      sampleCustomerName,
      pickupLabel,
      dropoffLabel,
      pickupLat: lat,
      pickupLng: lng,
      dropoffLat: lat,
      dropoffLng: lng,
      status: "pending",
      pushSent: false,
      pushError: null,
      createdAt: admin.firestore.FieldValue.serverTimestamp(),
      expiresAt: admin.firestore.Timestamp.fromMillis(expiresAtMs),
      completedAt: null,
      failureReason: null,
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    };

    tx.set(newRideRef, rideDoc);
    tx.set(
      driverRef,
      {
        readinessActiveRideId: newRideRef.id,
        readinessAttempts: admin.firestore.FieldValue.increment(1),
        readinessRetryAvailableAt: null,
        readinessPaused: false,
        ...(manualStart ? { readinessConsecutiveMisses: 0 } : {}),
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      },
      { merge: true }
    );

    return {
      kind: "created" as const,
      rideId: newRideRef.id,
      sampleCustomerName,
      ride: {
        ...serializeTrainingRide(newRideRef.id, rideDoc),
        createdAtMs: nowMs,
        expiresAtMs,
      },
    };
  });

  if (txResult.kind === "not_required") {
    return { required: false, completed: true };
  }
  if (txResult.kind === "resumed") {
    return {
      required: true,
      resumed: true,
      rideId: String(txResult.ride.rideId ?? ""),
      acceptTimeoutSeconds: config.acceptTimeoutSeconds,
      ride: txResult.ride,
    };
  }
  if (txResult.kind === "cooldown") {
    return {
      required: true,
      code: "cooldown",
      retryAvailableAtMs: txResult.retryAvailableAtMs,
      retryCooldownSeconds: txResult.retryCooldownSeconds,
    };
  }
  if (txResult.kind === "paused") {
    return {
      required: true,
      code: "paused",
      consecutiveMisses: txResult.consecutiveMisses,
    };
  }
  if (txResult.kind === "needs_action") {
    return {
      required: true,
      code: "needs_action",
      reason: txResult.reason,
      currentBalance: txResult.currentBalance,
      minBalance: txResult.minBalance,
      message: txResult.message,
    };
  }

  // Send a real test push notification (FCM/APNs); never fail the callable if push fails
  let pushSent = false;
  let pushError: string | null = null;
  try {
    await admin.messaging().send({
      topic: `user_${uid}`,
      notification: {
        title: "PRACTICE RIDE — Readiness Check",
        body: `Practice order from ${txResult.sampleCustomerName} at your current location. Tap to accept.`,
      },
      data: {
        type: "driver_readiness_practice_ride",
        rideId: txResult.rideId,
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
    pushSent = true;
  } catch (err) {
    pushSent = false;
    pushError = String(err instanceof Error ? err.message : err).slice(0, 200);
  }

  try {
    await firestore
      .collection("trainingRides")
      .doc(txResult.rideId)
      .set(
        {
          pushSent,
          pushError,
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );
  } catch (_) {}

  return {
    required: true,
    resumed: false,
    rideId: txResult.rideId,
    acceptTimeoutSeconds: config.acceptTimeoutSeconds,
    ride: {
      ...txResult.ride,
      pushSent,
      pushError,
    },
  };
});

/**
 * Persists driver pre-flight readiness check results server-side.
 */
export const saveDriverReadinessPreflight = guardedOnCall(async (request) => {
  const uid = request.auth?.uid;
  if (!uid) {
    throw new HttpsError("unauthenticated", "Sign in required.");
  }

  const data = (request.data ?? {}) as Record<string, unknown>;
  const notificationsOk = data.notificationsOk === true;
  const locationOk = data.locationOk === true;
  const batteryOptIgnored =
    data.batteryOptIgnored === null || data.batteryOptIgnored === undefined
      ? null
      : data.batteryOptIgnored === true;
  const walletOk = data.walletOk === true;

  await db()
    .collection("drivers")
    .doc(uid)
    .set(
      {
        readinessPreflight: {
          notificationsOk,
          locationOk,
          batteryOptIgnored,
          walletOk,
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      },
      { merge: true }
    );

  return { ok: true };
});

/**
 * Transactionally and idempotently marks a practice ride as `rejected` or `expired`,
 * clears `readinessActiveRideId`, increments `readinessRejections` (never affects
 * real acceptance rate), and sets `readinessRetryAvailableAt = now + retryCooldownSeconds`.
 */
export const rejectOrExpireDriverReadinessRide = guardedOnCall(
  async (request) => {
    const uid = request.auth?.uid;
    if (!uid) {
      throw new HttpsError("unauthenticated", "Sign in required.");
    }

    const data = (request.data ?? {}) as Record<string, unknown>;
    const rideId = String(data.rideId ?? "").trim();
    const rawReason = String(data.reason ?? "rejected").trim().toLowerCase();
    const reason: "rejected" | "expired" =
      rawReason === "expired" || rawReason === "timeout"
        ? "expired"
        : "rejected";

    if (!rideId) {
      throw new HttpsError("invalid-argument", "rideId is required.");
    }

    const config = await getDriverReadinessConfig();
    const firestore = db();
    const rideRef = firestore.collection("trainingRides").doc(rideId);
    const driverRef = firestore.collection("drivers").doc(uid);

    const result = await firestore.runTransaction(async (tx) => {
      const [rideSnap, driverSnap] = await Promise.all([
        tx.get(rideRef),
        tx.get(driverRef),
      ]);

      if (!rideSnap.exists) {
        throw new HttpsError("not-found", "Practice ride not found.");
      }

      const rideData = (rideSnap.data() ?? {}) as Record<string, unknown>;
      if (String(rideData.driverUid ?? "") !== uid) {
        throw new HttpsError(
          "permission-denied",
          "You can only update your own practice ride."
        );
      }

      const currentStatus = String(rideData.status ?? "");
      const driverData = (driverSnap.data() ?? {}) as Record<string, unknown>;

      // Idempotent guard: already closed
      if (CLOSED_STATUSES.has(currentStatus)) {
        const existingRetryMs =
          parseTimestampMillis(driverData.readinessRetryAvailableAt) ??
          Date.now();
        return {
          ok: true,
          status: currentStatus,
          retryAvailableAtMs: existingRetryMs,
          retryCooldownSeconds: config.retryCooldownSeconds,
        };
      }

      const nowMs = Date.now();
      const prevMisses =
        typeof driverData.readinessConsecutiveMisses === "number"
          ? driverData.readinessConsecutiveMisses
          : 0;
      const nextMisses = prevMisses + 1;
      const shouldPause = nextMisses >= config.maxConsecutiveAutoRetries;
      const retryAvailableAtMs = nowMs + config.retryCooldownSeconds * 1000;

      tx.set(
        rideRef,
        {
          status: reason,
          failureReason:
            reason === "expired"
              ? "Accept timer expired"
              : "Driver rejected practice ride",
          completedAt: admin.firestore.FieldValue.serverTimestamp(),
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );

      tx.set(
        driverRef,
        {
          readinessActiveRideId: null,
          readinessRejections: admin.firestore.FieldValue.increment(1),
          readinessConsecutiveMisses: nextMisses,
          readinessPaused: shouldPause,
          readinessRetryAvailableAt: shouldPause
            ? null
            : admin.firestore.Timestamp.fromMillis(retryAvailableAtMs),
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );

      return {
        ok: true,
        status: reason,
        paused: shouldPause,
        consecutiveMisses: nextMisses,
        retryAvailableAtMs: shouldPause ? null : retryAvailableAtMs,
        retryCooldownSeconds: config.retryCooldownSeconds,
      };
    });

    return result;
  }
);

/**
 * Advances a practice ride step-by-step:
 * `pending -> accepted -> arrived -> picked_up -> delivered`
 * - Re-enforces real-time eligibility & expiry on `accepted`.
 * - Bypasses all distance/geofence/duration checks on `arrived`, `picked_up`, `delivered`.
 * - Never deducts or credits any wallet funds.
 */
export const advanceDriverReadinessRide = guardedOnCall(async (request) => {
  const uid = request.auth?.uid;
  if (!uid) {
    throw new HttpsError("unauthenticated", "Sign in required.");
  }

  const data = (request.data ?? {}) as Record<string, unknown>;
  const rideId = String(data.rideId ?? "").trim();
  const nextStatus = String(data.nextStatus ?? "").trim().toLowerCase();

  if (!rideId) {
    throw new HttpsError("invalid-argument", "rideId is required.");
  }
  if (!["accepted", "arrived", "picked_up", "delivered"].includes(nextStatus)) {
    throw new HttpsError(
      "invalid-argument",
      "nextStatus must be accepted, arrived, picked_up, or delivered."
    );
  }

  const config = await getDriverReadinessConfig();
  const minBalance =
    nextStatus === "accepted" && config.requireWalletCheck
      ? await getMinWalletBalanceToOnline()
      : 0;

  const firestore = db();
  const rideRef = firestore.collection("trainingRides").doc(rideId);
  const driverRef = firestore.collection("drivers").doc(uid);
  const userRef = firestore.collection("users").doc(uid);
  const walletRef = firestore.collection("wallets").doc(uid);

  return await firestore.runTransaction(async (tx) => {
    const [rideSnap, driverSnap, userSnap, walletSnap] = await Promise.all([
      tx.get(rideRef),
      tx.get(driverRef),
      tx.get(userRef),
      tx.get(walletRef),
    ]);

    if (!rideSnap.exists) {
      throw new HttpsError("not-found", "Practice ride not found.");
    }

    const rideData = (rideSnap.data() ?? {}) as Record<string, unknown>;
    if (String(rideData.driverUid ?? "") !== uid) {
      throw new HttpsError(
        "permission-denied",
        "You can only advance your own practice ride."
      );
    }

    const currentStatus = String(rideData.status ?? "");
    const driverData = (driverSnap.data() ?? {}) as Record<string, unknown>;
    const userData = (userSnap.data() ?? {}) as Record<string, unknown>;

    // Idempotent retry if the client retried the exact same step after a brief disconnect
    if (currentStatus === nextStatus) {
      return {
        ok: true,
        ride: serializeTrainingRide(rideId, rideData),
        completed: nextStatus === "delivered",
      };
    }

    // Idempotent zero-penalty response if already closed as cancelled_ineligible
    if (currentStatus === "cancelled_ineligible") {
      return {
        ok: false,
        code: "needs_action",
        reason: String(rideData.failureReason ?? "insufficient_wallet_balance"),
        message:
          "Almost ready — top up your wallet to continue your practice ride. No money is deducted for this test.",
      };
    }

    const expectedNext = VALID_TRANSITIONS[currentStatus];
    if (!expectedNext || expectedNext !== nextStatus) {
      throw new HttpsError(
        "failed-precondition",
        `Cannot transition practice ride from '${currentStatus}' to '${nextStatus}'.`
      );
    }

    if (nextStatus === "accepted") {
      if (isDriverSuspendedOrBlocked(driverData, userData)) {
        throw new HttpsError(
          "permission-denied",
          "Your driver account is suspended or inactive."
        );
      }

      const nowMs = Date.now();
      const expMs = parseTimestampMillis(rideData.expiresAt);
      if (expMs !== null && expMs <= nowMs) {
        const prevMisses =
          typeof driverData.readinessConsecutiveMisses === "number"
            ? driverData.readinessConsecutiveMisses
            : 0;
        const nextMisses = prevMisses + 1;
        const shouldPause = nextMisses >= config.maxConsecutiveAutoRetries;
        const retryAvailableAtMs = nowMs + config.retryCooldownSeconds * 1000;
        tx.set(
          rideRef,
          {
            status: "expired",
            failureReason: "Accept timer expired",
            completedAt: admin.firestore.FieldValue.serverTimestamp(),
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          },
          { merge: true }
        );
        tx.set(
          driverRef,
          {
            readinessActiveRideId: null,
            readinessRejections: admin.firestore.FieldValue.increment(1),
            readinessConsecutiveMisses: nextMisses,
            readinessPaused: shouldPause,
            readinessRetryAvailableAt: shouldPause
              ? null
              : admin.firestore.Timestamp.fromMillis(retryAvailableAtMs),
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          },
          { merge: true }
        );
        return {
          ok: false,
          code: shouldPause ? "paused" : "cooldown",
          paused: shouldPause,
          consecutiveMisses: nextMisses,
          retryAvailableAtMs: shouldPause ? null : retryAvailableAtMs,
          retryCooldownSeconds: config.retryCooldownSeconds,
        };
      }

      if (config.requireWalletCheck) {
        const wData = walletSnap.exists ? (walletSnap.data() ?? {}) : {};
        const uData = userSnap.exists ? (userSnap.data() ?? {}) : {};
        const driverCredits =
          typeof wData.seseCredits === "number" ? wData.seseCredits : 0;
        const driverReferralBonus =
          typeof wData.referralBalance === "number"
            ? wData.referralBalance
            : typeof uData.referralBalance === "number"
              ? uData.referralBalance
              : 0;
        if (driverReferralBonus <= 0 && driverCredits < minBalance) {
          // ZERO-PENALTY RULE: Close pending ride as cancelled_ineligible,
          // do NOT increment readinessRejections, do NOT set cooldown,
          // reset consecutive misses so driver can top up and retry immediately.
          tx.set(
            rideRef,
            {
              status: "cancelled_ineligible",
              failureReason: "insufficient_wallet_balance",
              completedAt: admin.firestore.FieldValue.serverTimestamp(),
              updatedAt: admin.firestore.FieldValue.serverTimestamp(),
            },
            { merge: true }
          );
          tx.set(
            driverRef,
            {
              readinessActiveRideId: null,
              readinessRetryAvailableAt: null,
              readinessConsecutiveMisses: 0,
              readinessPaused: false,
              updatedAt: admin.firestore.FieldValue.serverTimestamp(),
            },
            { merge: true }
          );
          return {
            ok: false,
            code: "needs_action",
            reason: "insufficient_wallet_balance",
            currentBalance: driverCredits,
            minBalance,
            message:
              "Almost ready — top up your wallet to continue your practice ride. No money is deducted for this test.",
          };
        }
      }
    }

    const ridePatch: Record<string, unknown> = {
      status: nextStatus,
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    };

    if (nextStatus === "delivered") {
      ridePatch.completedAt = admin.firestore.FieldValue.serverTimestamp();
      tx.set(
        driverRef,
        {
          readinessCompleted: true,
          readinessCompletedAt: admin.firestore.FieldValue.serverTimestamp(),
          readinessCompletedBy: "practice",
          readinessActiveRideId: null,
          readinessRetryAvailableAt: null,
          readinessConsecutiveMisses: 0,
          readinessPaused: false,
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );
    }

    tx.set(rideRef, ridePatch, { merge: true });

    return {
      ok: true,
      completed: nextStatus === "delivered",
      ride: serializeTrainingRide(rideId, { ...rideData, status: nextStatus }),
    };
  });
});

/**
 * Hub Admin callable: resets a driver's readiness state so they must complete
 * the 1-order practice ride before receiving live customer orders.
 */
export const resetDriverReadiness = hubAdminOnCall(async (request) => {
  const data = (request.data ?? {}) as Record<string, unknown>;
  const driverUid = String(data.driverUid ?? "").trim();
  if (!driverUid) {
    throw new HttpsError("invalid-argument", "driverUid is required.");
  }

  const firestore = db();
  const driverRef = firestore.collection("drivers").doc(driverUid);
  const driverSnap = await driverRef.get();
  if (!driverSnap.exists) {
    throw new HttpsError("not-found", "Driver not found.");
  }

  const activeRideId = String(
    driverSnap.data()?.readinessActiveRideId ?? ""
  ).trim();
  const batch = firestore.batch();
  if (activeRideId) {
    const rideRef = firestore.collection("trainingRides").doc(activeRideId);
    const rideSnap = await rideRef.get();
    if (
      rideSnap.exists &&
      ACTIVE_STATUSES.has(String(rideSnap.data()?.status ?? ""))
    ) {
      batch.set(
        rideRef,
        {
          status: "expired",
          failureReason: "Reset by Hub admin",
          completedAt: admin.firestore.FieldValue.serverTimestamp(),
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );
    }
  }

  batch.set(
    driverRef,
    {
      readinessCompleted: false,
      readinessCompletedAt: null,
      readinessCompletedBy: null,
      readinessActiveRideId: null,
      readinessRetryAvailableAt: null,
      readinessConsecutiveMisses: 0,
      readinessPaused: false,
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    },
    { merge: true }
  );
  await batch.commit();

  return { ok: true, driverUid, readinessCompleted: false };
});

/**
 * Hub Admin callable: manually marks a driver as Ready / Exempt (`admin_override`).
 */
export const markDriverReadinessCompleted = hubAdminOnCall(async (request) => {
  const data = (request.data ?? {}) as Record<string, unknown>;
  const driverUid = String(data.driverUid ?? "").trim();
  if (!driverUid) {
    throw new HttpsError("invalid-argument", "driverUid is required.");
  }

  const firestore = db();
  const driverRef = firestore.collection("drivers").doc(driverUid);
  const driverSnap = await driverRef.get();
  if (!driverSnap.exists) {
    throw new HttpsError("not-found", "Driver not found.");
  }

  await driverRef.set(
    {
      readinessCompleted: true,
      readinessCompletedAt: admin.firestore.FieldValue.serverTimestamp(),
      readinessCompletedBy: "admin_override",
      readinessActiveRideId: null,
      readinessRetryAvailableAt: null,
      readinessConsecutiveMisses: 0,
      readinessPaused: false,
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    },
    { merge: true }
  );

  return {
    ok: true,
    driverUid,
    readinessCompleted: true,
    readinessCompletedBy: "admin_override",
  };
});

/**
 * Hub Admin callable: updates global `appConfig/driverReadiness` settings.
 */
export const updateDriverReadinessConfig = hubAdminOnCall(async (request) => {
  const data = (request.data ?? {}) as Record<string, unknown>;
  const enabled = data.enabled !== false;
  const acceptTimeoutSeconds = Math.round(Number(data.acceptTimeoutSeconds ?? 30));
  const retryCooldownSeconds = Math.round(Number(data.retryCooldownSeconds ?? 120));
  const maxConsecutiveAutoRetries = Math.round(
    Number(data.maxConsecutiveAutoRetries ?? 3)
  );
  const requireWalletCheck = data.requireWalletCheck !== false;

  if (!Number.isFinite(acceptTimeoutSeconds) || acceptTimeoutSeconds < 10 || acceptTimeoutSeconds > 120) {
    throw new HttpsError(
      "invalid-argument",
      "acceptTimeoutSeconds must be between 10 and 120."
    );
  }
  if (!Number.isFinite(retryCooldownSeconds) || retryCooldownSeconds < 10 || retryCooldownSeconds > 3600) {
    throw new HttpsError(
      "invalid-argument",
      "retryCooldownSeconds must be between 10 and 3600."
    );
  }
  if (
    !Number.isFinite(maxConsecutiveAutoRetries) ||
    maxConsecutiveAutoRetries < 1 ||
    maxConsecutiveAutoRetries > 10
  ) {
    throw new HttpsError(
      "invalid-argument",
      "maxConsecutiveAutoRetries must be between 1 and 10."
    );
  }

  const names = Array.isArray(data.sampleCustomerNames)
    ? data.sampleCustomerNames
        .map((n) => String(n ?? "").trim())
        .filter((n) => n.length > 0 && n.length <= 60)
        .slice(0, 20)
    : DEFAULT_DRIVER_READINESS_CONFIG.sampleCustomerNames;

  if (names.length === 0) {
    throw new HttpsError(
      "invalid-argument",
      "Provide at least one sample customer name."
    );
  }

  const samplePickupLabel =
    String(data.samplePickupLabel ?? "").trim().slice(0, 120) ||
    DEFAULT_DRIVER_READINESS_CONFIG.samplePickupLabel;
  const sampleDropoffLabel =
    String(data.sampleDropoffLabel ?? "").trim().slice(0, 120) ||
    DEFAULT_DRIVER_READINESS_CONFIG.sampleDropoffLabel;

  const payload = {
    enabled,
    acceptTimeoutSeconds,
    retryCooldownSeconds,
    maxConsecutiveAutoRetries,
    requireWalletCheck,
    sampleCustomerNames: names,
    samplePickupLabel,
    sampleDropoffLabel,
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    updatedBy: request.auth?.uid ?? "admin",
  };

  await db()
    .collection("appConfig")
    .doc("driverReadiness")
    .set(payload, { merge: true });

  return { ok: true, config: payload };
});
