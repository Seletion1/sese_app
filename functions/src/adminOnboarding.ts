import * as crypto from "node:crypto";
import * as admin from "firebase-admin";
import { HttpsError } from "firebase-functions/v2/https";
import { guardedOnCall } from "./accountGuard";
import {
  assertAndReserveIdentifiersTx,
  mapIdTypeToIdentifier,
  normalizeIdentifier,
  IdentifierEntry,
} from "./uniqueIdentifiers";
import { isPlatformOwnerEmail } from "./hubBootstrap";
import { sendEmailViaResend } from "./email";

function db() {
  return admin.firestore();
}

/**
 * Asserts that the caller is authenticated as a staff member or administrator
 * with authority to manage users (or holding Super/Admin status or user_onboarding scope).
 */
async function assertStaffWithManageUsersScope(
  auth: { uid: string; token: Record<string, unknown> } | undefined
): Promise<void> {
  if (!auth) {
    throw new HttpsError("unauthenticated", "Authentication required.");
  }

  const token = auth.token ?? {};
  const email = String(token.email ?? "").trim().toLowerCase();
  const firebaseInfo = (token.firebase ?? {}) as Record<string, any>;
  const isGoogleProvider = firebaseInfo.sign_in_provider === "google.com";
  const emailVerified = token.email_verified === true || isGoogleProvider;

  // Fast path 1: Verified primary owner email
  if (emailVerified && isPlatformOwnerEmail(email)) return;

  // Fast path 2: Custom claims indicating Super Admin / Admin
  const claimRole = String(token.role ?? token.adminRole ?? "").toUpperCase();
  const isSuperOrAdminClaim =
    token.admin === true ||
    token.adminAuth === true ||
    claimRole === "SUPER_ADMIN" ||
    claimRole === "ROLE_SUPER_ADMIN" ||
    claimRole === "SUPER" ||
    claimRole === "ADMIN";

  if (isSuperOrAdminClaim) return;

  // Database lookup in hub_staff/{email}
  if (email && emailVerified) {
    try {
      const snap = await db().collection("hub_staff").doc(email).get();
      if (snap.exists) {
        const data = snap.data();
        const staffStatus = String(data?.status ?? "active").toLowerCase().trim();
        if (
          data?.active === true &&
          staffStatus !== "revoked" &&
          staffStatus !== "suspended" &&
          staffStatus !== "inactive"
        ) {
          const staffRole = String(data?.role ?? "").toUpperCase();
          if (staffRole === "SUPER" || staffRole === "ADMIN" || staffRole === "SUPER_ADMIN") {
            return;
          }
          const perms: unknown = data?.assignedPermissions;
          const grants = Array.isArray(perms)
            ? perms.map((p) => String(p).toLowerCase())
            : [];
          if (
            grants.includes("manageusers") ||
            grants.includes("manage_users") ||
            grants.includes("user_onboarding") ||
            grants.includes("staff_manage")
          ) {
            return;
          }
        }
      }
    } catch (e) {
      console.error(`assertStaffWithManageUsersScope: hub_staff lookup failed for ${email}:`, e);
    }
  }

  throw new HttpsError(
    "permission-denied",
    "Only Hub staff members or administrators with user management scope can perform onboarding actions."
  );
}

// ── 1. lookupAccountForOnboarding ──────────────────────────────────────────

interface LookupData {
  identifier?: string; // Phone or Email
}

export const lookupAccountForOnboarding = guardedOnCall<LookupData>(async (request) => {
  await assertStaffWithManageUsersScope(request.auth as any);

  const identifier = String(request.data?.identifier ?? "").trim();
  if (!identifier) {
    throw new HttpsError("invalid-argument", "Phone number or email is required.");
  }

  const isEmail = identifier.includes("@");
  let userSnap: admin.firestore.QueryDocumentSnapshot | null = null;
  let authUser: admin.auth.UserRecord | null = null;

  if (isEmail) {
    const normEmail = normalizeIdentifier("email", identifier);
    const q = await db().collection("users").where("email", "==", normEmail).limit(1).get();
    if (!q.empty) {
      userSnap = q.docs[0];
    } else {
      // Fallback search with raw identifier
      const qRaw = await db().collection("users").where("email", "==", identifier.toLowerCase()).limit(1).get();
      if (!qRaw.empty) userSnap = qRaw.docs[0];
    }
  } else {
    const normPhoneStr = normalizeIdentifier("phone", identifier);
    const barePhone = normPhoneStr.replace("+", "");

    // Query across E.164, raw, and alternate phone fields
    const q1 = await db().collection("users").where("phoneNumber", "==", normPhoneStr).limit(1).get();
    if (!q1.empty) {
      userSnap = q1.docs[0];
    } else {
      const q2 = await db().collection("users").where("phoneNumberE164", "==", normPhoneStr).limit(1).get();
      if (!q2.empty) {
        userSnap = q2.docs[0];
      } else {
        const q3 = await db().collection("users").where("phone", "==", normPhoneStr).limit(1).get();
        if (!q3.empty) {
          userSnap = q3.docs[0];
        } else {
          const q4 = await db().collection("users").where("phoneNumber", "==", barePhone).limit(1).get();
          if (!q4.empty) userSnap = q4.docs[0];
        }
      }
    }
  }

  if (!userSnap) {
    // Check Auth directly as fallback for incomplete registrations
    try {
      if (isEmail) {
        const normEmail = normalizeIdentifier("email", identifier);
        authUser = await admin.auth().getUserByEmail(normEmail);
      } else {
        const normPhoneStr = normalizeIdentifier("phone", identifier);
        authUser = await admin.auth().getUserByPhoneNumber(normPhoneStr);
      }

      if (authUser) {
        const doc = await db().collection("users").doc(authUser.uid).get();
        if (doc.exists) {
          userSnap = doc as any;
        }
      }
    } catch (_) {}
  }

  if (!userSnap && !authUser) {
    return {
      exists: false,
      identifier,
      message: "No existing account found. Ready for new user registration.",
    };
  }

  const uid = userSnap ? userSnap.id : authUser!.uid;
  const userData = userSnap
    ? userSnap.data()
    : {
        uid: authUser!.uid,
        fullName: authUser!.displayName || "",
        email: authUser!.email || "",
        phoneNumber: authUser!.phoneNumber || "",
        role: (authUser!.customClaims?.role as string) || "customer",
        customerVerificationStatus: "pending",
      };

  const role = String(userData.role ?? "customer");

  let driverData: Record<string, unknown> | null = null;
  let vehicleCount = 0;

  if (role === "driver" || role === "both") {
    const dSnap = await db().collection("drivers").doc(uid).get();
    if (dSnap.exists) {
      driverData = dSnap.data()!;
    }
    const vSnap = await db().collection("drivers").doc(uid).collection("vehicles").get();
    vehicleCount = vSnap.size;
  }

  const missingSteps: string[] = [];
  if (!userData.fullName || (!userData.phoneNumber && !userData.email)) missingSteps.push("profile_details");
  if ((role === "driver" || role === "both") && vehicleCount === 0) missingSteps.push("vehicle_setup");
  if ((role === "driver" || role === "both") && !driverData?.isProfileVerified) missingSteps.push("verification_approval");

  return {
    exists: true,
    uid,
    role,
    customerVerificationStatus: String(userData.customerVerificationStatus ?? "pending"),
    driverVerificationStatus: driverData ? String(driverData.verificationStatus ?? "pending") : null,
    vehicleCount,
    missingSteps,
    userData: {
      uid,
      fullName: userData.fullName || authUser?.displayName || "",
      email: userData.email || authUser?.email || "",
      phoneNumber: userData.phoneNumber || authUser?.phoneNumber || "",
      role: userData.role || (authUser?.customClaims?.role as string) || "customer",
      createdByAdminId: userData.createdByAdminId ?? null,
    },
    driverData,
  };
});

// ── 2. sendOnboardingOtp & verifyOnboardingOtp ──────────────────────────────

interface SendOtpData {
  identifier: string;
}

export const sendOnboardingOtp = guardedOnCall<SendOtpData>(async (request) => {
  await assertStaffWithManageUsersScope(request.auth as any);

  const rawIdentifier = String(request.data?.identifier ?? "").trim();
  if (!rawIdentifier) {
    throw new HttpsError("invalid-argument", "Identifier is required.");
  }

  const isEmail = rawIdentifier.includes("@");
  const normalizedIdentifier = isEmail
    ? normalizeIdentifier("email", rawIdentifier)
    : normalizeIdentifier("phone", rawIdentifier);

  const otp = String(crypto.randomInt(100000, 1000000));
  const expiresAt = Date.now() + 10 * 60 * 1000; // 10 minutes

  await db().collection("onboarding_otps").doc(normalizedIdentifier).set({
    identifier: normalizedIdentifier,
    rawIdentifier,
    otp,
    verified: false,
    expiresAt,
    createdAt: admin.firestore.FieldValue.serverTimestamp(),
    createdByAdminId: request.auth!.uid,
  });

  // Never log plaintext OTPs in production Cloud Logging.
  if (process.env.FUNCTIONS_EMULATOR === "true") {
    console.log(`[sendOnboardingOtp][EMULATOR] OTP generated for ${normalizedIdentifier}`);
  }

  if (isEmail) {
    try {
      const htmlBody = `
        <div style="font-family: Arial, sans-serif; max-width: 500px; margin: 0 auto; padding: 24px; border: 1px solid #e0e0e0; border-radius: 12px; background-color: #ffffff;">
          <div style="text-align: center; margin-bottom: 20px;">
            <h2 style="color: #FFB800; margin: 0;">Seletion Tech</h2>
            <p style="color: #666666; font-size: 14px; margin-top: 4px;">Admin Onboarding Verification Code</p>
          </div>
          <p style="font-size: 15px; color: #333333;">Your 6-digit onboarding verification code is:</p>
          <div style="text-align: center; margin: 24px 0;">
            <span style="font-size: 32px; font-weight: bold; letter-spacing: 6px; color: #111111; background: #f8f9fa; padding: 12px 24px; border-radius: 8px; border: 1px dashed #FFB800; display: inline-block;">${otp}</span>
          </div>
          <p style="font-size: 13px; color: #777777;">This code is valid for <strong>10 minutes</strong>. Do not share this code with anyone.</p>
          <hr style="border: none; border-top: 1px solid #eeeeee; margin: 20px 0;" />
          <p style="font-size: 11px; color: #aaaaaa; text-align: center;">Sent by Seletion Tech &bull; noreply@sesetech.com</p>
        </div>
      `;

      await sendEmailViaResend({
        to: rawIdentifier,
        subject: `${otp} is your Sese Admin Onboarding verification code`,
        html: htmlBody,
        text: `Your Sese Admin Onboarding verification code is: ${otp}. Valid for 10 minutes.`,
      });
    } catch (emailErr) {
      console.error(`[sendOnboardingOtp] Resend email dispatch failed for ${rawIdentifier}:`, emailErr);
      if (process.env.NODE_ENV === "production" && !process.env.FUNCTIONS_EMULATOR) {
        throw new HttpsError(
          "internal",
          `Email dispatch failed: ${(emailErr as Error).message || emailErr}`
        );
      }
    }
  }

  const isEmulator = process.env.FUNCTIONS_EMULATOR === "true";

  return {
    success: true,
    identifier: normalizedIdentifier,
    devOtpHint: isEmulator ? otp : undefined,
    message: `OTP dispatched to ${rawIdentifier}.`,
  };
});

interface VerifyOtpData {
  identifier: string;
  otp: string;
}

export const verifyOnboardingOtp = guardedOnCall<VerifyOtpData>(async (request) => {
  await assertStaffWithManageUsersScope(request.auth as any);

  const rawIdentifier = String(request.data?.identifier ?? "").trim();
  const otp = String(request.data?.otp ?? "").trim();

  if (!rawIdentifier || !otp) {
    throw new HttpsError("invalid-argument", "Identifier and OTP are required.");
  }

  const isEmail = rawIdentifier.includes("@");
  const normalizedIdentifier = isEmail
    ? normalizeIdentifier("email", rawIdentifier)
    : normalizeIdentifier("phone", rawIdentifier);

  const docRef = db().collection("onboarding_otps").doc(normalizedIdentifier);
  const snap = await docRef.get();

  if (!snap.exists) {
    throw new HttpsError("not-found", "No OTP record found. Please request a new code.");
  }

  const data = snap.data()!;
  const now = Date.now();
  if (typeof data.lockedUntilMs === "number" && data.lockedUntilMs > now) {
    throw new HttpsError(
      "resource-exhausted",
      "Too many wrong OTP attempts. Request a new code later."
    );
  }
  if (data.expiresAt < now) {
    throw new HttpsError("deadline-exceeded", "OTP has expired. Please request a new code.");
  }

  const storedOtp = String(data.otp ?? "");
  const isMatch =
    storedOtp.length === otp.length &&
    crypto.timingSafeEqual(Buffer.from(storedOtp, "utf8"), Buffer.from(otp, "utf8"));

  if (!isMatch) {
    const fails = Number(data.failCount ?? 0) + 1;
    const lockedUntilMs = fails >= 5 ? now + 15 * 60 * 1000 : 0;
    await docRef.set({ failCount: fails, lockedUntilMs }, { merge: true });
    throw new HttpsError("invalid-argument", "Incorrect OTP code.");
  }

  await docRef.update({
    verified: true,
    verifiedAt: admin.firestore.FieldValue.serverTimestamp(),
  });

  return {
    success: true,
    verified: true,
    identifier: normalizedIdentifier,
    message: "OTP verified successfully.",
  };
});

// ── 3. adminRegisterUser ───────────────────────────────────────────────────

interface AdminRegisterUserData {
  role: "customer" | "driver";
  fullName: string;
  firstName?: string;
  lastName?: string;
  email?: string;
  phone: string;
  address?: string;
  dateOfBirth?: string;
  gender?: string;
  country?: string;
  stateOrRegion?: string;
  ninNumber?: string;
  idType?: string;
  idNumber?: string;
  idExpiryDate?: string;
  idFrontUrl?: string;
  idBackUrl?: string;
  proofOfAddressUrl?: string;
  occupation?: string;
  orgName?: string;
  orgAddress?: string;
  nextOfKin?: {
    name?: string;
    relationship?: string;
    phone?: string;
    address?: string;
  };
  driverDetails?: {
    licenseNumber?: string;
    licenseExpiry?: string;
  };
  vehicleDetails?: {
    category: string;
    make: string;
    model: string;
    year: number;
    licensePlate?: string;
    color: string;
    tier?: string;
    documents?: Record<string, string>;
    documentExpiries?: Record<string, string>;
  };
  documents?: {
    driverLicenseUrl?: string;
    vehicleInspectionUrl?: string;
    vehicleInsuranceUrl?: string;
    roadworthinessUrl?: string;
  };
  livePhotoUrl?: string;
}

export const adminRegisterUser = guardedOnCall<AdminRegisterUserData>(async (request) => {
  await assertStaffWithManageUsersScope(request.auth as any);

  const adminUid = request.auth!.uid;
  const data = request.data ?? {};

  const role = data.role === "driver" ? "driver" : "customer";
  const rawFirst = String(data.firstName ?? "").trim();
  const rawLast = String(data.lastName ?? "").trim();
  const rawFullName = String(data.fullName ?? "").trim();
  const fullName = rawFullName || `${rawFirst} ${rawLast}`.trim();
  const nameParts = fullName ? fullName.split(/\s+/) : [];
  const firstName = rawFirst || nameParts[0] || "";
  const lastName = rawLast || nameParts.slice(1).join(" ");
  const rawPhone = String(data.phone ?? "").trim();
  const rawEmail = data.email ? String(data.email).trim().toLowerCase() : undefined;

  if (!fullName) {
    throw new HttpsError("invalid-argument", "Full name is required.");
  }
  if (!rawPhone) {
    throw new HttpsError("invalid-argument", "Phone number is required.");
  }

  const normPhoneStr = normalizeIdentifier("phone", rawPhone);
  const normEmailStr = rawEmail ? normalizeIdentifier("email", rawEmail) : "";
  const resolvedIdType = String(
    data.idType ?? (data.ninNumber ? "NIN" : "")
  ).trim();
  const resolvedIdNumber = String(
    data.idNumber ?? data.ninNumber ?? ""
  ).trim();
  const govIdEntry = mapIdTypeToIdentifier(resolvedIdType, resolvedIdNumber);
  const normNinStr = data.ninNumber
    ? normalizeIdentifier("nin", data.ninNumber)
    : govIdEntry?.type === "nin"
      ? govIdEntry.value
      : "";
  const normPlateStr = data.vehicleDetails?.licensePlate
    ? normalizeIdentifier("plate_number", data.vehicleDetails.licensePlate)
    : "";

  // Verify OTP verification status unless in dev/emulator mode
  const isDev =
    process.env.FUNCTIONS_EMULATOR === "true" ||
    process.env.NODE_ENV !== "production";

  if (!isDev) {
    const phoneOtpSnap = await db().collection("onboarding_otps").doc(normPhoneStr).get();
    const emailOtpSnap = normEmailStr
      ? await db().collection("onboarding_otps").doc(normEmailStr).get()
      : null;

    const phoneVerified = phoneOtpSnap.exists && phoneOtpSnap.data()?.verified === true;
    const emailVerified =
      emailOtpSnap && emailOtpSnap.exists && emailOtpSnap.data()?.verified === true;

    if (!phoneVerified && !emailVerified) {
      throw new HttpsError(
        "failed-precondition",
        "Phone or email must be verified via OTP before registration can be finalized."
      );
    }
  }

  let authUser: admin.auth.UserRecord;

  try {
    authUser = await admin.auth().getUserByPhoneNumber(normPhoneStr);
  } catch (_) {
    if (normEmailStr) {
      try {
        authUser = await admin.auth().getUserByEmail(normEmailStr);
      } catch (_) {
        authUser = await admin.auth().createUser({
          phoneNumber: normPhoneStr,
          email: normEmailStr,
          displayName: fullName,
        });
      }
    } else {
      authUser = await admin.auth().createUser({
        phoneNumber: normPhoneStr,
        displayName: fullName,
      });
    }
  }

  const uid = authUser.uid;
  let vehicleId: string | null = null;
  if (role === "driver" && data.vehicleDetails) {
    vehicleId = db().collection("drivers").doc(uid).collection("vehicles").doc().id;
  }

  await db().runTransaction(async (tx) => {
    // 1. ALL READS: read user doc and uniqueness docs
    const userRef = db().collection("users").doc(uid);
    const userSnap = await tx.get(userRef);

    const oldIdentifiers: IdentifierEntry[] = [];
    if (userSnap.exists) {
      const old = userSnap.data() ?? {};
      if (old.phoneNumber) oldIdentifiers.push({ type: "phone", value: old.phoneNumber });
      if (old.email) oldIdentifiers.push({ type: "email", value: old.email });
      const oldKyc = (old.kycData && typeof old.kycData === "object"
        ? old.kycData
        : {}) as Record<string, unknown>;
      const oldGovId = mapIdTypeToIdentifier(
        (oldKyc.idType ?? old.idType) as string,
        (oldKyc.idNumber ?? old.idNumber) as string
      );
      if (oldGovId) oldIdentifiers.push(oldGovId);
      if (old.ninNumber && (!oldGovId || oldGovId.type !== "nin")) {
        oldIdentifiers.push({ type: "nin", value: old.ninNumber });
      }
    }

    const identifiers: IdentifierEntry[] = [
      { type: "phone", value: normPhoneStr },
    ];
    if (normEmailStr) {
      identifiers.push({ type: "email", value: normEmailStr });
    }
    if (govIdEntry) {
      identifiers.push(govIdEntry);
    }
    if (normNinStr && govIdEntry?.type !== "nin") {
      identifiers.push({ type: "nin", value: normNinStr });
    }
    if (normPlateStr && vehicleId) {
      identifiers.push({ type: "plate_number", value: normPlateStr, entityId: vehicleId });
    }

    // Atomic uniqueness verification & reservation
    await assertAndReserveIdentifiersTx({
      tx,
      ownerUid: uid,
      ownerCollection: "users",
      identifiers,
      oldIdentifiers,
    });

    const now = admin.firestore.FieldValue.serverTimestamp();
    const isLicenseId = resolvedIdType.toLowerCase().includes("license") ||
      resolvedIdType.toLowerCase().includes("licence");
    const effectiveLicenseNumber =
      String(data.driverDetails?.licenseNumber ?? "").trim() ||
      (isLicenseId ? resolvedIdNumber : "");
    const effectiveLicenseExpiry =
      String(data.driverDetails?.licenseExpiry ?? "").trim() ||
      (isLicenseId ? String(data.idExpiryDate ?? "").trim() : "");
    const hasCustomerKycSubmission =
      role === "customer" &&
      Boolean(
        resolvedIdNumber ||
        data.livePhotoUrl ||
        data.proofOfAddressUrl ||
        data.occupation
      );

    // 2. ALL WRITES: user doc, driver doc, vehicle doc
    tx.set(
      userRef,
      {
        uid,
        fullName,
        ...(firstName ? { firstName } : {}),
        ...(lastName ? { lastName } : {}),
        phoneNumber: normPhoneStr,
        phoneNumberE164: normPhoneStr,
        ...(normEmailStr ? { email: normEmailStr } : {}),
        role,
        customerVerificationStatus: hasCustomerKycSubmission ? "pending_review" : "pending",
        ...(hasCustomerKycSubmission ? { verificationStatus: "pending_review" } : {}),
        isVerifiedCustomer: false,
        address: data.address ?? "",
        ...(data.dateOfBirth ? { dateOfBirth: data.dateOfBirth } : {}),
        ...(data.gender ? { gender: data.gender } : {}),
        ...(data.country ? { country: data.country } : {}),
        ...(data.stateOrRegion ? { stateOrRegion: data.stateOrRegion } : {}),
        ...(resolvedIdType ? { idType: resolvedIdType } : {}),
        ...(resolvedIdNumber ? { idNumber: resolvedIdNumber } : {}),
        ...(data.idExpiryDate ? { idExpiryDate: data.idExpiryDate } : {}),
        ...(data.idFrontUrl ? { idFrontUrl: data.idFrontUrl } : {}),
        ...(data.idBackUrl ? { idBackUrl: data.idBackUrl } : {}),
        ...(data.livePhotoUrl ? { selfieUrl: data.livePhotoUrl, photoUrl: data.livePhotoUrl } : {}),
        ...(normNinStr ? { ninNumber: normNinStr } : {}),
        ...(hasCustomerKycSubmission
          ? {
              kycRejectionReason: "",
              kycData: {
                firstName,
                lastName,
                fullName,
                dateOfBirth: data.dateOfBirth ?? "",
                gender: data.gender ?? "",
                country: data.country ?? "",
                stateOrRegion: data.stateOrRegion ?? "",
                residentialAddress: data.address ?? "",
                proofOfAddressUrl: data.proofOfAddressUrl ?? "",
                occupation: data.occupation ?? "",
                orgName: data.orgName ?? "",
                orgAddress: data.orgAddress ?? "",
                idType: resolvedIdType,
                idNumber: resolvedIdNumber,
                idFrontUrl: data.idFrontUrl ?? "",
                idBackUrl: data.idBackUrl ?? "",
                selfieUrl: data.livePhotoUrl ?? "",
              },
              kycSubmittedAt: now,
            }
          : {}),
        createdByAdminId: adminUid,
        createdAt: userSnap.exists ? (userSnap.data()?.createdAt ?? now) : now,
        updatedAt: now,
      },
      { merge: true }
    );

    if (role === "driver") {
      const driverRef = db().collection("drivers").doc(uid);
      const dSnap = await tx.get(driverRef);
      const kin = data.nextOfKin;
      const kinPhoneNorm = kin?.phone ? normalizeIdentifier("phone", kin.phone) : "";

      tx.set(
        driverRef,
        {
          driverId: uid,
          fullName,
          ...(firstName ? { firstName } : {}),
          ...(lastName ? { lastName } : {}),
          phone: normPhoneStr,
          phoneNumber: normPhoneStr,
          phoneNumberE164: normPhoneStr,
          ...(normEmailStr ? { email: normEmailStr } : {}),
          ...(data.dateOfBirth ? { dateOfBirth: data.dateOfBirth } : {}),
          ...(data.gender ? { gender: data.gender } : {}),
          ...(data.country ? { country: data.country } : {}),
          ...(data.stateOrRegion ? { stateOrRegion: data.stateOrRegion } : {}),
          homeAddress: data.address ?? "",
          address: data.address ?? "",
          ...(resolvedIdType ? { idType: resolvedIdType } : {}),
          ...(resolvedIdNumber ? { idNumber: resolvedIdNumber } : {}),
          ...(data.idExpiryDate ? { idExpiryDate: data.idExpiryDate } : {}),
          ...(data.idFrontUrl ? { idFrontUrl: data.idFrontUrl } : {}),
          ...(data.idBackUrl ? { idBackUrl: data.idBackUrl } : {}),
          ...(kin && (kin.name || kinPhoneNorm)
            ? {
                emergencyContact: {
                  name: String(kin.name ?? "").trim(),
                  relationship: String(kin.relationship ?? "").trim(),
                  phone: kinPhoneNorm,
                  address: String(kin.address ?? "").trim(),
                },
              }
            : {}),
          licenseNumber: effectiveLicenseNumber,
          licenseExpiry: effectiveLicenseExpiry,
          verificationStatus: "pending_verification",
          profileStatus: "pending_verification",
          isProfileVerified: false,
          isPendingReview: true,
          vehicleStatus: data.vehicleDetails ? "pending_verification" : "unregistered",
          selfieUrl: data.livePhotoUrl ?? "",
          photoUrl: data.livePhotoUrl ?? "",
          createdByAdminId: adminUid,
          createdAt: dSnap.exists ? (dSnap.data()?.createdAt ?? now) : now,
          updatedAt: now,
        },
        { merge: true }
      );

      if (data.vehicleDetails && vehicleId) {
        const v = data.vehicleDetails;
        const vRef = db().collection("drivers").doc(uid).collection("vehicles").doc(vehicleId);
        const category = String(v.category ?? "car").toLowerCase();
        const vehicleDocs =
          v.documents && typeof v.documents === "object" && Object.keys(v.documents).length > 0
            ? v.documents
            : data.documents ?? {};
        const vehicleExpiries =
          v.documentExpiries && typeof v.documentExpiries === "object"
            ? v.documentExpiries
            : {};

        tx.set(vRef, {
          id: vehicleId,
          driverId: uid,
          category,
          make: v.make ?? "",
          model: v.model ?? "",
          year: v.year ?? new Date().getFullYear(),
          licensePlate: normPlateStr,
          color: v.color ?? "",
          tier: v.tier ?? null,
          verificationStatus: "PENDING",
          lifecycleStatus: "ACTIVE",
          isActiveSelected: true,
          documents: vehicleDocs,
          ...(Object.keys(vehicleExpiries).length > 0
            ? { documentExpiries: vehicleExpiries }
            : {}),
          createdByAdminId: adminUid,
          createdAt: now,
          updatedAt: now,
        });

        tx.set(
          driverRef,
          {
            activeVehicleId: vehicleId,
            activeVehicleCategory: category,
            activePlateNumber: normPlateStr,
            updatedAt: now,
          },
          { merge: true }
        );
      }
    }
  });

  // Set Auth Custom Claims
  try {
    await admin.auth().setCustomUserClaims(uid, {
      ...(authUser.customClaims || {}),
      role,
      isVerified: false,
    });
  } catch (e) {
    console.warn(`adminRegisterUser: setCustomUserClaims failed: ${e}`);
  }

  return {
    success: true,
    uid,
    role,
    vehicleId,
    message: `Account for ${fullName} (${role}) provisioned successfully by admin. Self-Verification Lock active — final approval requires independent admin review.`,
  };
});
