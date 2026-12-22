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
import {
  extractFirstName,
  findRegisteredUserByPhone,
  normalizePhoneE164,
} from "./sos/emergencyContacts";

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
 * Server-side 0%-trust gate + Hub alert for `admin_applications/{uid}` ("Work With Us").
 *
 * Enforces the Hub-configurable `system_config/referral_settings.minReferralsForAdmin`
 * threshold (default 10). If a tampered client submits with fewer than the required
 * unique referrals, the server immediately marks the application rejected; otherwise
 * it stamps `verifiedReferralCount` and alerts SeseHub reviewers.
 */
export const onAdminApplicationSubmitted = onDocumentWritten(
  "admin_applications/{uid}",
  async (event) => {
    const afterSnap = event.data?.after;
    if (!afterSnap?.exists) return;

    const after = afterSnap.data() as Record<string, unknown> | undefined;
    if (!after) return;

    const before = event.data?.before?.exists
      ? (event.data.before.data() as Record<string, unknown>)
      : undefined;

    const afterStatus = normStatus(after.status || "pending");
    const beforeStatus = before ? normStatus(before.status) : "";

    // Only run on initial creation or resubmission into `pending`.
    if (afterStatus !== "pending") return;
    if (before && beforeStatus === "pending" && typeof after.verifiedReferralCount === "number") {
      return;
    }

    const uid = event.params.uid;
    const firestore = admin.firestore();

    let minRequired = 10;
    try {
      const cfgSnap = await firestore
        .collection("system_config")
        .doc("referral_settings")
        .get();
      const raw = cfgSnap.data()?.minReferralsForAdmin;
      if (typeof raw === "number" && Number.isFinite(raw) && raw >= 0) {
        minRequired = Math.floor(raw);
      }
    } catch (err) {
      console.warn("[onAdminApplicationSubmitted] referral_settings read failed:", err);
    }

    const seenReferees = new Set<string>();
    const collect = (snap: admin.firestore.QuerySnapshot) => {
      for (const doc of snap.docs) {
        if (doc.id && doc.id !== uid) {
          seenReferees.add(doc.id);
        }
      }
    };

    const [uSub, dSub, uQuery, dQuery] = await Promise.all([
      firestore.collection("users").doc(uid).collection("referrals").get().catch(() => null),
      firestore.collection("drivers").doc(uid).collection("referrals").get().catch(() => null),
      firestore.collection("users").where("referredBy", "==", uid).get().catch(() => null),
      firestore.collection("drivers").where("referredBy", "==", uid).get().catch(() => null),
    ]);
    if (uSub) collect(uSub);
    if (dSub) collect(dSub);
    if (uQuery) collect(uQuery);
    if (dQuery) collect(dQuery);

    const referralCount = seenReferees.size;

    if (referralCount < minRequired) {
      await afterSnap.ref.set(
        {
          status: "rejected",
          rejectionReason: `Minimum referral requirement not met (${referralCount}/${minRequired} referrals).`,
          verifiedReferralCount: referralCount,
          minReferralsRequiredAtSubmission: minRequired,
          autoRejectedByServer: true,
          updatedAt: new Date().toISOString(),
        },
        { merge: true }
      );
      return;
    }

    await afterSnap.ref.set(
      {
        verifiedReferralCount: referralCount,
        minReferralsRequiredAtSubmission: minRequired,
        autoRejectedByServer: false,
      },
      { merge: true }
    );

    const name = displayNameOf(after, "An applicant");
    await sendHubReviewAlert({
      title: "New Agent Application",
      body: `${name} (${referralCount} referrals) applied to join SeSe as an agent.`,
      type: "agent_application",
      targetTab: "onboarding",
      docId: uid,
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

/**
 * Two-way Family Profile push + in-app notification trigger on `family_links/{linkId}`.
 *
 * Sends targeted notifications to `users/{targetUid}/notifications` and FCM topic
 * `user_{targetUid}` when a child lists a parent, when a parent requests a child,
 * or when either side confirms the link.
 */
export const onFamilyLinkWritten = onDocumentWritten(
  "family_links/{linkId}",
  async (event) => {
    const afterSnap = event.data?.after;
    if (!afterSnap?.exists) return;
    const after = afterSnap.data() as Record<string, unknown> | undefined;
    if (!after) return;

    const before = event.data?.before?.exists
      ? (event.data.before.data() as Record<string, unknown>)
      : undefined;

    const afterStatus = normStatus(after.status);
    const beforeStatus = before ? normStatus(before.status) : "";
    if (before && afterStatus === beforeStatus) return;

    const linkId = event.params.linkId;
    const firestore = admin.firestore();
    let parentUid = String(after.parentUid ?? "").trim();
    let childUid = String(after.childUid ?? "").trim();
    const parentName = String(after.parentName ?? "Your Parent/Guardian").trim() || "Your Parent/Guardian";
    const childName = String(after.childName ?? "Your Child").trim() || "Your Child";
    const relationship = String(after.relationship ?? "Family Member").trim() || "Family Member";
    const initiatedBy = normStatus(after.initiatedBy);
    let effectiveStatus = afterStatus;

    // Server-side E.164 phone matching (0% client trust): clients cannot list
    // `users` under firestore.rules, so newly created invites often arrive with
    // status == "invited" / "unregistered" and a null counterpart UID. Match
    // server-side and upgrade to pending approval so the recipient is notified.
    if (
      initiatedBy === "parent" &&
      !childUid &&
      (afterStatus === "invited" || afterStatus === "pending_child_approval")
    ) {
      const childPhone = normalizePhoneE164(after.childPhoneNormalized);
      if (childPhone) {
        const match = await findRegisteredUserByPhone(firestore, childPhone, parentUid);
        if (match) {
          childUid = match.uid;
          effectiveStatus = "pending_child_approval";
          await afterSnap.ref.set(
            {
              childUid: match.uid,
              childName: match.fullName || childName,
              status: "pending_child_approval",
              updatedAt: admin.firestore.FieldValue.serverTimestamp(),
            },
            { merge: true }
          );
          if (afterStatus !== "pending_child_approval") return;
        }
      }
    } else if (
      initiatedBy === "child" &&
      !parentUid &&
      (afterStatus === "unregistered" || afterStatus === "pending_parent_approval")
    ) {
      const parentPhone = normalizePhoneE164(after.parentPhoneNormalized);
      if (parentPhone) {
        const match = await findRegisteredUserByPhone(firestore, parentPhone, childUid);
        if (match) {
          parentUid = match.uid;
          effectiveStatus = "pending_parent_approval";
          await afterSnap.ref.set(
            {
              parentUid: match.uid,
              parentName: match.fullName || parentName,
              status: "pending_parent_approval",
              updatedAt: admin.firestore.FieldValue.serverTimestamp(),
            },
            { merge: true }
          );
          if (afterStatus !== "pending_parent_approval") return;
        }
      }
    }

    const parentFirst = extractFirstName(parentName, "Your Parent");
    const childFirst = extractFirstName(childName, "Your Child");

    let targetUid = "";
    let title = "";
    let body = "";

    if (effectiveStatus === "pending_parent_approval" && parentUid) {
      targetUid = parentUid;
      title = "Family Link Request";
      body = `${childFirst} added you as their ${relationship}. Tap to Accept or Decline.`;
    } else if (effectiveStatus === "pending_child_approval" && childUid) {
      targetUid = childUid;
      title = "Family Link Request";
      body = `${parentFirst} added you as their ${relationship}. Tap to Accept or Decline.`;
    } else if (effectiveStatus === "linked") {
      if (initiatedBy === "parent" && parentUid) {
        targetUid = parentUid;
        title = "Family Link Confirmed";
        body = `${childFirst} accepted your request as ${relationship}.`;
      } else if (childUid) {
        targetUid = childUid;
        title = "Family Link Confirmed";
        body = `${parentFirst} accepted your request as ${relationship}.`;
      }
    } else if (effectiveStatus === "declined") {
      if (initiatedBy === "parent" && parentUid) {
        targetUid = parentUid;
        title = "Family Link Declined";
        body = `${childFirst} declined your Family Profile link request.`;
      } else if (childUid) {
        targetUid = childUid;
        title = "Family Link Declined";
        body = `${parentFirst} declined your Family Profile link request.`;
      }
    }

    if (!targetUid || !title) return;

    try {
      await firestore
        .collection("users")
        .doc(targetUid)
        .collection("notifications")
        .add({
          title,
          body,
          type: "family_link",
          linkId,
          relationship,
          status: effectiveStatus,
          isRead: false,
          read: false,
          createdAt: admin.firestore.FieldValue.serverTimestamp(),
        });
    } catch (err) {
      console.warn("[onFamilyLinkWritten] in-app notification write failed:", err);
    }

    try {
      await admin.messaging().send({
        topic: `user_${targetUid}`,
        notification: { title, body },
        data: {
          type: "family_link",
          linkId,
          relationship,
          status: effectiveStatus,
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
    } catch (err) {
      console.warn("[onFamilyLinkWritten] FCM send failed:", err);
    }
  }
);

/**
 * Real-time SOS Emergency Alert dispatcher on `sos_alerts/{alertId}`.
 *
 * - On creation (`status == "active"`): pushes high-priority FCM + in-app alerts
 *   to every notified contact UID (and linked parents) AND escalates to SeseHub.
 * - On resolution (`active` -> `resolved`): notifies contacts/parents that the
 *   user is marked safe.
 */
export const onSosAlertWritten = onDocumentWritten(
  "sos_alerts/{alertId}",
  async (event) => {
    const afterSnap = event.data?.after;
    if (!afterSnap?.exists) return;
    const after = afterSnap.data() as Record<string, unknown> | undefined;
    if (!after) return;

    const before = event.data?.before?.exists
      ? (event.data.before.data() as Record<string, unknown>)
      : undefined;

    const afterStatus = normStatus(after.status);
    const beforeStatus = before ? normStatus(before.status) : "";
    const alertId = event.params.alertId;
    const triggeredByUid = String(after.triggeredByUid ?? "").trim();

    if (before && afterStatus === beforeStatus) {
      // Send a silent data-only FCM update whenever a new ambient audio chunk
      // is appended so recipients see new clips appear live in real time.
      const beforeClips = Array.isArray(before.audioClips) ? before.audioClips.length : 0;
      const afterClips = Array.isArray(after.audioClips) ? after.audioClips.length : 0;
      if (afterStatus === "active" && afterClips > beforeClips) {
        const rawUids = Array.isArray(after.notifiedContactUids) ? after.notifiedContactUids : [];
        const silentRecipients = Array.from(
          new Set(
            rawUids
              .map((u) => String(u ?? "").trim())
              .filter((u) => u.length > 0 && u !== triggeredByUid)
          )
        );
        await Promise.all(
          silentRecipients.map(async (targetUid) => {
            try {
              await admin.messaging().send({
                topic: `user_${targetUid}`,
                data: {
                  type: "sos_audio_clip",
                  alertId,
                  clipCount: String(afterClips),
                },
                android: { priority: "high" },
                apns: {
                  headers: { "apns-push-type": "background", "apns-priority": "5" },
                  payload: { aps: { "content-available": 1 } },
                },
              });
            } catch (err) {
              console.warn(`[onSosAlertWritten] silent clip FCM (${targetUid}) failed:`, err);
            }
          })
        );
      }
      return;
    }

    const triggeredByName = String(after.triggeredByName ?? "SeSe User").trim() || "SeSe User";
    const triggeredByRole = String(after.triggeredByRole ?? "customer").trim();
    const isMinor = after.isMinor === true;
    const trackingUrl = `https://seseride.com/sos/${alertId}`;

    const rawUids = Array.isArray(after.notifiedContactUids) ? after.notifiedContactUids : [];
    const recipientUids = new Set<string>(
      rawUids.map((u) => String(u ?? "").trim()).filter((u) => u.length > 0 && u !== triggeredByUid)
    );

    const firestore = admin.firestore();

    // Ensure linked parents in family_links are always included for minors
    if (isMinor && triggeredByUid) {
      try {
        const famSnap = await firestore
          .collection("family_links")
          .where("childUid", "==", triggeredByUid)
          .where("status", "==", "linked")
          .get();
        for (const doc of famSnap.docs) {
          const pUid = String(doc.data().parentUid ?? "").trim();
          if (pUid && pUid !== triggeredByUid) recipientUids.add(pUid);
        }
      } catch (err) {
        console.warn("[onSosAlertWritten] family_links lookup failed:", err);
      }
    }

    if (afterStatus === "active") {
      const title = "EMERGENCY SOS";
      const body = `EMERGENCY SOS: ${triggeredByName} needs help! Tap to view live location.`;

      await Promise.all(
        Array.from(recipientUids).map(async (targetUid) => {
          try {
            await firestore
              .collection("users")
              .doc(targetUid)
              .collection("notifications")
              .add({
                title,
                body,
                type: "sos_alert",
                alertId,
                trackingUrl,
                isRead: false,
                read: false,
                createdAt: admin.firestore.FieldValue.serverTimestamp(),
              });
          } catch (err) {
            console.warn(`[onSosAlertWritten] in-app notif (${targetUid}) failed:`, err);
          }
          try {
            await admin.messaging().send({
              topic: `user_${targetUid}`,
              notification: { title, body },
              data: {
                type: "sos_alert",
                alertId,
                trackingUrl,
                click_action: "FLUTTER_NOTIFICATION_CLICK",
              },
              android: {
                priority: "high",
                notification: { sound: "default" },
              },
              apns: {
                payload: { aps: { sound: "default", "interruption-level": "time-sensitive" } },
              },
            });
          } catch (err) {
            console.warn(`[onSosAlertWritten] FCM (${targetUid}) failed:`, err);
          }
        })
      );

      await sendHubReviewAlert({
        title: "EMERGENCY SOS ALERT",
        body: `${triggeredByName} (${isMinor ? "MINOR • " : ""}${triggeredByRole}) triggered an active SOS alert.`,
        type: "sos_alert",
        targetTab: "trips",
        docId: alertId,
      });
    } else if (afterStatus === "resolved" && beforeStatus === "active") {
      const title = "SOS Alert Resolved";
      const body = `${triggeredByName} ended the SOS alert and is marked safe.`;
      await Promise.all(
        Array.from(recipientUids).map(async (targetUid) => {
          try {
            await firestore
              .collection("users")
              .doc(targetUid)
              .collection("notifications")
              .add({
                title,
                body,
                type: "sos_resolved",
                alertId,
                read: false,
                createdAt: admin.firestore.FieldValue.serverTimestamp(),
              });
          } catch (_) {}
          try {
            await admin.messaging().send({
              topic: `user_${targetUid}`,
              notification: { title, body },
              data: { type: "sos_resolved", alertId },
              android: { priority: "high" },
            });
          } catch (_) {}
        })
      );
    }
  }
);
