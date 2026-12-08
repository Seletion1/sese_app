/**
 * hubAlerts.ts — Unified SeseHub Review & Operational Push Notifications.
 *
 * Broadcasts high-priority FCM push notifications to the `hub_review_alerts`
 * topic whenever new verification, profile-photo, vehicle, document-renewal,
 * agent-application, low-rating, or withdrawal review items enter the Hub queue.
 */

import * as admin from "firebase-admin";
import {
  onDocumentCreated,
  onDocumentWritten,
} from "firebase-functions/v2/firestore";

const HUB_REVIEW_TOPIC = "hub_review_alerts";

const PENDING_STATUSES = new Set([
  "pending",
  "pending_review",
  "pending_human_review",
  "submitted",
  "pending_verification",
]);

function normStatus(v: unknown): string {
  return String(v ?? "").trim().toLowerCase();
}

function displayNameOf(data: Record<string, unknown>, fallback: string): string {
  const full = String(data.fullName ?? data.name ?? "").trim();
  if (full) return full;
  const parts = [data.firstName, data.lastName]
    .map((x) => String(x ?? "").trim())
    .filter(Boolean)
    .join(" ");
  if (parts) return parts;
  const email = String(data.email ?? "").trim();
  if (email) return email;
  return fallback;
}

function timestampKey(v: unknown): string {
  if (!v) return "";
  if (typeof v === "object" && v !== null && "toMillis" in v) {
    const fn = (v as { toMillis?: () => number }).toMillis;
    if (typeof fn === "function") return String(fn.call(v));
  }
  return String(v);
}

async function sendHubReviewAlert(params: {
  title: string;
  body: string;
  type: string;
  targetTab: string;
  docId: string;
  extra?: Record<string, string>;
}): Promise<void> {
  try {
    await admin.messaging().send({
      topic: HUB_REVIEW_TOPIC,
      notification: {
        title: params.title,
        body: params.body,
      },
      android: {
        priority: "high",
        notification: {
          sound: "sese_alert_chime",
          channelId: "sese_system",
        },
      },
      apns: {
        payload: {
          aps: {
            sound: "default",
            "interruption-level": "time-sensitive",
          },
        },
      },
      data: {
        type: params.type,
        targetTab: params.targetTab,
        docId: params.docId,
        ...(params.extra ?? {}),
      },
    });
  } catch (err) {
    console.warn(`hubAlerts[${params.type}] FCM send failed:`, err);
  }
}

/**
 * Notifies SeseHub when a driver submits KYC documents, a new/updated profile
 * photo, or a replacement compliance document renewal.
 */
export const onHubDriverReviewAlert = onDocumentWritten(
  "drivers/{driverId}",
  async (event) => {
    const before = (event.data?.before.data() ?? {}) as Record<string, unknown>;
    const after = event.data?.after.data() as Record<string, unknown> | undefined;
    if (!after) return;

    const driverId = event.params.driverId;
    const name = displayNameOf(after, "A driver");

    const wasPendingKyc =
      PENDING_STATUSES.has(normStatus(before.verificationStatus)) ||
      PENDING_STATUSES.has(normStatus(before.profileStatus)) ||
      before.isPendingReview === true;
    const isNowPendingKyc =
      PENDING_STATUSES.has(normStatus(after.verificationStatus)) ||
      PENDING_STATUSES.has(normStatus(after.profileStatus)) ||
      after.isPendingReview === true;

    const wasPendingPhoto =
      before.isPendingPhotoReview === true ||
      Boolean(String(before.pendingPhotoUrl ?? "").trim());
    const afterPendingPhoto = String(after.pendingPhotoUrl ?? "").trim();
    const isNowPendingPhoto =
      after.isPendingPhotoReview === true || afterPendingPhoto.length > 0;
    const photoUrlChanged =
      afterPendingPhoto.length > 0 &&
      afterPendingPhoto !== String(before.pendingPhotoUrl ?? "").trim();

    const renewalChanged =
      Boolean(after.renewalSubmittedAt) &&
      timestampKey(after.renewalSubmittedAt) !==
        timestampKey(before.renewalSubmittedAt);

    const wasPendingEdit = before.isPendingProfileUpdate === true;
    const isNowPendingEdit = after.isPendingProfileUpdate === true;

    if (!wasPendingKyc && isNowPendingKyc) {
      await sendHubReviewAlert({
        title: "Driver Verification Pending",
        body: `${name} submitted driver verification documents for review.`,
        type: "driver_kyc_review",
        targetTab: "fleet",
        docId: driverId,
      });
    } else if ((!wasPendingPhoto && isNowPendingPhoto) || photoUrlChanged) {
      await sendHubReviewAlert({
        title: "Driver Photo Needs Approval",
        body: `${name} submitted a new profile photo for Hub approval.`,
        type: "driver_photo_review",
        targetTab: "fleet",
        docId: driverId,
      });
    } else if (!wasPendingEdit && isNowPendingEdit) {
      await sendHubReviewAlert({
        title: "Driver Profile Edit Pending",
        body: `${name} requested profile changes awaiting Hub approval.`,
        type: "driver_profile_edit",
        targetTab: "fleet",
        docId: driverId,
      });
    } else if (renewalChanged) {
      await sendHubReviewAlert({
        title: "Driver Document Renewal",
        body: `${name} uploaded a renewed compliance document for verification.`,
        type: "driver_doc_renewal",
        targetTab: "fleet",
        docId: driverId,
      });
    }
  }
);

/**
 * Notifies SeseHub when a customer submits KYC documents or a new/changed
 * profile photo for Hub approval.
 */
export const onHubCustomerReviewAlert = onDocumentWritten(
  "users/{userId}",
  async (event) => {
    const before = (event.data?.before.data() ?? {}) as Record<string, unknown>;
    const after = event.data?.after.data() as Record<string, unknown> | undefined;
    if (!after) return;

    const userId = event.params.userId;
    const name = displayNameOf(after, "A customer");

    const wasPendingKyc =
      PENDING_STATUSES.has(normStatus(before.customerVerificationStatus)) ||
      PENDING_STATUSES.has(normStatus(before.verificationStatus)) ||
      before.isPendingReview === true;
    const isNowPendingKyc =
      PENDING_STATUSES.has(normStatus(after.customerVerificationStatus)) ||
      PENDING_STATUSES.has(normStatus(after.verificationStatus)) ||
      after.isPendingReview === true;

    const wasPendingPhoto =
      before.isPendingPhotoReview === true ||
      Boolean(String(before.pendingPhotoUrl ?? "").trim());
    const afterPendingPhoto = String(after.pendingPhotoUrl ?? "").trim();
    const isNowPendingPhoto =
      after.isPendingPhotoReview === true || afterPendingPhoto.length > 0;
    const photoUrlChanged =
      afterPendingPhoto.length > 0 &&
      afterPendingPhoto !== String(before.pendingPhotoUrl ?? "").trim();

    const wasPendingEdit = before.isPendingProfileUpdate === true;
    const isNowPendingEdit = after.isPendingProfileUpdate === true;

    if (!wasPendingKyc && isNowPendingKyc) {
      await sendHubReviewAlert({
        title: "Customer KYC Pending",
        body: `${name} submitted customer verification documents for review.`,
        type: "customer_kyc_review",
        targetTab: "fleet",
        docId: userId,
      });
    } else if ((!wasPendingPhoto && isNowPendingPhoto) || photoUrlChanged) {
      await sendHubReviewAlert({
        title: "Customer Photo Needs Approval",
        body: `${name} added or updated a profile photo awaiting approval.`,
        type: "customer_photo_review",
        targetTab: "fleet",
        docId: userId,
      });
    } else if (!wasPendingEdit && isNowPendingEdit) {
      await sendHubReviewAlert({
        title: "Customer Profile Edit Pending",
        body: `${name} requested profile changes awaiting Hub approval.`,
        type: "customer_profile_edit",
        targetTab: "fleet",
        docId: userId,
      });
    }
  }
);

/**
 * Notifies SeseHub when a vehicle is submitted/resubmitted for inspection or
 * a vehicle compliance document renewal is uploaded.
 */
export const onHubVehicleReviewAlert = onDocumentWritten(
  "drivers/{driverId}/vehicles/{vehicleId}",
  async (event) => {
    const before = (event.data?.before.data() ?? {}) as Record<string, unknown>;
    const after = event.data?.after.data() as Record<string, unknown> | undefined;
    if (!after) return;

    const { driverId, vehicleId } = event.params;
    const plate = String(after.licensePlate ?? after.plateNumber ?? "").trim();
    const label = [after.make, after.model, plate ? `(${plate})` : ""]
      .map((x) => String(x ?? "").trim())
      .filter(Boolean)
      .join(" ") || "A vehicle";

    const wasPending =
      PENDING_STATUSES.has(normStatus(before.verificationStatus)) ||
      before.isPendingReview === true;
    const isNowPending =
      PENDING_STATUSES.has(normStatus(after.verificationStatus)) ||
      after.isPendingReview === true ||
      (!event.data?.before.exists && after.isVerified !== true && after.isVehicleVerified !== true);

    const renewalChanged =
      Boolean(after.renewalSubmittedAt) &&
      timestampKey(after.renewalSubmittedAt) !==
        timestampKey(before.renewalSubmittedAt);

    if (!wasPending && isNowPending) {
      await sendHubReviewAlert({
        title: "Vehicle Verification Pending",
        body: `${label} was submitted for Hub inspection.`,
        type: "vehicle_review",
        targetTab: "fleet",
        docId: vehicleId,
        extra: { driverId, vehicleId },
      });
    } else if (renewalChanged) {
      await sendHubReviewAlert({
        title: "Vehicle Document Renewal",
        body: `${label} uploaded a renewed document.`,
        type: "vehicle_doc_renewal",
        targetTab: "fleet",
        docId: vehicleId,
        extra: { driverId, vehicleId },
      });
    }
  }
);

/**
 * Notifies SeseHub when a user submits an Agent ("Work With Us") application.
 */
export const onHubAgentApplicationAlert = onDocumentCreated(
  "agent_applications/{appId}",
  async (event) => {
    const data = event.data?.data() as Record<string, unknown> | undefined;
    if (!data) return;
    if (normStatus(data.status || "pending") !== "pending") return;

    const name = displayNameOf(data, "An applicant");
    await sendHubReviewAlert({
      title: "New Agent Application",
      body: `${name} applied to join SeSe as an agent.`,
      type: "agent_application",
      targetTab: "onboarding",
      docId: event.params.appId,
    });
  }
);

/**
 * Notifies SeseHub when a trip receives a 1-2 star low rating requiring review.
 */
export const onHubLowRatingAlert = onDocumentCreated(
  "low_rating_reviews/{reviewId}",
  async (event) => {
    const data = event.data?.data() as Record<string, unknown> | undefined;
    if (!data) return;
    const rating = data.rating ?? data.stars ?? "";
    const label = rating ? `${rating}-star` : "low";
    await sendHubReviewAlert({
      title: "Low Rating Review Flagged",
      body: `A trip received a ${label} rating and awaits Hub review.`,
      type: "low_rating_review",
      targetTab: "ratings",
      docId: event.params.reviewId,
    });
  }
);

/**
 * Notifies SeseHub when a user or driver requests a referral/payout withdrawal.
 */
export const onHubWithdrawalRequestAlert = onDocumentCreated(
  "withdrawal_requests/{requestId}",
  async (event) => {
    const data = event.data?.data() as Record<string, unknown> | undefined;
    if (!data) return;
    const name = displayNameOf(data, "A user");
    const amount = data.amountNaira ?? data.amount ?? "";
    const amountStr = amount ? ` (₦${amount})` : "";
    await sendHubReviewAlert({
      title: "New Withdrawal Request",
      body: `${name} requested a payout${amountStr}.`,
      type: "withdrawal_request",
      targetTab: "config",
      docId: event.params.requestId,
    });
  }
);
