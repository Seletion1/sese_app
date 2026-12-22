/**
 * Safe, Idempotent Wallet Consolidation & Reconciliation Script
 *
 * Reconciles every `wallets/{uid}` document against `wallets/{uid}/transactions`
 * and `wallet_ledger` before migrating into the canonical 2-balance schema:
 *   - `seseCredits`     (Naira): Operational platform service credits (top-ups, commissions, waiting fees, escrow, recovered cash debt)
 *   - `referralBalance` (Naira): Referral commission earnings (1%/2% trip rewards, referral cash-outs, trip referral discounts)
 *
 * Usage:
 *   node scripts/consolidate-wallets.js                 # Dry-run ONLY (zero writes)
 *   node scripts/consolidate-wallets.js --apply         # Writes canonical fields (keeps legacy fields intact)
 *   node scripts/consolidate-wallets.js --apply --prune # Writes canonical fields AND deletes deprecated fields
 */

const admin = require("firebase-admin");

if (!admin.apps.length) {
  admin.initializeApp({
    projectId: process.env.GCLOUD_PROJECT || "sese-ride",
  });
}

const db = admin.firestore();

const DEPRECATED_WALLET_FIELDS = [
  "balance",
  "mainWalletBalance",
  "driverBalance",
  "customerBalance",
  "availableBalance",
  "seseCoinBalance",
];

const TOPUP_TYPES = new Set([
  "credit_topup",
  "driver_credit_topup",
  "wallet_topup",
  "topup",
]);

const REFERRAL_TYPES = new Set([
  "referral_credit",
  "sese_credits_trip_discount",
  "referral_cashout",
  "referral_cash_out",
  "cash_out",
  "payout_debit",
  "referral_cashout_refund",
  "payout_refund",
]);

function round2(n) {
  return Math.round((n + Number.EPSILON) * 100) / 100;
}

function txAmountNaira(tx) {
  if (typeof tx.amountNaira === "number" && Number.isFinite(tx.amountNaira)) {
    return tx.amountNaira;
  }
  if (typeof tx.amountKobo === "number" && Number.isFinite(tx.amountKobo)) {
    return tx.amountKobo / 100;
  }
  if (typeof tx.amount === "number" && Number.isFinite(tx.amount)) {
    // Credit topups sometimes wrote Naira into `amount` and Kobo into `amountKobo`,
    // whereas commissions/waiting fees wrote Kobo into both `amount` and `amountKobo`.
    // Because `amountKobo` is checked first above, this fallback only triggers if both
    // `amountNaira` and `amountKobo` are absent.
    return tx.amount;
  }
  return 0;
}

async function main() {
  const args = new Set(process.argv.slice(2));
  const apply = args.has("--apply");
  const prune = args.has("--prune");

  if (prune && !apply) {
    console.error("[!] --prune requires --apply. Aborting.");
    process.exit(1);
  }

  console.log("=================================================================");
  console.log("Sese Ride Wallet Consolidation & Reconciliation");
  console.log(`Mode: ${apply ? (prune ? "APPLY + PRUNE DEPRECATED FIELDS" : "APPLY CANONICAL FIELDS (NON-DESTRUCTIVE)") : "DRY-RUN (READ-ONLY)"}`);
  console.log("=================================================================\n");

  const walletsSnap = await db.collection("wallets").get();
  console.log(`Found ${walletsSnap.size} wallet document(s).\n`);

  for (const wDoc of walletsSnap.docs) {
    const uid = wDoc.id;
    const w = wDoc.data() || {};

    const [txSnap, ledgerSnap, userSnap, driverSnap] = await Promise.all([
      wDoc.ref.collection("transactions").get(),
      db.collection("wallet_ledger").where("userId", "==", uid).get(),
      db.collection("users").doc(uid).get(),
      db.collection("drivers").doc(uid).get(),
    ]);

    const ledgerByRef = new Map();
    for (const l of ledgerSnap.docs) {
      ledgerByRef.set(l.id, l.data() || {});
    }

    let operationalCredits = 0;
    let operationalWithoutPhantomDebtSettle = 0;
    let referralEarnings = 0;
    let topUpTotal = 0;
    let ledgerVerifiedTopUpTotal = 0;
    const warnings = [];

    for (const tDoc of txSnap.docs) {
      const tx = tDoc.data() || {};
      const type = String(tx.type || "").toLowerCase();
      const amt = txAmountNaira(tx);

      if (REFERRAL_TYPES.has(type)) {
        referralEarnings += amt;
        continue;
      }

      if (TOPUP_TYPES.has(type)) {
        topUpTotal += amt;
        const ref = String(tx.paymentReference || tDoc.id);
        const l = ledgerByRef.get(ref);
        if (l && l.status === "success" && typeof l.amountKobo === "number") {
          ledgerVerifiedTopUpTotal += l.amountKobo / 100;
        } else {
          warnings.push(`Top-up tx ${tDoc.id} (${amt}) has no matching wallet_ledger entry`);
        }
        operationalCredits += amt;
        operationalWithoutPhantomDebtSettle += amt;
        continue;
      }

      if (type === "debt_settled_cash") {
        // Legacy handleTripCompletion credited custWalletRef when customer paid cash debt
        // that had originally been tracked on users/{uid}.outstandingNegativeBalance.
        operationalCredits += amt;
        warnings.push(
          `Found debt_settled_cash (+${amt} NGN in ${tDoc.id}): included in legacy mainWalletBalance (${round2(operationalCredits)}), excluded from strict wallet-only sum (${round2(operationalWithoutPhantomDebtSettle)})`
        );
        continue;
      }

      operationalCredits += amt;
      operationalWithoutPhantomDebtSettle += amt;
    }

    const lockedReferral = typeof w.lockedReferralBalance === "number" ? w.lockedReferralBalance : 0;
    const netOperational = round2(operationalCredits);
    const netStrictOperational = round2(operationalWithoutPhantomDebtSettle);
    const netReferral = round2(Math.max(0, referralEarnings - lockedReferral));

    const userReferralMirror = userSnap.exists && typeof userSnap.data()?.referralBalance === "number"
      ? userSnap.data().referralBalance
      : (userSnap.exists && typeof userSnap.data()?.seseCredits === "number" ? userSnap.data().seseCredits : 0);
    const driverReferralMirror = driverSnap.exists && typeof driverSnap.data()?.referralBalance === "number"
      ? driverSnap.data().referralBalance
      : (driverSnap.exists && typeof driverSnap.data()?.seseCredits === "number" ? driverSnap.data().seseCredits : 0);

    console.log(`--- Wallet: ${uid} ---`);
    console.log("  Current fields:", JSON.stringify({
      balance: w.balance,
      mainWalletBalance: w.mainWalletBalance,
      driverBalance: w.driverBalance,
      customerBalance: w.customerBalance,
      seseCredits: w.seseCredits,
      referralBalance: w.referralBalance,
      lockedReferralBalance: w.lockedReferralBalance,
      escrowBalance: w.escrowBalance,
    }));
    console.log(`  Transactions: ${txSnap.size} | Ledger top-ups: ₦${round2(ledgerVerifiedTopUpTotal)} / ₦${round2(topUpTotal)}`);
    console.log(`  Reconciled seseCredits (operational): ₦${netOperational}` +
      (netStrictOperational !== netOperational ? ` (strict without debt_settled_cash: ₦${netStrictOperational})` : ""));
    console.log(`  Reconciled referralBalance:           ₦${netReferral} (user mirror: ₦${userReferralMirror}, driver mirror: ₦${driverReferralMirror})`);
    for (const warn of warnings) {
      console.log(`  [!] ${warn}`);
    }

    const deprecatedPresent = DEPRECATED_WALLET_FIELDS.filter((f) => Object.prototype.hasOwnProperty.call(w, f));
    console.log(`  Deprecated fields present: ${deprecatedPresent.length ? deprecatedPresent.join(", ") : "(none)"}`);

    if (apply) {
      const updatePayload = {
        userId: w.userId || uid,
        currency: w.currency || "NGN",
        seseCredits: netOperational,
        referralBalance: netReferral,
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      };
      if (prune) {
        for (const f of DEPRECATED_WALLET_FIELDS) {
          if (Object.prototype.hasOwnProperty.call(w, f)) {
            updatePayload[f] = admin.firestore.FieldValue.delete();
          }
        }
      }
      await wDoc.ref.set(updatePayload, { merge: true });

      if (userSnap.exists && (userSnap.data()?.seseCredits !== undefined || netReferral > 0)) {
        const uPatch = {
          referralBalance: netReferral,
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        };
        if (prune && userSnap.data()?.seseCredits !== undefined) {
          uPatch.seseCredits = admin.firestore.FieldValue.delete();
        }
        await userSnap.ref.set(uPatch, { merge: true });
      }
      if (driverSnap.exists && (driverSnap.data()?.seseCredits !== undefined || netReferral > 0)) {
        const dPatch = {
          referralBalance: netReferral,
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        };
        if (prune && driverSnap.data()?.seseCredits !== undefined) {
          dPatch.seseCredits = admin.firestore.FieldValue.delete();
        }
        await driverSnap.ref.set(dPatch, { merge: true });
      }
      console.log(`  [✓] Updated ${uid}${prune ? " and pruned deprecated fields" : " (legacy fields preserved)"}.`);
    }
    console.log("");
  }
}

main()
  .then(() => process.exit(0))
  .catch((err) => {
    console.error("Fatal error:", err);
    process.exit(1);
  });
