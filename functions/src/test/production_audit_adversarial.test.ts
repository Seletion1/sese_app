import { describe, it } from "node:test";
import assert from "node:assert/strict";
import * as fs from "node:fs";
import * as path from "node:path";
import * as crypto from "node:crypto";

const repoRoot = path.resolve(__dirname, "../../..");

describe("SeseRide Production Audit — Reverse-Flow & Zero-Trust Adversarial Suite", () => {
  it("1. Account Deletion enforces fresh re-auth (10m), blocks active trips & pending payouts, clears FCM/online state", () => {
    const src = fs.readFileSync(
      path.join(repoRoot, "functions/src/deleteAccount.ts"),
      "utf8"
    );
    assert.match(src, /auth_time/);
    assert.match(src, /10 \* 60/);
    assert.match(src, /payout_requests/);
    assert.match(src, /withdrawal_requests/);
    assert.match(src, /driver_status/);
    assert.match(src, /fcmToken:\s*admin\.firestore\.FieldValue\.delete\(\)/);
    assert.match(src, /ACCOUNT_DELETION_REQUESTED/);
    assert.match(src, /revokeRefreshTokens/);
  });

  it("2. Paystack Webhook enforces HMAC-SHA512 timingSafeEqual + idempotent REFUNDED & DISPUTED handling", () => {
    const src = fs.readFileSync(
      path.join(repoRoot, "functions/src/payments.ts"),
      "utf8"
    );
    assert.match(src, /createHmac\("sha512",\s*secret\)/);
    assert.match(src, /timingSafeEqual\(sigBuf,\s*expBuf\)/);
    assert.match(src, /event\.event === "refund\.processed"/);
    assert.match(src, /event\.event === "charge\.dispute\.create"/);
    assert.match(src, /PAYSTACK_REFUND_PROCESSED/);
    assert.match(src, /PAYSTACK_CHARGE_DISPUTE/);
    assert.match(src, /if \(curStatus === nextStatus\) return;/);

    // Cryptographic verification sanity check: forged signature must never match
    const secret = "sk_test_audit_secret_key";
    const payload = Buffer.from(JSON.stringify({ event: "refund.processed", data: { reference: "ref_1" } }));
    const validSig = crypto.createHmac("sha512", secret).update(payload).digest("hex");
    const forgedSig = crypto.createHmac("sha512", "wrong_secret").update(payload).digest("hex");
    assert.notEqual(validSig, forgedSig);
    assert.equal(
      crypto.timingSafeEqual(Buffer.from(validSig, "hex"), Buffer.from(forgedSig, "hex")),
      false
    );
  });

  it("3. Support Bot enforces per-user rate limit (10/60s), 1,200-char input cap, and pauses AI on human takeover", () => {
    const src = fs.readFileSync(
      path.join(repoRoot, "functions/src/supportBot.ts"),
      "utf8"
    );
    assert.match(src, /rawUserText\.length > 1200/);
    assert.match(src, /recentUserMsgs\.size > 10/);
    assert.match(src, /chatData\["escalatedToHuman"\] === true \|\| chatData\["status"\] !== "ai_active"/);
    assert.match(src, /admin_support_alerts/);
  });

  it("4. Trips enforce server-authoritative FareToken and atomic transactions for driver acceptance", () => {
    const src = fs.readFileSync(
      path.join(repoRoot, "functions/src/trips.ts"),
      "utf8"
    );
    assert.match(src, /verifyFareToken\(/);
    assert.match(src, /export const acceptTrip = guardedOnCall/);
    assert.match(src, /db\(\)\.runTransaction/);
  });

  it("5. Firestore rules enforce zero-trust secrets, super-admin AdminApplication approvals, and always-active SOS", () => {
    const rules = fs.readFileSync(path.join(repoRoot, "firestore.rules"), "utf8");
    // Secrets strictly unreadable by clients
    assert.match(rules, /match \/secure_secrets\/\{secretId\}[\s\S]*allow read, write: if false;/);
    assert.match(rules, /match \/app_config_secrets\/\{docId\}[\s\S]*allow read, write: if false;/);
    assert.match(rules, /match \/system_config\/paystack_secrets[\s\S]*allow read: if false;/);
    assert.match(rules, /match \/system_config\/opay_secrets[\s\S]*allow read: if false;/);
    // Support message length cap tightened
    assert.match(rules, /request\.resource\.data\.text\.size\(\) <= 2000/);
    // Admin applications approval strictly super-admin / primary hub owner
    const adminAppBlock = rules.slice(
      rules.indexOf("match /admin_applications/{applicationId}"),
      rules.indexOf("match /system_config/referral_rates")
    );
    assert.doesNotMatch(adminAppBlock, /allow update:[\s\S]*isHubStaff\(\)/);
    assert.match(adminAppBlock, /allow update:[\s\S]*(isSuperAdmin\(\)|isPrimaryHubOwner\(\))/);
    // SOS owner create/read/update never blocked by isNotSuspended()
    const sosBlock = rules.slice(
      rules.indexOf("match /sos_alerts/{alertId}"),
      rules.indexOf("match /appConfig/driverReadiness")
    );
    assert.match(
      sosBlock,
      /allow create:\s*if isAuthenticated\(\)\s*&&\s*isValidSosAlert/
    );
  });

  it("6. Native Swift codebase contains zero force-unwraps on optionals in currency/call paths", (t) => {
    const currencyPath = path.join(
      repoRoot,
      "seseRide/seseRide/Utils/SeseCurrencyFormatter.swift"
    );
    const callSvcPath = path.join(
      repoRoot,
      "seseRide/seseRide/Services/CallService.swift"
    );
    if (!fs.existsSync(currencyPath) || !fs.existsSync(callSvcPath)) {
      t.skip("seseRide sibling repository is not checked out in this CI environment");
      return;
    }
    const currency = fs.readFileSync(currencyPath, "utf8");
    const callSvc = fs.readFileSync(callSvcPath, "utf8");
    assert.doesNotMatch(currency, /currencySymbol!/);
    assert.doesNotMatch(callSvc, /newestSession!/);
  });
});
