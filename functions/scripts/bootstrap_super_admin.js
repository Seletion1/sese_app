/**
 * One-Time Manual-Only Bootstrap Script for Access Hub Super Admin.
 *
 * Usage:
 *   node scripts/bootstrap_super_admin.js [email]
 *
 * Default email if not specified: bamiduromichael1@gmail.com
 *
 * What it does:
 * 1. Looks up the target email in Firebase Auth (admin.auth().getUserByEmail).
 * 2. Sets Custom User Claims: { role: 'super_admin', admin: true, access_hub_admin: true }.
 * 3. Writes/Updates the 1 canonical Super Admin record in Firestore collection `access_hub_staff`
 *    keyed by UID (`access_hub_staff/{uid}`).
 * 4. Deletes any legacy duplicate document keyed by email (`access_hub_staff/{email}`).
 * 5. This account is a normal, removable Super Admin record in Firestore with zero hardcoded bypasses in app code.
 */

const admin = require("firebase-admin");

if (!admin.apps.length) {
  admin.initializeApp({
    projectId: "access-by-sese",
  });
}

const db = admin.firestore();

async function bootstrapSuperAdmin() {
  const targetEmail = (process.argv[2] || "bamiduromichael1@gmail.com").trim().toLowerCase();
  console.log(`\n======================================================`);
  console.log(`Access Hub Super Admin Bootstrap Script`);
  console.log(`Target Email: ${targetEmail}`);
  console.log(`======================================================\n`);

  try {
    let userRecord;
    try {
      userRecord = await admin.auth().getUserByEmail(targetEmail);
      console.log(`[✓] Found Firebase Auth user for ${targetEmail}:`);
      console.log(`    UID: ${userRecord.uid}`);
      console.log(`    Display Name: ${userRecord.displayName || "N/A"}`);
    } catch (authError) {
      if (authError.code === "auth/user-not-found") {
        console.error(`[!] User '${targetEmail}' was not found in Firebase Auth.`);
        console.error(`    Please sign in with Google or create the Auth user first, then re-run this script.`);
        process.exit(1);
      }
      throw authError;
    }

    // 1. Set Custom Claims
    const customClaims = {
      role: "super_admin",
      admin: true,
      access_hub_admin: true,
    };
    await admin.auth().setCustomUserClaims(userRecord.uid, customClaims);
    console.log(`[✓] Successfully set Custom User Claims on UID ${userRecord.uid}:`, customClaims);

    // 2. Prepare Canonical Firestore Super Admin Record Payload
    const staffData = {
      uid: userRecord.uid,
      email: targetEmail,
      displayName: userRecord.displayName || "Super Admin",
      role: "super_admin",
      isActive: true,
      status: "active",
      assignedPermissions: [
        "config_pricing",
        "staff_manage",
        "place_approvals",
        "audit_logs"
      ],
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      assignedBy: "bootstrap_script",
    };

    // 3. Write to 1 canonical Firestore document `access_hub_staff/{uid}`
    const uidRef = db.collection("access_hub_staff").doc(userRecord.uid);
    await uidRef.set(staffData, { merge: true });

    // 4. Delete legacy duplicate email-keyed document if present
    const emailRef = db.collection("access_hub_staff").doc(targetEmail);
    try {
      const emailSnap = await emailRef.get();
      if (emailSnap.exists) {
        await emailRef.delete();
        console.log(`[✓] Removed legacy duplicate email-keyed document: access_hub_staff/${targetEmail}`);
      }
    } catch (e) {
      console.log(`[!] Note on legacy email doc cleanup: ${e.message}`);
    }

    console.log(`[✓] Successfully written canonical Super Admin record to Firestore:`);
    console.log(`    Collection: access_hub_staff`);
    console.log(`    Doc Path: access_hub_staff/${userRecord.uid}`);
    console.log(`    Payload:`, JSON.stringify(staffData, null, 2));
    console.log(`\n[SUCCESS] ${targetEmail} is now bootstrapped as a Super Admin for Access Hub!\n`);

  } catch (err) {
    console.error(`[ERROR] Bootstrap failed:`, err);
    process.exit(1);
  }
}

bootstrapSuperAdmin();
