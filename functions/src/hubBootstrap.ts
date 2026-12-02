import * as admin from "firebase-admin";
import { HttpsError } from "firebase-functions/v2/https";
import { guardedOnCall } from "./accountGuard";
import { _assignSequentialId } from "./sequentialIds";

/** Primary platform owners with inherent super admin bootstrap authority. */
export const PRIMARY_OWNER_EMAILS = [
  "bamiduromichael2@gmail.com",
  "bamiduromichael1@gmail.com",
];

const envOwner = (process.env.OWNER_EMAIL ?? "").trim().toLowerCase();
if (envOwner && !PRIMARY_OWNER_EMAILS.includes(envOwner)) {
  PRIMARY_OWNER_EMAILS.push(envOwner);
}

/** Check if an email is a recognized primary owner email. */
export function isPlatformOwnerEmail(email?: string | null): boolean {
  if (!email) return false;
  const clean = email.trim().toLowerCase();
  return PRIMARY_OWNER_EMAILS.includes(clean);
}

/**
 * Callable function: Bootstraps the primary owner's account.
 * - Mints `SUPER_ADMIN` custom claims on Firebase Auth
 * - Persists or updates the owner's `hub_staff/{email}` record with all permissions
 * Restricted strictly to the primary owner email.
 */
export const bootstrapHubOwner = guardedOnCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Authentication required.");
  }

  const email = (request.auth.token.email ?? "").trim().toLowerCase();
  const isGoogleProvider = request.auth.token.firebase?.sign_in_provider === "google.com";
  const emailVerified = request.auth.token.email_verified === true || isGoogleProvider;

  if (!emailVerified || !isPlatformOwnerEmail(email)) {
    throw new HttpsError(
      "permission-denied",
      "Only the verified primary platform owner can trigger owner bootstrap."
    );
  }

  const uid = request.auth.uid;
  const db = admin.firestore();

  // One-time setup guard: if hub_staff/{email} record is already active with role 'Super'
  // AND user claims are already SUPER_ADMIN, reject re-triggering unless
  // ALLOW_REBOOTSTRAP===true or valid BOOTSTRAP_SECRET is provided.
  try {
    const existingStaff = await db.collection("hub_staff").doc(email).get();
    if (existingStaff.exists && existingStaff.data()?.active === true && existingStaff.data()?.role === "Super") {
      const userRecord = await admin.auth().getUser(uid).catch(() => null);
      const claims = userRecord?.customClaims || {};
      if (claims.role === "SUPER_ADMIN" && claims.admin === true) {
        const providedSecret = String(request.data?.bootstrapSecret ?? "").trim();
        const expectedSecret = String(process.env.BOOTSTRAP_SECRET ?? "").trim();
        const allowRebootstrap = process.env.ALLOW_REBOOTSTRAP === "true";

        if (!allowRebootstrap && (!expectedSecret || providedSecret !== expectedSecret)) {
          throw new HttpsError(
            "already-exists",
            "Platform Owner account is already bootstrapped and active. Re-triggering is locked."
          );
        }
      }
    }
  } catch (err) {
    if (err instanceof HttpsError) throw err;
    console.warn(`bootstrapHubOwner: setup guard check warning: ${err}`);
  }

  // 1. Set custom claims on Firebase Auth token & update emailVerified
  try {
    try {
      await admin.auth().updateUser(uid, { emailVerified: true });
    } catch (err) {
      console.warn(`bootstrapHubOwner: updateUser emailVerified warning for ${uid}: ${err}`);
    }
    const userRecord = await admin.auth().getUser(uid);
    await admin.auth().setCustomUserClaims(uid, {
      ...(userRecord?.customClaims || {}),
      role: "SUPER_ADMIN",
      admin: true,
      adminAuth: true,
      broadcast: true,
      isVerified: true,
    });
  } catch (e) {
    console.warn(`bootstrapHubOwner: setCustomUserClaims failed for ${uid}: ${e}`);
  }

  // 2. Ensure hub_staff document exists with full permissions
  const allPermissions = [
    "active_rides",
    "fleet_verify",
    "user_onboarding",
    "dynamic_config",
    "support_chat",
    "broadcast_notifications",
    "staff_manage",
    "edit_fares",
    "suspend_users",
    "document_review",
  ];

  await db.collection("hub_staff").doc(email).set(
    {
      email,
      role: "Super",
      assignedPermissions: allPermissions,
      countryScope: "global",
      assignedBy: email,
      active: true,
      status: "active",
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    },
    { merge: true }
  );

  let sequentialId = "";
  try {
    sequentialId = await _assignSequentialId(email, "staff");
  } catch (err) {
    console.warn(`bootstrapHubOwner: sequential ID assignment warning for ${email}: ${err}`);
  }

  return {
    success: true,
    email,
    role: "Super",
    sequentialId,
    message: `Account ${email} successfully bootstrapped as Platform Super Owner.`,
  };
});
