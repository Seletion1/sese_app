import * as admin from "firebase-admin";
import { onCall, HttpsError } from "firebase-functions/v2/https";
import { guardedOnCall } from "./accountGuard";
import { isPlatformOwnerEmail } from "./hubBootstrap";
import { _assignSequentialId } from "./sequentialIds";
import { isDriverCompliancePaused } from "./documentCompliance";
import {
  isDriverAllowedOnlineBypass,
  isDriverVerifiedRecord,
} from "./driverOnboardingGrace";

const db = () => admin.firestore();

/**
 * Zero-trust driver availability handshake.
 * Server-authoritative online mirror: never trusts client self-assertion.
 * Validates JWT, suspension, fleet verification, GPS spoof sanity, and active-trip state.
 */

interface GoOnlineData {
  driverId?: string;
  vehicleId?: string;
  sessionId?: string;
  fcmToken?: string;
  fix?: {
    latitude: number;
    longitude: number;
    accuracy: number;
    timestamp: string;
    isMocked?: boolean;
  };
  idToken?: string;
}

const LIVE_STATUSES = [
  "SEARCHING_DRIVER",
  "WAITING_FOR_ACCEPTANCE",
  "DRIVER_ACCEPTED",
  "DRIVER_ARRIVING",
  "IN_PROGRESS",
  "pending_customer_approval",
];

export const goOnline = onCall<GoOnlineData>({ enforceAppCheck: false }, async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "You must sign in to go online.");
  }
  const uid = request.auth.uid;
  const data = request.data ?? {};
  const driverId = String(data.driverId ?? uid);

  // Enforce that a driver cannot go online for another driver
  if (driverId !== uid) {
    throw new HttpsError("permission-denied", "You can only go online for your own account.");
  }

  const fix = data.fix;
  if (!fix || typeof fix.latitude !== "number" || typeof fix.longitude !== "number") {
    throw new HttpsError("invalid-argument", "Valid GPS fix {latitude, longitude} is required.");
  }
  if (fix.isMocked === true) {
    throw new HttpsError("failed-precondition", "Mock location detected. Disable mock locations to go online.");
  }
  if (typeof fix.accuracy === "number" && fix.accuracy > 100) {
    throw new HttpsError("failed-precondition", "GPS accuracy too low. Move to open sky and try again.");
  }
  if (fix.latitude < -90 || fix.latitude > 90 || fix.longitude < -180 || fix.longitude > 180) {
    throw new HttpsError("invalid-argument", "GPS coordinates are outside valid bounds.");
  }

  // Suspension gate
  try {
    const userDoc = await db().collection("users").doc(uid).get();
    if (userDoc.exists && userDoc.data()?.isSuspended === true) {
      throw new HttpsError("permission-denied", "Your account is suspended.");
    }
  } catch (e) {
    if (e instanceof HttpsError) throw e;
    console.error(`[goOnline] Suspension check read failed for driver ${uid}:`, e);
    throw new HttpsError("unavailable", "Unable to verify account status. Please try again.");
  }

  // Hub profile verification gate:
  // Drivers in the fast roadside onboarding & grace lifecycle are NEVER blocked
  // from going online server-side (enforcement happens at Accept Order instead).
  let allowRoadsideOnlineBypass = false;
  let profileFallbackVehicleId: string | null = null;
  let profileFallbackCategory: string | null = null;
  let profileFallbackPlate: string | null = null;
  try {
    const driverDoc = await db().collection("drivers").doc(uid).get();
    const profile = driverDoc.data() ?? {};
    allowRoadsideOnlineBypass = isDriverAllowedOnlineBypass(
      profile as Record<string, unknown>
    );
    profileFallbackVehicleId = profile.activeVehicleId
      ? String(profile.activeVehicleId).trim()
      : null;
    profileFallbackCategory = String(
      profile.activeVehicleCategory ?? profile.vehicleType ?? ""
    )
      .trim()
      .toLowerCase() || null;
    profileFallbackPlate = String(
      profile.activeVehiclePlateNumber ?? profile.plateNumber ?? ""
    ).trim() || null;

    if (profile.complianceBlocked === true) {
      const reason = String(
        profile.complianceBlockedReason ??
          profile.rejectionReason ??
          "Please resolve the flagged compliance issue in your profile."
      ).trim();
      throw new HttpsError(
        "failed-precondition",
        `Account access paused by SeseHub compliance: ${reason}`
      );
    }
    if (!allowRoadsideOnlineBypass) {
      if (profile.isProfileVerified !== true && !isDriverVerifiedRecord(profile as Record<string, unknown>)) {
        throw new HttpsError(
          "failed-precondition",
          "Account pending verification. Our team is reviewing your submission."
        );
      }
      if (profile.isVehicleVerified !== true) {
        throw new HttpsError(
          "failed-precondition",
          "No verified vehicle found. Register a vehicle and wait for admin approval before going online."
        );
      }
    }
    // Auto-assign sequential driver ID if verified and missing
    const isDriverVerified = isDriverVerifiedRecord(
      profile as Record<string, unknown>
    );
    if (isDriverVerified && (!profile.sequentialId || !String(profile.sequentialId).startsWith("SD"))) {
      try {
        await _assignSequentialId(uid, "driver");
      } catch (seqErr) {
        console.warn(`[goOnline] On-demand sequential ID assignment warning for driver ${uid}:`, seqErr);
      }
    }

    // Expired-document pause gate (only applies to verified drivers with tracked expiry dates)
    if (isDriverVerified) {
      const compliance = await isDriverCompliancePaused(uid, profile as Record<string, unknown>);
      if (compliance.paused) {
        throw new HttpsError(
          "failed-precondition",
          compliance.reason ||
            "New orders are paused because one or more required documents expired. Upload replacements to resume."
        );
      }
    }
  } catch (e) {
    if (e instanceof HttpsError) throw e;
    console.error(`[goOnline] Profile verification read failed for driver ${uid}:`, e);
    throw new HttpsError("unavailable", "Unable to verify profile verification status. Please try again.");
  }

  // Fleet verification guard: strictly enforce single active approved vehicle.
  let activeVehicleId: string | null = null;
  let activeVehicleCategory: string | null = null;
  let activePlateNumber: string | null = null;

  try {
    const fleetSnap = await db()
      .collection("drivers")
      .doc(uid)
      .collection("vehicles")
      .limit(20)
      .get();

    const isApprovedDoc = (doc: admin.firestore.QueryDocumentSnapshot) => {
      const vData = doc.data() ?? {};
      const canonical = String(vData.verificationStatus ?? vData.status ?? "").toUpperCase();
      return (
        canonical === "APPROVED" ||
        canonical === "VERIFIED" ||
        vData.isVerified === true ||
        (allowRoadsideOnlineBypass &&
          String(vData.lifecycleStatus ?? "ACTIVE").toUpperCase() === "ACTIVE")
      );
    };

    const targetVehicleId = data.vehicleId ? String(data.vehicleId).trim() : null;
    let activeDoc: admin.firestore.QueryDocumentSnapshot | undefined;

    if (targetVehicleId) {
      // Driver explicitly requested a specific vehicle session ID
      activeDoc = fleetSnap.docs.find((d) => d.id === targetVehicleId);
      if (!activeDoc) {
        throw new HttpsError(
          "not-found",
          "Requested vehicle not found in your fleet."
        );
      }
      if (!isApprovedDoc(activeDoc)) {
        throw new HttpsError(
          "failed-precondition",
          "The selected vehicle is pending admin approval and cannot be used to go online."
        );
      }
    } else {
      // Look for a vehicle marked isActiveSelected === true
      activeDoc = fleetSnap.docs.find((d) => d.data()?.isActiveSelected === true);
      if (activeDoc) {
        if (!isApprovedDoc(activeDoc)) {
          throw new HttpsError(
            "failed-precondition",
            "The selected active vehicle is pending admin approval and cannot be used to go online."
          );
        }
      } else {
        // Fallback: if only 1 vehicle exists and it is approved, use it.
        const approvedDocs = fleetSnap.docs.filter(isApprovedDoc);
        if (approvedDocs.length === 1) {
          activeDoc = approvedDocs[0];
        } else if (approvedDocs.length === 0) {
          if (allowRoadsideOnlineBypass && profileFallbackCategory) {
            activeVehicleId = profileFallbackVehicleId;
            activeVehicleCategory = profileFallbackCategory;
            activePlateNumber = profileFallbackPlate;
          } else {
            throw new HttpsError(
              "failed-precondition",
              "No verified vehicle found. Register a vehicle and wait for admin approval before going online."
            );
          }
        } else {
          throw new HttpsError(
            "failed-precondition",
            "Multiple approved vehicles found. Please select a specific verified vehicle before going online."
          );
        }
      }
    }

    if (activeDoc) {
      const vData = activeDoc.data() ?? {};
      activeVehicleId = activeDoc.id;
      activeVehicleCategory = String(vData.category ?? "car").toLowerCase();
      activePlateNumber = String(vData.licensePlate ?? vData.plateNumber ?? "");

      // Ensure isActiveSelected is atomically updated across fleet
      const batch = db().batch();
      for (const d of fleetSnap.docs) {
        batch.update(d.ref, {
          isActiveSelected: d.id === activeVehicleId,
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        });
      }
      await batch.commit();
    } else if (!allowRoadsideOnlineBypass || !activeVehicleCategory) {
      throw new HttpsError(
        "failed-precondition",
        "No verified vehicle found. Register a vehicle and wait for admin approval before going online."
      );
    }
  } catch (e) {
    if (e instanceof HttpsError) throw e;
    console.error(`goOnline[${uid}]: fleet guard read failed`, e);
    throw new HttpsError("failed-precondition", "Fleet verification check failed. Ensure a vehicle is approved.");
  }

  // Refuse if already in a live trip as assigned driver
  try {
    const activeTrips = await db()
      .collection("trips")
      .where("driver.driverId", "==", uid)
      .limit(5)
      .get();
    for (const doc of activeTrips.docs) {
      const status = String(doc.data().status ?? "");
      if (LIVE_STATUSES.includes(status)) {
        throw new HttpsError("failed-precondition", "You have an active trip. Complete it before changing status.");
      }
    }
  } catch (e) {
    if (e instanceof HttpsError) throw e;
    console.error(`[goOnline] Active trip check failed for driver ${uid}:`, e);
    throw new HttpsError("unavailable", "Unable to verify active trip status. Please try again.");
  }

  const now = admin.firestore.FieldValue.serverTimestamp();
  const newSessionId = String(data.sessionId ?? db().collection("_").doc().id);
  const newFcmToken = data.fcmToken ? String(data.fcmToken) : null;

  // Single-device online session lock:
  // If the driver is already online on Device A and now goes online on Device B,
  // notify Device A via silent FCM and supersede its session.
  try {
    const prevStatusDoc = await db().collection("driver_status").doc(uid).get();
    if (prevStatusDoc.exists) {
      const prevData = prevStatusDoc.data() ?? {};
      const prevIsOnline = prevData.isOnline === true;
      const prevSessionId = prevData.activeSessionId ? String(prevData.activeSessionId) : null;
      const prevFcmToken = prevData.activeFcmToken ? String(prevData.activeFcmToken) : null;

      if (prevIsOnline && prevSessionId && prevSessionId !== newSessionId) {
        console.log(`[goOnline] Driver ${uid} superseding session ${prevSessionId} with ${newSessionId}`);
        let targetToken = prevFcmToken;
        if (!targetToken) {
          const userDoc = await db().collection("users").doc(uid).get();
          targetToken = userDoc.data()?.fcmToken;
        }
        if (targetToken && typeof targetToken === "string") {
          try {
            await admin.messaging().send({
              token: targetToken,
              data: {
                type: "DRIVER_SESSION_TERMINATED",
                reason: "MULTI_DEVICE_ONLINE",
                message: "You went online on another device. This session is now offline.",
                terminatedSessionId: prevSessionId,
                activeSessionId: newSessionId,
              },
              android: { priority: "high" },
              apns: {
                payload: {
                  aps: { "content-available": 1 },
                },
              },
            });
            console.log(`[goOnline] Silent FCM session termination sent for driver ${uid}`);
          } catch (fcmErr) {
            console.warn(`[goOnline] Failed to send termination FCM for driver ${uid}:`, fcmErr);
          }
        }
      }
    }
  } catch (e) {
    console.warn(`[goOnline] Session lock check error for driver ${uid}:`, e);
  }

  // Write authoritative online mirror (admin SDK bypasses firestore.rules which denies client writes)
  await db().collection("driver_status").doc(uid).set(
    {
      driverId: uid,
      isOnline: true,
      status: "active",
      activeSessionId: newSessionId,
      activeFcmToken: newFcmToken,
      lastFix: fix,
      activeVehicleId,
      activeVehicleCategory,
      activePlateNumber,
      updatedAt: now,
      onlineAt: now,
    },
    { merge: true }
  );

  await db().collection("drivers").doc(uid).set(
    {
      isOnline: true,
      activeSessionId: newSessionId,
      lastSeen: now,
      lastLocation: { lat: fix.latitude, lng: fix.longitude, updatedAt: Date.now() },
      activeVehicleId,
      activeVehicleCategory,
      activePlateNumber,
    },
    { merge: true }
  );

  return {
    granted: true,
    confirmed: true,
    status: "active",
    sessionId: newSessionId,
    message: "You are now ONLINE.",
  };
});

interface GoOfflineData {
  driverId?: string;
  sessionId?: string;
}

export const goOffline = onCall<GoOfflineData>({ enforceAppCheck: false }, async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "You must sign in to go offline.");
  }
  const uid = request.auth.uid;
  const data = request.data ?? {};
  const driverId = String(data.driverId ?? uid);
  if (driverId !== uid) {
    throw new HttpsError("permission-denied", "You can only go offline for your own account.");
  }

  // Refuse while in a live trip
  try {
    const activeTrips = await db()
      .collection("trips")
      .where("driver.driverId", "==", uid)
      .limit(5)
      .get();
    for (const doc of activeTrips.docs) {
      const status = String(doc.data().status ?? "");
      if (LIVE_STATUSES.includes(status)) {
        throw new HttpsError("failed-precondition", "You have an active trip. Complete it before going offline.");
      }
    }
  } catch (e) {
    if (e instanceof HttpsError) throw e;
    console.error(`[goOffline] Active trip verification read failed for driver ${uid}:`, e);
    throw new HttpsError("unavailable", "Unable to verify active trip status. Please try again.");
  }

  const now = admin.firestore.FieldValue.serverTimestamp();

  await db().collection("driver_status").doc(uid).set(
    {
      driverId: uid,
      isOnline: false,
      status: "offline",
      activeSessionId: null,
      updatedAt: now,
    },
    { merge: true }
  );

  await db().collection("drivers").doc(uid).set(
    {
      isOnline: false,
      activeSessionId: null,
      lastSeen: now,
    },
    { merge: true }
  );

  return { granted: true, confirmed: true, status: "offline", message: "You are now OFFLINE." };
});

interface HubSetDriverOnlineStatusData {
  driverId: string;
  isOnline: boolean;
  reason?: string;
}

/**
 * Hub Admin control callable to manually switch a driver between Online and Offline.
 * Synchronizes both `drivers/{driverId}` and `driver_status/{driverId}` mirrors and
 * notifies the driver via high-priority FCM.
 */
export const hubSetDriverOnlineStatus = guardedOnCall<HubSetDriverOnlineStatusData>(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Staff must sign in to manage driver status.");
  }

  const callerUid = request.auth.uid;
  const callerEmail = (request.auth.token.email ?? "").trim().toLowerCase();
  const token = request.auth.token ?? {};
  const isSuperOrAdmin =
    token.admin === true ||
    token.adminAuth === true ||
    token.role === "SUPER_ADMIN" ||
    isPlatformOwnerEmail(callerEmail) ||
    (process.env.OWNER_EMAIL && callerEmail === process.env.OWNER_EMAIL.trim().toLowerCase());

  if (!isSuperOrAdmin) {
    let isStaff = false;
    if (callerEmail) {
      const snap = await db().collection("hub_staff").doc(callerEmail).get();
      if (snap.exists && snap.data()?.active !== false) {
        isStaff = true;
      }
    }
    if (!isStaff) {
      throw new HttpsError("permission-denied", "Only Hub staff or administrators can change driver status.");
    }
  }

  const { driverId, isOnline, reason } = request.data ?? {};
  if (!driverId || typeof isOnline !== "boolean") {
    throw new HttpsError("invalid-argument", "driverId and boolean isOnline status are required.");
  }

  const now = admin.firestore.FieldValue.serverTimestamp();

  if (isOnline) {
    const driverSnap = await db().collection("drivers").doc(driverId).get();
    if (!driverSnap.exists) {
      throw new HttpsError("not-found", "Driver profile not found.");
    }
    const driverData = driverSnap.data() ?? {};
    const lastLoc = driverData.lastLocation ?? { lat: 6.5244, lng: 3.3792 };
    const newSessionId = "hub_admin_" + db().collection("_").doc().id;

    await db().collection("driver_status").doc(driverId).set(
      {
        driverId,
        isOnline: true,
        status: "active",
        activeSessionId: newSessionId,
        lastFix: {
          latitude: lastLoc.lat,
          longitude: lastLoc.lng,
          accuracy: 10,
          timestamp: new Date().toISOString(),
        },
        updatedAt: now,
        onlineAt: now,
        manuallySetByAdmin: callerEmail || callerUid,
      },
      { merge: true }
    );

    await db().collection("drivers").doc(driverId).set(
      {
        isOnline: true,
        activeSessionId: newSessionId,
        lastSeen: now,
        manuallySetByAdmin: callerEmail || callerUid,
      },
      { merge: true }
    );

    // Notify driver device
    const userDoc = await db().collection("users").doc(driverId).get();
    const fcm = userDoc.data()?.fcmToken;
    if (fcm) {
      try {
        await admin.messaging().send({
          token: fcm,
          notification: {
            title: "Status Updated by Operations Desk",
            body: "Your driver account status was switched to ONLINE by an administrator.",
          },
          data: {
            type: "ADMIN_STATUS_TOGGLE",
            isOnline: "true",
          },
        });
      } catch (err) {
        console.warn(`[hubSetDriverOnlineStatus] Failed to notify driver ${driverId}:`, err);
      }
    }

    return { success: true, isOnline: true, message: `Driver status switched to ONLINE.` };
  } else {
    // Going offline
    await db().collection("driver_status").doc(driverId).set(
      {
        driverId,
        isOnline: false,
        status: "offline",
        activeSessionId: null,
        updatedAt: now,
        manuallySetByAdmin: callerEmail || callerUid,
        offlineReason: reason || "Switched offline by Hub Operations Desk",
      },
      { merge: true }
    );

    await db().collection("drivers").doc(driverId).set(
      {
        isOnline: false,
        activeSessionId: null,
        lastSeen: now,
        manuallySetByAdmin: callerEmail || callerUid,
      },
      { merge: true }
    );

    // Notify driver device
    const userDoc = await db().collection("users").doc(driverId).get();
    const fcm = userDoc.data()?.fcmToken;
    if (fcm) {
      try {
        await admin.messaging().send({
          token: fcm,
          notification: {
            title: "Status Updated by Operations Desk",
            body: reason || "Your driver account was switched to OFFLINE by an administrator.",
          },
          data: {
            type: "ADMIN_STATUS_TOGGLE",
            isOnline: "false",
          },
        });
      } catch (err) {
        console.warn(`[hubSetDriverOnlineStatus] Failed to notify driver ${driverId}:`, err);
      }
    }

    return { success: true, isOnline: false, message: `Driver status switched to OFFLINE.` };
  }
});

