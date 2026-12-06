import * as admin from "firebase-admin";
import { HttpsError } from "firebase-functions/v2/https";
import { onSchedule } from "firebase-functions/v2/scheduler";
import {
  guardedOnCall,
  hubAdminOnCall,
  requireAccountActive,
} from "./accountGuard";
import { assertHubStaffOrAdmin } from "./verification";
import { writeOperationalAuditLog } from "./auditLogs";

const db = () => admin.firestore();

const DAY_MS = 24 * 60 * 60 * 1000;
const SEVEN_DAYS_MS = 7 * DAY_MS;
const THREE_DAYS_MS = 3 * DAY_MS;

const VEHICLE_SLOT_LABELS: Record<string, string> = {
  vehicle_license: "Vehicle License",
  insurance_roadworthiness: "Insurance / Roadworthiness",
  insurance_certificate: "Insurance Certificate",
};

export interface TrackedDocExpiryItem {
  key: string;
  label: string;
  source: "driver" | "vehicle";
  vehicleId?: string;
  documentSlotKey?: string;
  expiresAtMs: number;
  remainingMs: number;
  expired: boolean;
}

export interface DocumentComplianceEvaluation {
  items: TrackedDocExpiryItem[];
  expiredItems: TrackedDocExpiryItem[];
  expiring7dItems: TrackedDocExpiryItem[];
  expiring3dItems: TrackedDocExpiryItem[];
  adminOverrideActive: boolean;
  graceActive: boolean;
  graceExpiresAtMs: number | null;
  isOrderPaused: boolean;
  pausedReason: string;
}

export function parseComplianceDate(value: unknown): Date | null {
  if (value == null) return null;
  if (value instanceof Date) {
    return Number.isNaN(value.getTime()) ? null : value;
  }
  if (typeof value === "number" && Number.isFinite(value)) {
    return new Date(value);
  }
  if (typeof value === "string" && value.trim()) {
    const d = new Date(value.trim());
    return Number.isNaN(d.getTime()) ? null : d;
  }
  const maybeTs = value as { toDate?: () => Date; toMillis?: () => number };
  if (typeof maybeTs.toDate === "function") {
    const d = maybeTs.toDate();
    return Number.isNaN(d.getTime()) ? null : d;
  }
  if (typeof maybeTs.toMillis === "function") {
    return new Date(maybeTs.toMillis());
  }
  return null;
}

export function evaluateDriverDocumentCompliance(
  driverData: Record<string, unknown>,
  vehiclesData: Array<{ id: string; data: Record<string, unknown> }>,
  nowMs: number = Date.now()
): DocumentComplianceEvaluation {
  const items: TrackedDocExpiryItem[] = [];

  const pushItem = (
    key: string,
    label: string,
    source: "driver" | "vehicle",
    expDate: Date | null,
    vehicleId?: string,
    documentSlotKey?: string
  ) => {
    if (!expDate) return;
    const expiresAtMs = expDate.getTime();
    const remainingMs = expiresAtMs - nowMs;
    items.push({
      key,
      label,
      source,
      vehicleId,
      documentSlotKey,
      expiresAtMs,
      remainingMs,
      expired: remainingMs <= 0,
    });
  };

  const licenseExp = parseComplianceDate(driverData.licenseExpiry);
  const idExp = parseComplianceDate(driverData.idExpiryDate);
  const idType = String(driverData.idType ?? "").trim();

  pushItem("driver_license", "Driver's License", "driver", licenseExp, undefined, "idFront");
  if (
    idExp &&
    !(licenseExp && idType.toLowerCase().includes("license"))
  ) {
    pushItem(
      "driver_id",
      idType || "Government ID",
      "driver",
      idExp,
      undefined,
      "idFront"
    );
  }
  pushItem(
    "driver_inspection",
    "Vehicle Inspection",
    "driver",
    parseComplianceDate(driverData.inspectionExpiry)
  );
  pushItem(
    "driver_insurance",
    "Vehicle Insurance",
    "driver",
    parseComplianceDate(driverData.insuranceExpiry)
  );

  for (const veh of vehiclesData) {
    const vData = veh.data;
    const lifecycle = String(vData.lifecycleStatus ?? "ACTIVE").toUpperCase();
    if (
      lifecycle === "ARCHIVED" ||
      lifecycle === "DELETION_REQUESTED" ||
      lifecycle === "DELETED" ||
      lifecycle === "DECOMMISSIONED" ||
      vData.is_deletion_requested === true
    ) {
      continue;
    }
    const expiriesRaw = vData.documentExpiries;
    if (!expiriesRaw || typeof expiriesRaw !== "object") continue;
    const plate = String(vData.licensePlate ?? vData.plateNumber ?? "").trim();

    for (const [slotKey, rawVal] of Object.entries(
      expiriesRaw as Record<string, unknown>
    )) {
      const slotLabel = VEHICLE_SLOT_LABELS[slotKey] ?? slotKey;
      const fullLabel = plate ? `${slotLabel} (${plate})` : slotLabel;
      pushItem(
        `vehicle_${veh.id}_${slotKey}`,
        fullLabel,
        "vehicle",
        parseComplianceDate(rawVal),
        veh.id,
        slotKey
      );
    }
  }

  const overrideRaw =
    driverData.adminDocumentOverride &&
    typeof driverData.adminDocumentOverride === "object"
      ? (driverData.adminDocumentOverride as Record<string, unknown>)
      : {};
  const overrideExp = parseComplianceDate(overrideRaw.expiresAt);
  const adminOverrideActive =
    overrideRaw.enabled === true &&
    (!overrideExp || overrideExp.getTime() > nowMs);

  const graceExp = parseComplianceDate(driverData.documentGraceExpiresAt);
  const graceActive = graceExp !== null && graceExp.getTime() > nowMs;

  const expiredItems = items.filter((i) => i.expired);
  const expiring7dItems = items.filter(
    (i) => !i.expired && i.remainingMs <= SEVEN_DAYS_MS
  );
  const expiring3dItems = items.filter(
    (i) => !i.expired && i.remainingMs <= THREE_DAYS_MS
  );

  const isOrderPaused =
    expiredItems.length > 0 && !adminOverrideActive && !graceActive;
  const pausedReason = isOrderPaused
    ? `${expiredItems.map((i) => i.label).join(", ")} expired. Upload replacement document for SeseHub verification to resume receiving orders.`
    : "";

  return {
    items,
    expiredItems,
    expiring7dItems,
    expiring3dItems,
    adminOverrideActive,
    graceActive,
    graceExpiresAtMs: graceExp ? graceExp.getTime() : null,
    isOrderPaused,
    pausedReason,
  };
}

/**
 * Loads `drivers/{driverId}` and its active `vehicles` subcollection to check
 * whether order dispatch is currently paused for expired documents (taking
 * active Hub `adminDocumentOverride` into account).
 */
export async function isDriverCompliancePaused(
  driverId: string,
  preloadedDriverData?: Record<string, unknown>
): Promise<{ paused: boolean; reason: string; evaluation?: DocumentComplianceEvaluation }> {
  if (!driverId) return { paused: false, reason: "" };

  const driverData =
    preloadedDriverData ??
    ((await db().collection("drivers").doc(driverId).get()).data() ?? {});

  const fleetSnap = await db()
    .collection("drivers")
    .doc(driverId)
    .collection("vehicles")
    .limit(20)
    .get();

  const vehicles = fleetSnap.docs.map((d) => ({
    id: d.id,
    data: (d.data() ?? {}) as Record<string, unknown>,
  }));

  const evaluation = evaluateDriverDocumentCompliance(driverData, vehicles);
  return {
    paused: evaluation.isOrderPaused,
    reason: evaluation.pausedReason,
    evaluation,
  };
}

function dateStampKey(nowMs: number): string {
  const d = new Date(nowMs);
  const y = d.getUTCFullYear();
  const m = String(d.getUTCMonth() + 1).padStart(2, "0");
  const day = String(d.getUTCDate()).padStart(2, "0");
  return `${y}${m}${day}`;
}

async function syncSingleDriverCompliance(
  driverId: string,
  driverData: Record<string, unknown>
): Promise<DocumentComplianceEvaluation> {
  const fleetSnap = await db()
    .collection("drivers")
    .doc(driverId)
    .collection("vehicles")
    .limit(20)
    .get();

  const vehicles = fleetSnap.docs.map((d) => ({
    id: d.id,
    data: (d.data() ?? {}) as Record<string, unknown>,
  }));

  const nowMs = Date.now();
  let effectiveDriverData = driverData;
  let evaluation = evaluateDriverDocumentCompliance(effectiveDriverData, vehicles, nowMs);
  const todayKey = dateStampKey(nowMs);

  // One-time 24-hour grace day: the very first time a driver has an expired
  // document (and has not already used their one-time grace day), grant 24h
  // to upload a replacement for Hub review before dispatch pauses.
  if (
    evaluation.expiredItems.length > 0 &&
    !evaluation.adminOverrideActive &&
    !evaluation.graceActive &&
    effectiveDriverData.documentGraceUsed !== true
  ) {
    const graceExpiresIso = new Date(nowMs + DAY_MS).toISOString();
    await db()
      .collection("drivers")
      .doc(driverId)
      .set(
        {
          documentGraceUsed: true,
          documentGraceStartedAt: admin.firestore.FieldValue.serverTimestamp(),
          documentGraceExpiresAt: graceExpiresIso,
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );
    effectiveDriverData = {
      ...effectiveDriverData,
      documentGraceUsed: true,
      documentGraceExpiresAt: graceExpiresIso,
    };
    evaluation = evaluateDriverDocumentCompliance(effectiveDriverData, vehicles, nowMs);

    const expiredLabels = evaluation.expiredItems.map((i) => i.label).join(", ");
    await db()
      .collection("users")
      .doc(driverId)
      .collection("notifications")
      .add({
        title: "24-Hour Grace Day Active ⏳",
        body: `${expiredLabels} expired. You have a one-time 24-hour grace window to upload a replacement for SeseHub verification before dispatch pauses.`,
        type: "document_grace_active",
        isRead: false,
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
      });
    await admin
      .messaging()
      .send({
        topic: `driver_${driverId}`,
        notification: {
          title: "24-Hour Grace Day Active ⏳",
          body: `${expiredLabels} expired. Upload replacement within 24 hours for SeseHub approval.`,
        },
        android: {
          priority: "high",
          notification: { sound: "sese_alert_chime", channelId: "sese_system" },
        },
        data: { type: "document_grace_active" },
      })
      .catch(() => {});
  }

  // Persist compliance pause mirror on driver doc cleanly if changed
  const prevPaused = driverData.complianceOrderPaused === true;
  const prevReason = String(driverData.compliancePausedReason ?? "");
  if (
    prevPaused !== evaluation.isOrderPaused ||
    prevReason !== evaluation.pausedReason
  ) {
    await db()
      .collection("drivers")
      .doc(driverId)
      .set(
        {
          complianceOrderPaused: evaluation.isOrderPaused,
          compliancePausedReason: evaluation.pausedReason,
          complianceEvaluatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );
  }

  // If newly paused while online, automatically pull driver offline so
  // dispatch mirrors stay consistent immediately.
  if (evaluation.isOrderPaused) {
    const statusRef = db().collection("driver_status").doc(driverId);
    const statusSnap = await statusRef.get();
    if (statusSnap.exists && statusSnap.data()?.isOnline === true) {
      await statusRef.set(
        {
          isOnline: false,
          compliancePaused: true,
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );
      await db().collection("drivers").doc(driverId).set(
        { isOnline: false },
        { merge: true }
      );
    }
  }

  // Write non-duplicated 7-day / expired notifications into users/{uid}/notifications
  if (!evaluation.adminOverrideActive) {
    const alertItems = [
      ...evaluation.expiredItems,
      ...evaluation.expiring7dItems,
    ];
    for (const item of alertItems) {
      const safeKey = item.key.replace(/[^a-zA-Z0-9_-]/g, "_");
      const notifId = `doc_expiry_${safeKey}_${todayKey}`;
      const notifRef = db()
        .collection("users")
        .doc(driverId)
        .collection("notifications")
        .doc(notifId);

      const existing = await notifRef.get();
      if (existing.exists) continue;

      const daysLeft = item.expired
        ? 0
        : Math.max(1, Math.ceil(item.remainingMs / DAY_MS));
      const title = item.expired
        ? `${item.label} Expired ⚠️`
        : `${item.label} Expires in ${daysLeft} Day${daysLeft === 1 ? "" : "s"}`;
      const body = item.expired
        ? `Your ${item.label} has expired. New ride/delivery orders are paused until you upload a valid replacement document.`
        : `Your ${item.label} expires in ${daysLeft} day${daysLeft === 1 ? "" : "s"}. Upload a replacement before it reaches 0 to avoid an order pause.`;

      await notifRef.set({
        id: notifId,
        type: "document_expiry",
        title,
        body,
        docKey: item.key,
        source: item.source,
        vehicleId: item.vehicleId ?? null,
        daysLeft,
        expiresAt: new Date(item.expiresAtMs).toISOString(),
        isRead: false,
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
      });

      try {
        await admin.messaging().send({
          topic: `driver_${driverId}`,
          notification: { title, body },
          android: {
            priority: "high",
            notification: { sound: "sese_alert_chime" },
          },
          apns: { payload: { aps: { sound: "default" } } },
          data: {
            type: "document_expiry",
            docKey: item.key,
            daysLeft: String(daysLeft),
          },
        });
      } catch (e) {
        console.warn(`FCM document_expiry push failed for ${driverId}:`, e);
      }
    }
  }

  return evaluation;
}

/**
 * Driver-initiated sync called on dashboard open / resume so expiring docs
 * generate 7-day notices and compliance state immediately.
 */
export const syncDriverDocumentCompliance = guardedOnCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Authentication required.");
  }
  const uid = request.auth.uid;
  await requireAccountActive(uid, "driver");

  const driverSnap = await db().collection("drivers").doc(uid).get();
  if (!driverSnap.exists) {
    return { isOrderPaused: false, expiredCount: 0, expiring7dCount: 0 };
  }

  const evaluation = await syncSingleDriverCompliance(
    uid,
    (driverSnap.data() ?? {}) as Record<string, unknown>
  );

  return {
    isOrderPaused: evaluation.isOrderPaused,
    pausedReason: evaluation.pausedReason,
    adminOverrideActive: evaluation.adminOverrideActive,
    expiredCount: evaluation.expiredItems.length,
    expiring7dCount: evaluation.expiring7dItems.length,
    expiring3dCount: evaluation.expiring3dItems.length,
  };
});

/**
 * Scheduled 6-hourly compliance sweep generating 7-day in-app inbox
 * reminders and pausing dispatch automatically when documents reach 0.
 */
export const sweepDriverDocumentCompliance = onSchedule(
  { schedule: "every 6 hours", memory: "256MiB" },
  async () => {
    const driversSnap = await db()
      .collection("drivers")
      .where("isProfileVerified", "==", true)
      .limit(500)
      .get();

    for (const doc of driversSnap.docs) {
      try {
        await syncSingleDriverCompliance(
          doc.id,
          (doc.data() ?? {}) as Record<string, unknown>
        );
      } catch (e) {
        console.warn(`sweepDriverDocumentCompliance warning for ${doc.id}:`, e);
      }
    }
  }
);

interface RenewalPayload {
  source?: "driver" | "vehicle";
  docKey?: string;
  documentSlotKey?: string;
  vehicleId?: string;
  documentUrl?: string;
  expiresAt?: string;
}

/**
 * Allows a driver to upload a replacement/renewed document photo URL + new
 * future expiry date, automatically updating compliance status so order
 * receiving can resume live once no expired document remains.
 */
export const submitDocumentRenewal = guardedOnCall<RenewalPayload>(
  async (request) => {
    if (!request.auth) {
      throw new HttpsError("unauthenticated", "Authentication required.");
    }
    const uid = request.auth.uid;
    await requireAccountActive(uid, "driver");

    const data = request.data ?? {};
    const source = data.source === "vehicle" ? "vehicle" : "driver";
    const documentUrl = String(data.documentUrl ?? "").trim();
    const expDate = parseComplianceDate(data.expiresAt);

    if (!documentUrl.startsWith("https://")) {
      throw new HttpsError(
        "invalid-argument",
        "A valid uploaded replacement document URL is required."
      );
    }
    if (!expDate || expDate.getTime() <= Date.now()) {
      throw new HttpsError(
        "invalid-argument",
        "Replacement document expiry date must be in the future."
      );
    }

    const expIso = expDate.toISOString();
    const slotKey = String(data.documentSlotKey ?? data.docKey ?? "").trim();
    const driverRef = db().collection("drivers").doc(uid);
    const nowTs = admin.firestore.FieldValue.serverTimestamp();

    let renewalKey = "";
    let slotLabel = "";
    let vehicleId = "";

    if (source === "vehicle") {
      vehicleId = String(data.vehicleId ?? "").trim();
      if (!vehicleId || !slotKey) {
        throw new HttpsError(
          "invalid-argument",
          "vehicleId and documentSlotKey are required for vehicle document renewals."
        );
      }
      const vehRef = driverRef.collection("vehicles").doc(vehicleId);
      const vehSnap = await vehRef.get();
      if (!vehSnap.exists) {
        throw new HttpsError("not-found", "Vehicle record not found.");
      }
      const plate = String(
        vehSnap.data()?.licensePlate ?? vehSnap.data()?.plateNumber ?? ""
      ).trim();
      slotLabel = `${VEHICLE_SLOT_LABELS[slotKey] ?? slotKey}${plate ? ` (${plate})` : ""}`;
      renewalKey = `vehicle_${vehicleId}_${slotKey}`.replace(/[^a-zA-Z0-9_]/g, "_");
    } else {
      const docKey = String(data.docKey ?? slotKey ?? "driver_license").trim();
      renewalKey = docKey.replace(/[^a-zA-Z0-9_]/g, "_");
      slotLabel =
        docKey === "driver_inspection"
          ? "Vehicle Inspection"
          : docKey === "driver_insurance"
            ? "Vehicle Insurance"
            : docKey === "driver_license"
              ? "Driver's License"
              : "Government ID";
    }

    // Strict verification: stage renewal for SeseHub approval — never self-approve
    // or overwrite live verified expiry dates until Hub reviews it.
    await driverRef.set(
      {
        pendingDocumentRenewals: {
          [renewalKey]: {
            source,
            vehicleId,
            docKey: slotKey || renewalKey,
            slotLabel,
            documentUrl,
            proposedExpiresAt: expIso,
            status: "pending_review",
            submittedAt: nowTs,
          },
        },
        hasPendingDocumentRenewal: true,
        renewalSubmittedAt: nowTs,
        updatedAt: nowTs,
      },
      { merge: true }
    );

    const updatedDriverSnap = await driverRef.get();
    const evaluation = await syncSingleDriverCompliance(
      uid,
      (updatedDriverSnap.data() ?? {}) as Record<string, unknown>
    );

    return {
      success: true,
      pendingReview: true,
      renewalKey,
      isOrderPaused: evaluation.isOrderPaused,
      pausedReason: evaluation.pausedReason,
      message:
        "Document renewal uploaded and submitted to SeseHub for verification.",
    };
  }
);

interface ReviewDocRenewalPayload {
  driverId?: string;
  renewalKey?: string;
  approved?: boolean;
  rejectionReason?: string;
}

/**
 * Hub Admin / Staff callable to verify & approve (or reject) a staged driver or
 * vehicle document renewal. Only upon Hub approval does the new expiry date
 * take effect and clear compliance pause.
 */
export const hubReviewDocumentRenewal = hubAdminOnCall<ReviewDocRenewalPayload>(
  async (request) => {
    await assertHubStaffOrAdmin(request.auth);

    const actorUid = request.auth?.uid ?? "";
    const actorEmail = String(request.auth?.token?.email ?? "").trim();
    const driverId = String(request.data?.driverId ?? "").trim();
    const renewalKey = String(request.data?.renewalKey ?? "").trim();
    const approved = request.data?.approved === true;
    const reason = String(request.data?.rejectionReason ?? "").trim();

    if (!driverId || !renewalKey) {
      throw new HttpsError(
        "invalid-argument",
        "driverId and renewalKey are required."
      );
    }

    const driverRef = db().collection("drivers").doc(driverId);
    const driverSnap = await driverRef.get();
    if (!driverSnap.exists) {
      throw new HttpsError("not-found", "Driver record not found.");
    }

    const driverData = (driverSnap.data() ?? {}) as Record<string, any>;
    const pendingMap =
      driverData.pendingDocumentRenewals &&
      typeof driverData.pendingDocumentRenewals === "object"
        ? { ...(driverData.pendingDocumentRenewals as Record<string, any>) }
        : {};
    const entry = pendingMap[renewalKey];
    if (!entry || typeof entry !== "object") {
      throw new HttpsError(
        "not-found",
        "Pending document renewal entry not found."
      );
    }

    const now = admin.firestore.FieldValue.serverTimestamp();
    const slotLabel = String(entry.slotLabel ?? renewalKey);

    if (approved) {
      const source = String(entry.source ?? "driver");
      const docKey = String(entry.docKey ?? renewalKey);
      const documentUrl = String(entry.documentUrl ?? "");
      const expIso = String(entry.proposedExpiresAt ?? "");

      if (source === "vehicle") {
        const vehicleId = String(entry.vehicleId ?? "").trim();
        const vehRef = driverRef.collection("vehicles").doc(vehicleId);
        const vehSlotLabel = VEHICLE_SLOT_LABELS[docKey] ?? docKey;
        await vehRef.set(
          {
            documents: { [vehSlotLabel]: documentUrl },
            documentExpiries: { [docKey]: expIso },
            updatedAt: now,
          },
          { merge: true }
        );
      } else {
        const existingIdType = String(driverData.idType ?? "")
          .trim()
          .toLowerCase();
        const driverUpdate: Record<string, unknown> = { updatedAt: now };
        if (docKey === "driver_inspection") {
          driverUpdate.inspectionExpiry = expIso;
          driverUpdate.inspectionRenewalUrl = documentUrl;
        } else if (docKey === "driver_insurance") {
          driverUpdate.insuranceExpiry = expIso;
          driverUpdate.insuranceRenewalUrl = documentUrl;
        } else if (docKey === "driver_license") {
          driverUpdate.licenseExpiry = expIso;
          driverUpdate.licenseRenewalUrl = documentUrl;
          if (existingIdType.includes("license")) {
            driverUpdate.idExpiryDate = expIso;
            driverUpdate.idFrontUrl = documentUrl;
          }
        } else {
          driverUpdate.idExpiryDate = expIso;
          driverUpdate.idFrontUrl = documentUrl;
        }
        await driverRef.set(driverUpdate, { merge: true });
      }
    }

    delete pendingMap[renewalKey];
    await driverRef.update({
      [`pendingDocumentRenewals.${renewalKey}`]:
        admin.firestore.FieldValue.delete(),
      hasPendingDocumentRenewal: Object.keys(pendingMap).length > 0,
      updatedAt: now,
    });

    const refreshedSnap = await driverRef.get();
    const evaluation = await syncSingleDriverCompliance(
      driverId,
      (refreshedSnap.data() ?? {}) as Record<string, unknown>
    );

    const title = approved
      ? `${slotLabel} Verified ✅`
      : `${slotLabel} Renewal Not Approved ⚠️`;
    const body = approved
      ? `Your renewed ${slotLabel} was verified by SeseHub.`
      : `Your ${slotLabel} renewal was rejected: ${reason || "Please upload a clearer valid document."}`;

    await db()
      .collection("users")
      .doc(driverId)
      .collection("notifications")
      .add({
        title,
        body,
        type: approved ? "document_renewal_approved" : "document_renewal_rejected",
        isRead: false,
        createdAt: now,
      });

    await admin
      .messaging()
      .send({
        topic: `driver_${driverId}`,
        notification: { title, body },
        android: {
          priority: "high",
          notification: { sound: "sese_alert_chime", channelId: "sese_system" },
        },
        data: {
          type: approved
            ? "document_renewal_approved"
            : "document_renewal_rejected",
        },
      })
      .catch(() => {});

    await writeOperationalAuditLog({
      actorUid,
      actorEmail,
      action: approved
        ? "document_renewal_approved"
        : "document_renewal_rejected",
      targetCollection: "drivers",
      targetDocId: driverId,
      reason: approved ? `Approved ${slotLabel}` : reason || `Rejected ${slotLabel}`,
    });

    return {
      success: true,
      approved,
      isOrderPaused: evaluation.isOrderPaused,
      pausedReason: evaluation.pausedReason,
    };
  }
);

interface DriverDocOverridePayload {
  driverId?: string;
  enabled?: boolean;
  reason?: string;
  durationHours?: number;
}

/**
 * Hub Admin / Staff override allowing an administrator to temporarily exempt
 * a driver from automatic expired-document order pause (with audit reason).
 */
export const setDriverDocumentOverride = hubAdminOnCall<DriverDocOverridePayload>(
  async (request) => {
    await assertHubStaffOrAdmin(request.auth);

    const callerEmail = String(request.auth?.token?.email ?? "")
      .trim()
      .toLowerCase();
    const driverId = String(request.data?.driverId ?? "").trim();
    const enabled = request.data?.enabled === true;
    const reason = String(request.data?.reason ?? "").trim();
    const durationHoursRaw = Number(request.data?.durationHours ?? 0);

    if (!driverId) {
      throw new HttpsError("invalid-argument", "driverId is required.");
    }
    if (enabled && reason.length < 3) {
      throw new HttpsError(
        "invalid-argument",
        "An audit reason is required to grant a document override."
      );
    }

    let adminSeqId = "SH0000";
    if (callerEmail) {
      const staffSnap = await db().collection("hub_staff").doc(callerEmail).get();
      const seq = String(staffSnap.data()?.sequentialId ?? "").trim();
      if (seq.startsWith("SH")) adminSeqId = seq;
    }

    const expiresAt =
      enabled && Number.isFinite(durationHoursRaw) && durationHoursRaw > 0
        ? new Date(Date.now() + durationHoursRaw * 3600 * 1000).toISOString()
        : null;

    const driverRef = db().collection("drivers").doc(driverId);
    const driverSnap = await driverRef.get();
    if (!driverSnap.exists) {
      throw new HttpsError("not-found", "Driver record not found.");
    }

    await driverRef.set(
      {
        adminDocumentOverride: {
          enabled,
          reason: enabled ? reason : "",
          overriddenByEmail: callerEmail,
          overriddenBySeqId: adminSeqId,
          expiresAt,
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
      },
      { merge: true }
    );

    const refreshedSnap = await driverRef.get();
    const evaluation = await syncSingleDriverCompliance(
      driverId,
      (refreshedSnap.data() ?? {}) as Record<string, unknown>
    );

    await writeOperationalAuditLog({
      actorUid: request.auth?.uid ?? "",
      actorEmail: callerEmail,
      action: enabled
        ? "driver_document_override_enabled"
        : "driver_document_override_cleared",
      targetCollection: "drivers",
      targetDocId: driverId,
      reason: `${adminSeqId ? `[${adminSeqId}] ` : ""}${reason}`.trim(),
    });

    return {
      success: true,
      enabled,
      isOrderPaused: evaluation.isOrderPaused,
      pausedReason: evaluation.pausedReason,
      overriddenBySeqId: adminSeqId,
      expiresAt,
    };
  }
);
