import * as admin from "firebase-admin";
import { HttpsError } from "firebase-functions/v2/https";
import { guardedOnCall } from "./accountGuard";

const db = () => admin.firestore();

export interface ReferralCashOutRequestData {
  amountNaira: number;
  bankCode?: string;
  bankName: string;
  accountNumber: string;
  accountName: string;
  idempotencyKey?: string;
}

/**
 * Server-authoritative, zero-client-trust referral Sese Credits Cash Out.
 *
 * Enforces:
 * - Authenticated session (`request.auth.uid`).
 * - Configurable minimum threshold (`₦5,000.00` default) & rolling daily cap (`₦20,000.00` default) read from Firestore.
 * - Single atomic Firestore transaction re-reading server-side available balance.
 * - Idempotency lock preventing duplicate payouts or race conditions.
 * - Atomic balance deduction and transaction ledger entry (`type: 'referral_cashout'`).
 */
export const requestReferralCashOut = guardedOnCall<ReferralCashOutRequestData>(
  async (request) => {
    if (!request.auth) {
      throw new HttpsError("unauthenticated", "Authentication required to request a cash-out.");
    }
    const uid = request.auth.uid;

    const { amountNaira, bankCode, bankName, accountNumber, accountName, idempotencyKey } =
      request.data ?? {};

    // 1. Fetch dynamic threshold settings from Firestore
    let minCashOutNaira = 5000;
    let maxDailyCashOutNaira = 20000;

    try {
      const [finSnap, refSnap] = await Promise.all([
        db().collection("system_configs").doc("financials").get(),
        db().collection("system_config").doc("referral_settings").get(),
      ]);

      const finData = finSnap.exists ? finSnap.data()! : {};
      const refData = refSnap.exists ? refSnap.data()! : {};

      if (typeof finData["minReferralCashOutNaira"] === "number") {
        minCashOutNaira = finData["minReferralCashOutNaira"];
      } else if (typeof refData["minReferralCashOutNaira"] === "number") {
        minCashOutNaira = refData["minReferralCashOutNaira"];
      }

      if (typeof finData["maxDailyReferralCashOutNaira"] === "number") {
        maxDailyCashOutNaira = finData["maxDailyReferralCashOutNaira"];
      } else if (typeof refData["maxDailyReferralCashOutNaira"] === "number") {
        maxDailyCashOutNaira = refData["maxDailyReferralCashOutNaira"];
      }
    } catch (e) {
      console.warn("[requestReferralCashOut] Config read fallback:", e);
    }

    if (typeof amountNaira !== "number" || !Number.isFinite(amountNaira) || amountNaira <= 0) {
      throw new HttpsError("invalid-argument", "Cash-out amount must be a positive number.");
    }
    const amountKobo = Math.round(amountNaira * 100);
    const normalizedAmountNaira = amountKobo / 100;

    if (normalizedAmountNaira < minCashOutNaira) {
      throw new HttpsError(
        "invalid-argument",
        `Minimum referral cash-out amount is ₦${minCashOutNaira.toLocaleString()}.`
      );
    }

    const sanitizedBankCode = String(bankCode ?? "").trim();
    const sanitizedBankName = String(bankName ?? "").trim();
    const sanitizedAccountNumber = String(accountNumber ?? "").trim().replace(/\D/g, "");
    const sanitizedAccountName = String(accountName ?? "").trim();

    if (!sanitizedBankName || sanitizedAccountNumber.length !== 10 || !sanitizedAccountName) {
      throw new HttpsError(
        "invalid-argument",
        "Valid bank name, 10-digit account number, and account name are required."
      );
    }

    const rawKey = String(idempotencyKey ?? "").trim() || `${Date.now()}`;
    const cleanKey = rawKey.replace(/[^a-zA-Z0-9_-]/g, "").slice(0, 64);
    const payoutId = cleanKey.startsWith(`${uid}_`) || cleanKey.includes(`_${uid}_`)
      ? `payout_${cleanKey}`
      : `payout_${uid}_${cleanKey}`;

    const walletRef = db().collection("wallets").doc(uid);
    const payoutRef = db().collection("payout_requests").doc(payoutId);
    const txRef = walletRef.collection("transactions").doc(payoutId);
    const auditRef = db().collection("financial_audit_logs").doc(`${payoutId}_cashout`);
    const twentyFourHoursAgo = admin.firestore.Timestamp.fromMillis(Date.now() - (24 * 60 * 60 * 1000));
    const pastPayoutsQuery = db()
      .collection("payout_requests")
      .where("uid", "==", uid)
      .where("createdAt", ">=", twentyFourHoursAgo);

    return await db().runTransaction(async (tx) => {
      // 1. ALL READS FIRST (atomic balance + idempotency + rolling 24h daily cap)
      const [walletSnap, payoutSnap, pastPayoutsSnap] = await Promise.all([
        tx.get(walletRef),
        tx.get(payoutRef),
        tx.get(pastPayoutsQuery),
      ]);

      if (payoutSnap.exists) {
        const existingData = payoutSnap.data()!;
        if (existingData["uid"] && existingData["uid"] !== uid) {
          throw new HttpsError("permission-denied", "Idempotency key conflict.");
        }
        return {
          success: true,
          payoutId,
          amountNaira: existingData["amountNaira"] ?? normalizedAmountNaira,
          status: existingData["status"] ?? "pending",
          message: "Cash-out request already submitted.",
        };
      }

      let todayTotalNaira = 0;
      for (const doc of pastPayoutsSnap.docs) {
        const p = doc.data();
        const status = String(p["status"] ?? "").toLowerCase();
        if (status === "pending" || status === "completed" || status === "approved") {
          todayTotalNaira += Number(p["amountNaira"] ?? 0);
        }
      }

      if (todayTotalNaira + normalizedAmountNaira > maxDailyCashOutNaira) {
        const remainingAllowance = Math.max(0, maxDailyCashOutNaira - todayTotalNaira);
        throw new HttpsError(
          "failed-precondition",
          `DAILY_LIMIT_EXCEEDED: Maximum daily cash-out limit is ₦${maxDailyCashOutNaira.toLocaleString()}. You have requested ₦${todayTotalNaira.toLocaleString()} in the last 24 hours. Remaining daily allowance: ₦${remainingAllowance.toLocaleString()}.`
        );
      }

      const walletData = walletSnap.exists ? (walletSnap.data() as Record<string, unknown>) : {};
      const currentSeseCredits = Number(
        walletData["seseCredits"] ??
          walletData["mainWalletBalance"] ??
          (Number(walletData["balance"] ?? 0) / 100)
      );

      if (normalizedAmountNaira > currentSeseCredits) {
        throw new HttpsError(
          "failed-precondition",
          `INSUFFICIENT_FUNDS: Your available referral Sese Credits balance is ₦${currentSeseCredits.toFixed(
            2
          )}, which is less than the requested ₦${normalizedAmountNaira.toFixed(2)}.`
        );
      }

      // 2. ATOMIC WRITES
      tx.set(
        walletRef,
        {
          seseCredits: admin.firestore.FieldValue.increment(-normalizedAmountNaira),
          mainWalletBalance: admin.firestore.FieldValue.increment(-normalizedAmountNaira),
          balance: admin.firestore.FieldValue.increment(-amountKobo),
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );

      tx.set(payoutRef, {
        payoutId,
        uid,
        amountNaira: normalizedAmountNaira,
        amountKobo,
        bankCode: sanitizedBankCode,
        bankName: sanitizedBankName,
        accountNumber: sanitizedAccountNumber,
        accountName: sanitizedAccountName,
        status: "pending",
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      });

      tx.set(txRef, {
        type: "referral_cashout",
        amountNaira: -normalizedAmountNaira,
        amountKobo: -amountKobo,
        amount: -amountKobo,
        status: "pending",
        currency: "NGN",
        payoutId,
        note: `Referral cash out to ${sanitizedBankName} (${sanitizedAccountNumber})`,
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
      });

      tx.set(auditRef, {
        type: "referral_cashout",
        accountId: uid,
        amountNaira: -normalizedAmountNaira,
        amountKobo: -amountKobo,
        currency: "NGN",
        status: "pending",
        timestamp: Date.now(),
        stage: "request",
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
      });

      return {
        success: true,
        payoutId,
        amountNaira: normalizedAmountNaira,
        remainingSeseCredits: currentSeseCredits - normalizedAmountNaira,
        status: "pending",
        message: "Referral cash-out request submitted successfully.",
      };
    });
  }
);
