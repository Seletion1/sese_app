import * as admin from "firebase-admin";
import { HttpsError } from "firebase-functions/v2/https";
import { onDocumentCreated, onDocumentUpdated } from "firebase-functions/v2/firestore";
import { writeOperationalAuditLog } from "./auditLogs";
import { guardedOnCall, hubAdminOnCall } from "./accountGuard";
import { _assignSequentialId } from "./sequentialIds";

const db = () => admin.firestore();

function _isDocVerified(data: Record<string, unknown> | undefined): boolean {
  if (!data) return false;
  return (
    data.isProfileVerified === true ||
    data.isVerifiedCustomer === true ||
    data.verificationStatus === "approved" ||
    data.verificationStatus === "verified" ||
    data.customerVerificationStatus === "verified" ||
    data.customerVerificationStatus === "approved"
  );
}

/**
 * Trigger: onUserCreated
 *
 * Runs upon customer profile creation in users/{userId}.
 * Immediately assigns the customer's chronological Sequential ID (`SC0001`, ...)
 * stamped with the exact date/time this customer profile was created.
 */
export const onUserCreated = onDocumentCreated(
  "users/{userId}",
  async (event) => {
    const userId = event.params.userId;
    const data = event.data?.data();
    if (!data) return;
    try {
      await _assignSequentialId(userId, "customer");
    } catch (err) {
      console.warn(`onUserCreated sequential ID assignment failed for ${userId}:`, err);
    }
  }
);

/**
 * Trigger: onDriverCreated
 *
 * Runs upon driver profile creation in drivers/{driverId}.
 * Immediately assigns the driver's chronological Sequential ID (`SD0001`, ...)
 * stamped with the exact date/time this driver profile was created.
 */
export const onDriverCreated = onDocumentCreated(
  "drivers/{driverId}",
  async (event) => {
    const driverId = event.params.driverId;
    const data = event.data?.data();
    if (!data) return;
    try {
      await _assignSequentialId(driverId, "driver");
    } catch (err) {
      console.warn(`onDriverCreated sequential ID assignment failed for ${driverId}:`, err);
    }
  }
);

/**
 * Trigger: onUserUpdated
 *
 * Runs on updates to users/{userId}. Assigns the official sequential Member ID
 * (`SC...`) once the account becomes verified if not already assigned.
 */
export const onUserUpdated = onDocumentUpdated(
  "users/{userId}",
  async (event) => {
    const after = event.data?.after.data();
    if (!after || !_isDocVerified(after)) return;

    const existingSeq = String(after.sequentialId ?? "").trim();
    if (existingSeq.startsWith("SC")) return;

    const userId = event.params.userId;
    try {
      await _assignSequentialId(userId, "customer");
    } catch (err) {
      console.warn(`onUserUpdated sequential ID assignment failed for ${userId}:`, err);
    }
  }
);

/**
 * Trigger: onDriverUpdated
 *
 * Runs on updates to drivers/{driverId}. Assigns the official sequential Member ID
 * (`SD...`) once the account becomes verified if not already assigned.
 */
export const onDriverUpdated = onDocumentUpdated(
  "drivers/{driverId}",
  async (event) => {
    const after = event.data?.after.data();
    if (!after || !_isDocVerified(after)) return;

    const existingSeq = String(after.sequentialId ?? "").trim();
    if (existingSeq.startsWith("SD")) return;

    const driverId = event.params.driverId;
    try {
      await _assignSequentialId(driverId, "driver");
    } catch (err) {
      console.warn(`onDriverUpdated sequential ID assignment failed for ${driverId}:`, err);
    }
  }
);

function _isHubStaffActive(data: Record<string, unknown> | undefined): boolean {
  if (!data) return false;
  return (
    data.active === true ||
    data.status === "active" ||
    data.active === undefined
  ) && data.active !== false && data.status !== "revoked" && data.status !== "suspended";
}

/**
 * Trigger: onHubStaffCreated
 *
 * Assigns an official sequential Staff ID (`SH0001`, `SH0002`, ...) when a new
 * `hub_staff/{staffId}` record is created, and records an audit entry.
 */
export const onHubStaffCreated = onDocumentCreated(
  "hub_staff/{staffId}",
  async (event) => {
    const staffId = event.params.staffId;
    const data = event.data?.data();
    if (!data) return;

    const actorEmail = String(data.updatedBy ?? data.assignedBy ?? "").trim().toLowerCase();
    const actorUid = String(data.updatedByUid ?? data.assignedByUid ?? "hub_staff_trigger").trim();
    const perms = Array.isArray(data.assignedPermissions) ? data.assignedPermissions : [];
    writeOperationalAuditLog({
      actorUid,
      actorEmail,
      action: "staff_provisioned",
      targetCollection: "hub_staff",
      targetDocId: staffId,
      reason: `role=${String(data.role ?? "")} status=${String(data.status ?? "active")} scope=${String(data.countryScope ?? "global")} perms=${perms.length}`,
    }).catch((err) => console.warn(`onHubStaffCreated audit log failed for ${staffId}:`, err));

    if (!_isHubStaffActive(data)) return;
    try {
      await _assignSequentialId(staffId, "staff");
    } catch (err) {
      console.warn(`onHubStaffCreated sequential ID assignment failed for ${staffId}:`, err);
    }
  }
);

function _sameStringList(a: unknown, b: unknown): boolean {
  const listA = Array.isArray(a) ? a.map((v) => String(v)).sort() : [];
  const listB = Array.isArray(b) ? b.map((v) => String(v)).sort() : [];
  if (listA.length !== listB.length) return false;
  return listA.every((val, i) => val === listB[i]);
}

/**
 * Trigger: onHubStaffUpdated
 *
 * 1. Writes an immutable entry to `admin_audit_logs` whenever staff role,
 *    active/status state, permissions, or countryScope changes.
 * 2. Backfills `SH...` sequential Staff ID if an active hub staff document lacks one.
 */
export const onHubStaffUpdated = onDocumentUpdated(
  "hub_staff/{staffId}",
  async (event) => {
    const before = event.data?.before.data();
    const after = event.data?.after.data();
    if (!after) return;

    const staffId = event.params.staffId;
    const prevRole = String(before?.role ?? "");
    const nextRole = String(after.role ?? "");
    const prevActive = before?.active !== false;
    const nextActive = after.active !== false;
    const prevStatus = String(before?.status ?? (prevActive ? "active" : "inactive")).toLowerCase();
    const nextStatus = String(after.status ?? (nextActive ? "active" : "inactive")).toLowerCase();
    const prevScope = String(before?.countryScope ?? "global");
    const nextScope = String(after.countryScope ?? "global");
    const permsChanged =
      !_sameStringList(before?.assignedPermissions, after.assignedPermissions) ||
      !_sameStringList(before?.scopes, after.scopes);

    if (
      before &&
      (prevRole !== nextRole ||
        prevActive !== nextActive ||
        prevStatus !== nextStatus ||
        prevScope !== nextScope ||
        permsChanged)
    ) {
      let action = "staff_permissions_updated";
      if (nextRole === "revoked" || nextStatus === "revoked") {
        action = "staff_access_revoked";
      } else if (!nextActive || nextStatus === "suspended") {
        action = "staff_access_suspended";
      } else if ((!prevActive || prevStatus === "suspended" || prevStatus === "revoked") && nextActive) {
        action = "staff_access_reactivated";
      }

      const actorEmail = String(after.updatedBy ?? after.assignedBy ?? "").trim().toLowerCase();
      const actorUid = String(after.updatedByUid ?? after.assignedByUid ?? "hub_staff_trigger").trim();
      const perms = Array.isArray(after.assignedPermissions) ? after.assignedPermissions : [];
      writeOperationalAuditLog({
        actorUid,
        actorEmail,
        action,
        targetCollection: "hub_staff",
        targetDocId: staffId,
        reason: `role=${prevRole}->${nextRole} status=${prevStatus}->${nextStatus} scope=${nextScope} perms=${perms.length}`,
      }).catch((err) => console.warn(`onHubStaffUpdated audit log failed for ${staffId}:`, err));
    }

    if (!_isHubStaffActive(after)) return;

    const existingSeq = String(after.sequentialId ?? "").trim();
    if (existingSeq.startsWith("SH")) return;

    try {
      await _assignSequentialId(staffId, "staff");
    } catch (err) {
      console.warn(`onHubStaffUpdated sequential ID assignment failed for ${staffId}:`, err);
    }
  }
);

interface ReviewCustomerData {
  userId: string;
  approved: boolean;
  rejectionReason?: string;
}

interface ReviewDriverData {
  driverId: string;
  approved: boolean;
  rejectionReason?: string;
}

import { isPlatformOwnerEmail } from "./hubBootstrap";

/**
 * Helper to enforce that the caller is authorized as a Hub Staff member or Administrator.
 * Checks custom claims (`admin`, `adminAuth`, `role` in SUPER_ADMIN/ADMIN)
 * or an active record in `hub_staff/{email}` collection.
 *
 * Accepts either:
 *  - `auth` object (`request.auth`)
 *  - `(callerUid, callerEmail, token)` tuple
 */
export async function assertHubStaffOrAdmin(
  callerUidOrAuth: string | { uid: string; token?: Record<string, any> } | undefined | null,
  callerEmail?: string,
  token?: Record<string, unknown>
): Promise<void> {
  if (!callerUidOrAuth) {
    throw new HttpsError(
      "permission-denied",
      "Only Hub staff or administrators can perform this action."
    );
  }

  let uid = "";
  let email = "";
  let tok: Record<string, unknown> = {};

  if (typeof callerUidOrAuth === "object") {
    uid = callerUidOrAuth.uid ?? "";
    email = String(callerUidOrAuth.token?.email ?? "").trim().toLowerCase();
    tok = (callerUidOrAuth.token ?? {}) as Record<string, unknown>;
  } else {
    uid = callerUidOrAuth;
    email = String(callerEmail ?? "").trim().toLowerCase();
    tok = token ?? {};
  }

  if (!uid) {
    throw new HttpsError(
      "permission-denied",
      "Only Hub staff or administrators can perform this action."
    );
  }

  const firebaseInfo = (tok.firebase ?? {}) as Record<string, any>;
  const isGoogleProvider = firebaseInfo.sign_in_provider === "google.com";
  const emailVerified = tok.email_verified === true || isGoogleProvider;
  if (
    emailVerified &&
    (isPlatformOwnerEmail(email) ||
      (process.env.OWNER_EMAIL && email === process.env.OWNER_EMAIL.trim().toLowerCase()))
  ) {
    return;
  }
  const role = String(tok.role ?? tok.adminRole ?? "").toUpperCase();
  const isSuperOrAdmin =
    tok.admin === true ||
    tok.adminAuth === true ||
    role === "SUPER_ADMIN" ||
    role === "ROLE_SUPER_ADMIN" ||
    role === "SUPER" ||
    role === "ADMIN";

  if (isSuperOrAdmin) {
    return;
  }

  if (email && emailVerified) {
    try {
      const snap = await db().collection("hub_staff").doc(email).get();
      const staffData = snap.exists ? snap.data() : undefined;
      const staffStatus = String(staffData?.status ?? "active").toLowerCase().trim();
      if (
        snap.exists &&
        staffData?.active === true &&
        staffStatus !== "revoked" &&
        staffStatus !== "suspended" &&
        staffStatus !== "inactive"
      ) {
        return;
      }
    } catch (e) {
      console.error(`assertHubStaffOrAdmin: hub_staff lookup failed for ${email}:`, e);
    }
  }

  throw new HttpsError(
    "permission-denied",
    "Only Hub staff or administrators can perform this action."
  );
}

/**
 * Callable: reviewCustomerVerification
 *
 * Hub admins call this to approve or reject customer KYC verification.
 * Approving sets verificationStatus = 'verified' and custom claim isVerified = true.
 * Rejecting stores a structured rejection reason and sends an FCM push notification.
 */
export const reviewCustomerVerification = guardedOnCall<ReviewCustomerData>(
  async (request) => {
    if (!request.auth) {
      throw new HttpsError("unauthenticated", "Authentication required.");
    }

    const callerUid = request.auth.uid;
    const callerEmail = (request.auth.token?.email ?? "").trim().toLowerCase();
    const token = request.auth.token ?? {};

    await assertHubStaffOrAdmin(callerUid, callerEmail, token);

    const { userId, approved, rejectionReason } = request.data ?? {};
    if (!userId) {
      throw new HttpsError("invalid-argument", "userId is required.");
    }

    if (userId === callerUid) {
      throw new HttpsError(
        "permission-denied",
        "Self-Verification Lock: Users cannot review or approve their own verification status."
      );
    }

    const userRef = db().collection("users").doc(userId);
    const userSnap = await userRef.get();
    if (!userSnap.exists) {
      throw new HttpsError("not-found", "User document not found.");
    }

    const userData = userSnap.data() ?? {};
    if (approved && userData.createdByAdminId && userData.createdByAdminId === request.auth.uid) {
      throw new HttpsError(
        "failed-precondition",
        "Self-Verification Lock: Admin who created this account cannot self-approve verification."
      );
    }

    const reviewerEmail = String(request.auth.token.email ?? "").trim();

    if (approved) {
      const pendingPhoto = String(userData.pendingPhotoUrl || "").trim();
      const kycSelfie = String(
        (userData.kycData as Record<string, unknown> | undefined)?.selfieUrl ?? ""
      ).trim();
      const hasPhoto =
        pendingPhoto.length > 0 ||
        String(userData.photoUrl || "").trim().length > 0 ||
        kycSelfie.length > 0;
      const approvePayload: Record<string, any> = {
        customerVerificationStatus: "verified",
        verificationStatus: "approved",
        isPendingReview: false,
        isProfileVerified: true,
        isVerifiedCustomer: true,
        complianceBlocked: false,
        complianceBlockedReason: "",
        rejectionReason: "",
        kycRejectionReason: "",
        reviewedAt: admin.firestore.FieldValue.serverTimestamp(),
        reviewedBy: reviewerEmail || request.auth.uid,
        verificationReviewedAt: admin.firestore.FieldValue.serverTimestamp(),
      };
      if (hasPhoto) {
        approvePayload.lastPhotoApprovedAt =
          admin.firestore.FieldValue.serverTimestamp();
        approvePayload.photoVerificationStatus = "approved";
        approvePayload.isPendingPhotoReview = false;
        approvePayload.photoRejectionReason = "";
      }
      if (pendingPhoto) {
        approvePayload.photoUrl = pendingPhoto;
        approvePayload.pendingPhotoUrl = admin.firestore.FieldValue.delete();
      }
      await userRef.set(approvePayload, { merge: true });
      if (pendingPhoto) {
        await Promise.allSettled([
          userRef
            .collection("public")
            .doc("profile")
            .set(
              {
                photoUrl: pendingPhoto,
                updatedAt: admin.firestore.FieldValue.serverTimestamp(),
              },
              { merge: true }
            ),
          admin.auth().updateUser(userId, { photoURL: pendingPhoto }),
        ]);
      }

      await writeOperationalAuditLog({
        actorUid: request.auth.uid,
        actorEmail: reviewerEmail,
        action: "customer_verified",
        targetCollection: "users",
        targetDocId: userId,
        reason: "Customer KYC approved",
      });

      // Set custom claim isVerified = true
      try {
        const userRecord = await admin.auth().getUser(userId);
        await admin.auth().setCustomUserClaims(userId, {
          ...(userRecord.customClaims || {}),
          isVerified: true,
        });
      } catch (err) {
        console.warn(`Failed to set isVerified custom claim on ${userId}:`, err);
      }

      // Send FCM Push Notification
      try {
        await admin.messaging().send({
          topic: `user_${userId}`,
          notification: {
            title: "Account Verified ✅",
            body: "Your account verification has been approved.",
          },
          data: {
            type: "kyc_approved",
            userId,
          },
        });
      } catch (err) {
        console.warn(`FCM send failed for ${userId}:`, err);
      }

      // Assign official sequential Member ID (SC...) now that the user is verified.
      // Wrapped in try/catch — an ID assignment failure must never
      // roll back a successfully-completed verification approval.
      try {
        await _assignSequentialId(userId, "customer");
      } catch (err) {
        console.warn(`Sequential ID assignment failed for user ${userId}:`, err);
      }

      return { success: true, status: "verified" };
    } else {
      const reason =
        rejectionReason?.trim() || "Documents could not be verified";
      await userRef.set(
        {
          customerVerificationStatus: "rejected",
          verificationStatus: "rejected",
          isPendingReview: false,
          isProfileVerified: false,
          isVerifiedCustomer: false,
          rejectionReason: reason,
          kycRejectionReason: reason,
          reviewedAt: admin.firestore.FieldValue.serverTimestamp(),
          reviewedBy: reviewerEmail || request.auth.uid,
          verificationReviewedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );

      await writeOperationalAuditLog({
        actorUid: request.auth.uid,
        actorEmail: reviewerEmail,
        action: "customer_rejected",
        targetCollection: "users",
        targetDocId: userId,
        reason,
      });

      // Set custom claim isVerified = false
      try {
        const userRecord = await admin.auth().getUser(userId);
        await admin.auth().setCustomUserClaims(userId, {
          ...(userRecord.customClaims || {}),
          isVerified: false,
        });
      } catch (err) {
        console.warn(`Failed to update custom claims on ${userId}:`, err);
      }

      // Send FCM Push Notification with rejection reason (body is generic,
      // reason is available in-app via kycRejectionReason field)
      try {
        await admin.messaging().send({
          topic: `user_${userId}`,
          notification: {
            title: "Verification Update ⚠️",
            body: "Verification update required. Please check your profile for details.",
          },
          data: {
            type: "kyc_rejected",
            userId,
            reason,
          },
        });
      } catch (err) {
        console.warn(`FCM send failed for ${userId}:`, err);
      }

      return { success: true, status: "rejected", reason };
    }
  }
);

/**
 * Callable: reviewDriverVerification
 *
 * Hub admins call this to approve or reject driver profile onboarding documents.
 */
export const reviewDriverVerification = guardedOnCall<ReviewDriverData>(
  async (request) => {
    if (!request.auth) {
      throw new HttpsError("unauthenticated", "Authentication required.");
    }

    const callerUid = request.auth.uid;
    const callerEmail = (request.auth.token?.email ?? "").trim().toLowerCase();
    const token = request.auth.token ?? {};

    await assertHubStaffOrAdmin(callerUid, callerEmail, token);

    const { driverId, approved, rejectionReason } = request.data ?? {};
    if (!driverId) {
      throw new HttpsError("invalid-argument", "driverId is required.");
    }

    if (driverId === callerUid) {
      throw new HttpsError(
        "permission-denied",
        "Self-Verification Lock: Drivers cannot review or approve their own verification status."
      );
    }

    const driverRef = db().collection("drivers").doc(driverId);
    const driverSnap = await driverRef.get();
    if (!driverSnap.exists) {
      throw new HttpsError("not-found", "Driver document not found.");
    }

    const driverData = driverSnap.data() ?? {};
    if (approved && driverData.createdByAdminId && driverData.createdByAdminId === request.auth.uid) {
      throw new HttpsError(
        "failed-precondition",
        "Self-Verification Lock: Admin who created this driver account cannot self-approve verification."
      );
    }

    const pendingPhoto = String(driverData.pendingPhotoUrl || "").trim();
    const isPhotoResubmission =
      driverData.isPendingPhotoReview === true ||
      driverData.photoVerificationStatus === "pending_review" ||
      pendingPhoto.length > 0;

    const reviewerEmail = String(request.auth.token.email ?? "").trim();

    if (approved) {
      const isVehicleVerified = driverData.isVehicleVerified === true;
      const hasExistingPhoto =
        String(driverData.photoUrl || driverData.selfieUrl || "").trim().length > 0;
      const isFullKycPending =
        driverData.verificationStatus === "pending_review" ||
        driverData.verificationStatus === "pending" ||
        driverData.verificationStatus === "pending_human_review" ||
        driverData.verificationStatus === "human_review_pending" ||
        driverData.verificationStatus === "under_review_grace" ||
        driverData.verificationStatus === "unverified_grace" ||
        driverData.verificationStatus === "rejected_awaiting_approval" ||
        driverData.isPendingReview === true;
      const updatePayload: Record<string, any> =
        isPhotoResubmission && !isFullKycPending && driverData.isProfileVerified !== true
          ? {
              photoUrl: pendingPhoto,
              selfieUrl: pendingPhoto,
              pendingPhotoUrl: admin.firestore.FieldValue.delete(),
              isPendingPhotoReview: false,
              photoVerificationStatus: "approved",
              photoRejectionReason: "",
              lastPhotoApprovedAt: admin.firestore.FieldValue.serverTimestamp(),
              updatedAt: admin.firestore.FieldValue.serverTimestamp(),
            }
          : {
              verificationStatus: "verified",
              profileStatus: "approved",
              isPendingReview: false,
              isProfileVerified: true,
              ...(driverData.readinessCompleted === undefined
                ? { readinessCompleted: false }
                : {}),
              canGoOnline: isVehicleVerified || driverData.roadsideOnboardingCompleted === true,
              isActive: true,
              complianceBlocked: false,
              complianceBlockedReason: "",
              rejectionReason: "",
              profileRejectionReason: "",
              aiEscalationReason: "",
              aiVerificationFlags: [],
              aiDetectedIssues: [],
              initialGraceExpiresAt: null,
              reviewGraceExpiresAt: null,
              reviewedAt: admin.firestore.FieldValue.serverTimestamp(),
              reviewedBy: reviewerEmail || request.auth.uid,
              profileApprovedAt: admin.firestore.FieldValue.serverTimestamp(),
              ...(hasExistingPhoto || pendingPhoto
                ? {
                    lastPhotoApprovedAt:
                      admin.firestore.FieldValue.serverTimestamp(),
                    photoVerificationStatus: "approved",
                    isPendingPhotoReview: false,
                    photoRejectionReason: "",
                  }
                : {}),
              ...(isPhotoResubmission && pendingPhoto
                ? {
                    photoUrl: pendingPhoto,
                    selfieUrl: pendingPhoto,
                    pendingPhotoUrl: admin.firestore.FieldValue.delete(),
                  }
                : {}),
            };

      await driverRef.set(updatePayload, { merge: true });

      await writeOperationalAuditLog({
        actorUid: request.auth.uid,
        actorEmail: reviewerEmail,
        action: isPhotoResubmission ? "driver_photo_approved" : "driver_verified",
        targetCollection: "drivers",
        targetDocId: driverId,
        reason: isPhotoResubmission
          ? "Resubmitted driver profile photo approved"
          : "Driver profile verification approved",
      });

      if (isPhotoResubmission && pendingPhoto) {
        try {
          await db().collection("users").doc(driverId).set(
            { photoUrl: pendingPhoto },
            { merge: true }
          );
          await admin.auth().updateUser(driverId, { photoURL: pendingPhoto });
        } catch (err) {
          console.warn(`Failed to mirror photo update for driver ${driverId}:`, err);
        }
      }

      // Also set custom claim isVerified = true on the Auth user
      try {
        const userRecord = await admin.auth().getUser(driverId);
        await admin.auth().setCustomUserClaims(driverId, {
          ...(userRecord.customClaims || {}),
          isVerified: true,
        });
      } catch (err) {
        console.warn(`Failed to set isVerified custom claim on driver ${driverId}:`, err);
      }

      // Send FCM notification
      try {
        await admin.messaging().send({
          topic: `driver_${driverId}`,
          notification: {
            title: isPhotoResubmission ? "Profile Photo Approved ✅" : "Account Verified ✅",
            body: isPhotoResubmission
              ? "Your resubmitted profile photo has been approved."
              : "Your account verification has been approved.",
          },
          data: {
            type: isPhotoResubmission ? "driver_photo_approved" : "driver_approved",
            driverId,
          },
        });
      } catch (err) {
        console.warn(`FCM send failed for driver ${driverId}:`, err);
      }

      // Assign official sequential Driver ID (SD...) now that the driver is verified.
      try {
        await _assignSequentialId(driverId, "driver");
      } catch (err) {
        console.warn(`Sequential ID assignment failed for driver ${driverId}:`, err);
      }

      return { success: true, status: "approved" };
    } else {
      const reason =
        rejectionReason?.trim() || "Driver documents could not be verified";

      const isFullKycPendingReject =
        driverData.verificationStatus === "pending_review" ||
        driverData.verificationStatus === "pending" ||
        driverData.verificationStatus === "pending_human_review" ||
        driverData.verificationStatus === "human_review_pending" ||
        driverData.verificationStatus === "under_review_grace" ||
        driverData.verificationStatus === "unverified_grace" ||
        driverData.isPendingReview === true;

      if (isPhotoResubmission && (driverData.isProfileVerified === true || !isFullKycPendingReject)) {
        // Photo-only update rejected, preserving overall profile verification state.
        await driverRef.set(
          {
            isPendingPhotoReview: false,
            photoVerificationStatus: "rejected",
            photoRejectionReason: reason,
            pendingPhotoUrl: admin.firestore.FieldValue.delete(),
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          },
          { merge: true }
        );

        try {
          await admin.messaging().send({
            topic: `driver_${driverId}`,
            notification: {
              title: "Profile Photo Update ⚠️",
              body: "Your profile photo update was not approved. Check your profile for details.",
            },
            data: {
              type: "driver_photo_rejected",
              driverId,
              reason,
            },
          });
        } catch (err) {
          console.warn(`FCM send failed for driver ${driverId}:`, err);
        }

        return { success: true, status: "photo_rejected", reason };
      }

      // CRITICAL: On human Hub rejection, immediately revoke active grace windows
      // and move to `rejected_awaiting_approval`, while NEVER resetting `reviewGraceGranted`.
      await driverRef.set(
        {
          verificationStatus: "rejected_awaiting_approval",
          profileStatus: "rejected",
          isPendingReview: false,
          isProfileVerified: false,
          initialGraceExpiresAt: null,
          reviewGraceExpiresAt: null,
          documentGraceExpiresAt: null,
          rejectionReason: reason,
          profileRejectionReason: reason,
          reviewedAt: admin.firestore.FieldValue.serverTimestamp(),
          reviewedBy: reviewerEmail || request.auth.uid,
          rejectedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );

      await writeOperationalAuditLog({
        actorUid: request.auth.uid,
        actorEmail: reviewerEmail,
        action: "driver_rejected",
        targetCollection: "drivers",
        targetDocId: driverId,
        reason,
      });

      try {
        const userRecord = await admin.auth().getUser(driverId);
        await admin.auth().setCustomUserClaims(driverId, {
          ...(userRecord.customClaims || {}),
          isVerified: false,
        });
      } catch (err) {
        console.warn(`Failed to update custom claims on driver ${driverId}:`, err);
      }

      // Send FCM notification (body is generic; reason stored in profileRejectionReason)
      try {
        await admin.messaging().send({
          topic: `driver_${driverId}`,
          notification: {
            title: "Verification Update ⚠️",
            body: "Verification update required. Please check your profile for details.",
          },
          data: {
            type: "driver_rejected",
            driverId,
            reason,
          },
        });
      } catch (err) {
        console.warn(`FCM send failed for driver ${driverId}:`, err);
      }

      return { success: true, status: "rejected", reason };
    }
  }
);

/**
 * Trigger: onUserVerificationUpdated
 *
 * Catches direct Firestore updates from sese_hub or console on users/{userId}.
 * Synchronizes custom claims and sends FCM push notification if status changed.
 */
export const onUserVerificationUpdated = onDocumentUpdated(
  "users/{userId}",
  async (event) => {
    const before = event.data?.before.data();
    const after = event.data?.after.data();
    if (!before || !after) return;

    const beforeStatus =
      before.customerVerificationStatus || before.verificationStatus;
    const afterStatus =
      after.customerVerificationStatus || after.verificationStatus;

    if (beforeStatus === afterStatus) return;

    const userId = event.params.userId;

    if (afterStatus === "verified") {
      try {
        const userRecord = await admin.auth().getUser(userId);
        if (!userRecord.customClaims?.isVerified) {
          await admin.auth().setCustomUserClaims(userId, {
            ...(userRecord.customClaims || {}),
            isVerified: true,
          });
        }
      } catch (err) {
        console.warn(`Trigger failed setting claim on ${userId}:`, err);
      }
      // Approval announcement: account verification completed.
      try {
        await admin.messaging().send({
          topic: `user_${userId}`,
          notification: {
            title: "Account Verified ✅",
            body: "Your account verification has been approved.",
          },
          android: {
            priority: "high",
            notification: { sound: "sese_alert_chime" },
          },
          apns: { payload: { aps: { sound: "default" } } },
          data: {
            type: "kyc_approved",
            userId,
          },
        });
      } catch (err) {
        console.warn(`Trigger FCM failed for ${userId}:`, err);
      }
      // Idempotent sequential Member ID assignment — handles admin console edits
      // that bypass the reviewCustomerVerification callable.
      try {
        await _assignSequentialId(userId, "customer");
      } catch (err) {
        console.warn(`Trigger sequential ID assignment failed for ${userId}:`, err);
      }
    } else if (afterStatus === "rejected") {
      const reason = after.kycRejectionReason || "Verification not approved";
      try {
        await admin.messaging().send({
          topic: `user_${userId}`,
          notification: {
            title: "Verification Update ⚠️",
            body: "Verification update required. Please check your profile for details.",
          },
          data: {
            type: "kyc_rejected",
            userId,
            reason,
          },
        });
      } catch (err) {
        console.warn(`Trigger FCM failed for ${userId}:`, err);
      }
    }
  }
);

/**
 * Trigger: onDriverVerificationUpdated
 *
 * Catches direct Firestore updates on drivers/{driverId}.
 */
export const onDriverVerificationUpdated = onDocumentUpdated(
  "drivers/{driverId}",
  async (event) => {
    const before = event.data?.before.data();
    const after = event.data?.after.data();
    if (!before || !after) return;

    const beforeStatus = before.verificationStatus;
    const afterStatus = after.verificationStatus;

    if (beforeStatus === afterStatus) return;

    const driverId = event.params.driverId;

    if (afterStatus === "approved" || afterStatus === "verified") {
      try {
        const userRecord = await admin.auth().getUser(driverId);
        if (!userRecord.customClaims?.isVerified) {
          await admin.auth().setCustomUserClaims(driverId, {
            ...(userRecord.customClaims || {}),
            isVerified: true,
          });
        }
      } catch (err) {
        console.warn(`Trigger failed setting claim on driver ${driverId}:`, err);
      }
      // Approval announcement: driver account verification completed.
      try {
        await admin.messaging().send({
          topic: `driver_${driverId}`,
          notification: {
            title: "Account Verified ✅",
            body: "Your driver verification has been approved.",
          },
          android: {
            priority: "high",
            notification: { sound: "sese_alert_chime" },
          },
          apns: { payload: { aps: { sound: "default" } } },
          data: {
            type: "driver_approved",
            driverId,
          },
        });
      } catch (err) {
        console.warn(`Trigger FCM failed for driver ${driverId}:`, err);
      }
      // Idempotent sequential Driver ID assignment — handles admin console edits
      // that bypass the reviewDriverVerification callable.
      try {
        await _assignSequentialId(driverId, "driver");
      } catch (err) {
        console.warn(`Trigger sequential ID assignment failed for driver ${driverId}:`, err);
      }
    } else if (afterStatus === "rejected") {
      const reason = after.profileRejectionReason || "Profile not approved";
      try {
        await admin.messaging().send({
          topic: `driver_${driverId}`,
          notification: {
            title: "Verification Update ⚠️",
            body: "Verification update required. Please check your profile for details.",
          },
          data: {
            type: "driver_rejected",
            driverId,
            reason,
          },
        });
      } catch (err) {
        console.warn(`Trigger FCM failed for driver ${driverId}:`, err);
      }
    }
  }
);

/**
 * Trigger: onDriverVehicleVerified
 *
 * Catches hub fleet-desk transitions on
 * `drivers/{driverId}/vehicles/{vehicleId}` and announces the outcome to
 * the driver (high-priority audible push). Approval unblocks online
 * dispatch for that vehicle.
 */
export const onDriverVehicleVerified = onDocumentUpdated(
  "drivers/{driverId}/vehicles/{vehicleId}",
  async (event) => {
    const before = event.data?.before.data();
    const after = event.data?.after.data();
    if (!before || !after) return;
    const beforeStatus = String(
      before.verificationStatus ?? before.status ?? ""
    ).toUpperCase();
    const afterStatus = String(
      after.verificationStatus ?? after.status ?? ""
    ).toUpperCase();
    if (beforeStatus === afterStatus) return;

    const driverId = event.params.driverId;
    const vehicleId = event.params.vehicleId;
    const label = [after.make, after.model, after.year]
      .filter(Boolean)
      .join(" ")
      .trim();
    const title =
      afterStatus === "APPROVED" || afterStatus === "VERIFIED"
        ? "Vehicle Verified ✅"
        : afterStatus === "REJECTED"
          ? "Vehicle Update ⚠️"
          : "Vehicle Update";
    const body =
      afterStatus === "APPROVED" || afterStatus === "VERIFIED"
        ? `${label || "Your vehicle"} is verified — you can go online with it.`
        : afterStatus === "REJECTED"
          ? `${label || "Your vehicle"} needs attention: ${after.rejectionReason || "check documents and resubmit."}`
          : `Vehicle status changed to ${afterStatus}.`;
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
          type: "vehicle_verification",
          driverId,
          vehicleId,
          status: afterStatus,
        },
      });
    } catch (err) {
      console.warn(`Vehicle FCM failed for driver ${driverId}:`, err);
    }
  }
);

export interface ReviewCustomerPhotoData {
  customerId: string;
  approved: boolean;
  rejectionReason?: string;
}

/**
 * Callable: hubReviewCustomerPhoto
 * Approves or rejects a customer's `pendingPhotoUrl` update (triggered anytime
 * a user adds a missing profile photo or changes their existing one).
 * On approval, activates `photoUrl`, starts the 6-month (180-day) lock via
 * `lastPhotoApprovedAt`, and syncs public/driver/Auth profile photos.
 */
export const hubReviewCustomerPhoto = hubAdminOnCall<ReviewCustomerPhotoData>(
  async (request) => {
    if (!request.auth) {
      throw new HttpsError("unauthenticated", "Authentication required.");
    }

    const callerUid = request.auth.uid;
    const callerEmail = String(request.auth.token?.email ?? "")
      .trim()
      .toLowerCase();
    await assertHubStaffOrAdmin(callerUid, callerEmail, request.auth.token ?? {});

    const data = request.data ?? ({} as ReviewCustomerPhotoData);
    const customerId = String(data.customerId ?? "").trim();
    if (!customerId) {
      throw new HttpsError("invalid-argument", "customerId is required.");
    }
    if (customerId === callerUid) {
      throw new HttpsError(
        "permission-denied",
        "Self-Verification Lock: Staff cannot approve their own profile photo."
      );
    }

    const approved = data.approved === true;
    const userRef = db().collection("users").doc(customerId);
    const driverRef = db().collection("drivers").doc(customerId);

    const [userSnap, driverSnap] = await Promise.all([
      userRef.get(),
      driverRef.get(),
    ]);
    if (!userSnap.exists) {
      throw new HttpsError("not-found", "Customer document not found.");
    }

    const userData = userSnap.data() ?? {};
    const pendingPhoto = String(userData.pendingPhotoUrl ?? "").trim();
    const reviewerEmail = String(request.auth.token?.email ?? "").trim();
    const now = admin.firestore.FieldValue.serverTimestamp();

    if (approved) {
      if (!pendingPhoto) {
        throw new HttpsError(
          "failed-precondition",
          "No pending profile photo found to approve."
        );
      }

      const batch = db().batch();
      batch.set(
        userRef,
        {
          photoUrl: pendingPhoto,
          pendingPhotoUrl: admin.firestore.FieldValue.delete(),
          isPendingPhotoReview: false,
          photoVerificationStatus: "approved",
          photoRejectionReason: "",
          lastPhotoApprovedAt: now,
          updatedAt: now,
        },
        { merge: true }
      );
      batch.set(
        userRef.collection("public").doc("profile"),
        {
          photoUrl: pendingPhoto,
          updatedAt: now,
        },
        { merge: true }
      );
      if (driverSnap.exists) {
        batch.set(
          driverRef,
          {
            photoUrl: pendingPhoto,
            lastPhotoApprovedAt: now,
            photoVerificationStatus: "approved",
            isPendingPhotoReview: false,
            updatedAt: now,
          },
          { merge: true }
        );
      }
      await batch.commit();

      await admin
        .auth()
        .updateUser(customerId, { photoURL: pendingPhoto })
        .catch(() => {});

      await writeOperationalAuditLog({
        actorUid: callerUid,
        actorEmail: reviewerEmail,
        action: "customer_photo_approved",
        targetCollection: "users",
        targetDocId: customerId,
        reason: "Customer profile photo approved (6-month lock started)",
      });

      await userRef.collection("notifications").add({
        title: "Profile Photo Approved ✅",
        body: "Your profile photo has been approved by SeseHub.",
        type: "customer_photo_approved",
        isRead: false,
        createdAt: now,
      });

      await admin
        .messaging()
        .send({
          topic: `user_${customerId}`,
          notification: {
            title: "Profile Photo Approved ✅",
            body: "Your profile photo has been approved.",
          },
          data: {
            type: "customer_photo_approved",
            userId: customerId,
          },
        })
        .catch(() => {});

      return { success: true, status: "photo_approved" };
    }

    const reason =
      String(data.rejectionReason ?? "").trim() ||
      "Profile photo does not meet guidelines. Please upload a clear selfie.";

    await userRef.set(
      {
        pendingPhotoUrl: admin.firestore.FieldValue.delete(),
        isPendingPhotoReview: false,
        photoVerificationStatus: "rejected",
        photoRejectionReason: reason,
        updatedAt: now,
      },
      { merge: true }
    );

    await writeOperationalAuditLog({
      actorUid: callerUid,
      actorEmail: reviewerEmail,
      action: "customer_photo_rejected",
      targetCollection: "users",
      targetDocId: customerId,
      reason,
    });

    await userRef.collection("notifications").add({
      title: "Profile Photo Not Approved ⚠️",
      body: reason,
      type: "customer_photo_rejected",
      isRead: false,
      createdAt: now,
    });

    await admin
      .messaging()
      .send({
        topic: `user_${customerId}`,
        notification: {
          title: "Profile Photo Update ⚠️",
          body: "Your profile photo could not be approved. Check your profile for details.",
        },
        data: {
          type: "customer_photo_rejected",
          userId: customerId,
          reason,
        },
      })
      .catch(() => {});

    return { success: true, status: "photo_rejected", reason };
  }
);
