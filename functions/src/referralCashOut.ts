import * as admin from "firebase-admin";
import { HttpsError } from "firebase-functions/v2/https";
import { guardedOnCall, hubAdminOnCall } from "./accountGuard";
import { isPlatformOwnerEmail } from "./hubBootstrap";
import { writeOperationalAuditLog } from "./auditLogs";

const db = () => admin.firestore();

const DEFAULT_PROCESSING_NOTICE =
  "Payouts are processed after verification and may take up to 72 working hours to reflect in your bank account.";

/**
 * Verifies the caller is strictly a Super Admin (primary owner, SUPER_ADMIN claim,
 * or active `hub_staff/{email}` with role `Super` / `super_admin`).
 * Regular admins and support agents are explicitly denied.
 */
async function assertStrictSuperAdmin(auth: {
  uid: string;
  token: Record<string, unknown>;
}): Promise<{ uid: string; email: string }> {
  const email = String(auth.token.email ?? "").trim().toLowerCase();
  const isVerifiedEmail =
    auth.token.email_verified === true ||
    (auth.token.firebase as Record<string, unknown> | undefined)?.sign_in_provider === "google.com";
  if (isVerifiedEmail && isPlatformOwnerEmail(email)) {
    return { uid: auth.uid, email };
  }
  const tokenRole = String(auth.token.role ?? "").toUpperCase();
  if (isVerifiedEmail && (tokenRole === "SUPER_ADMIN" || tokenRole === "ROLE_SUPER_ADMIN")) {
    return { uid: auth.uid, email };
  }
  if (email && isVerifiedEmail) {
    const staffSnap = await db().collection("hub_staff").doc(email).get();
    if (staffSnap.exists) {
      const staff = staffSnap.data() ?? {};
      const roleLower = String(staff.role ?? "").trim().toLowerCase();
      const statusLower = String(staff.status ?? "active").trim().toLowerCase();
      const isActiveStaff =
        staff.active === true &&
        !["revoked", "suspended", "inactive"].includes(statusLower);
      if (
        isActiveStaff &&
        (staff.isSuperAdmin === true ||
          roleLower === "super" ||
          roleLower === "super_admin")
      ) {
        return { uid: auth.uid, email };
      }
    }
  }
  throw new HttpsError(
    "permission-denied",
    "Super Admin privileges are required for referral withdrawal approvals and payment secrets."
  );
}

async function getPaystackTransferSecretKey(): Promise<string> {
  const secretSnap = await db().doc("secure_secrets/payment_config").get();
  if (secretSnap.exists) {
    const d = secretSnap.data() ?? {};
    const key = String(d.paystackSecretKey ?? d.secretKey ?? "").trim();
    if (key) return key;
  }
  const envKey = String(process.env.PAYSTACK_SECRET_KEY ?? "").trim();
  if (envKey) return envKey;
  return "";
}

async function loadReferralWithdrawalConfig(): Promise<{
  withdrawalsEnabled: boolean;
  minWithdrawalAmount: number;
  maxWithdrawalAmount: number;
  withdrawalCooldownHours: number;
  processingTimeNotice: string;
}> {
  const defaults = {
    withdrawalsEnabled: true,
    minWithdrawalAmount: 5000,
    maxWithdrawalAmount: 500000,
    withdrawalCooldownHours: 0,
    processingTimeNotice: DEFAULT_PROCESSING_NOTICE,
  };
  try {
    const snap = await db().collection("system_config").doc("referral_settings").get();
    if (!snap.exists || !snap.data()) return defaults;
    const d = snap.data()!;
    return {
      withdrawalsEnabled: d.withdrawalsEnabled !== false,
      minWithdrawalAmount:
        typeof d.minWithdrawalAmount === "number" && d.minWithdrawalAmount > 0
          ? d.minWithdrawalAmount
          : typeof d.minReferralCashOutNaira === "number" && d.minReferralCashOutNaira > 0
            ? d.minReferralCashOutNaira
            : 5000,
      maxWithdrawalAmount:
        typeof d.maxWithdrawalAmount === "number" && d.maxWithdrawalAmount > 0
          ? d.maxWithdrawalAmount
          : 500000,
      withdrawalCooldownHours:
        typeof d.withdrawalCooldownHours === "number" && d.withdrawalCooldownHours >= 0
          ? d.withdrawalCooldownHours
          : 0,
      processingTimeNotice:
        typeof d.processingTimeNotice === "string" && d.processingTimeNotice.trim()
          ? d.processingTimeNotice.trim()
          : DEFAULT_PROCESSING_NOTICE,
    };
  } catch (err) {
    console.warn("[loadReferralWithdrawalConfig] fallback:", err);
    return defaults;
  }
}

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

// ── Canonical Web Referral Withdrawal Request ────────────────────────────────

export interface ReferralWithdrawalRequestData {
  amount: number;
  bankCode: string;
  bankName: string;
  accountNumber: string;
  accountName: string;
  idempotencyKey?: string;
}

export const requestReferralWithdrawal = guardedOnCall<ReferralWithdrawalRequestData>(
  async (request) => {
    if (!request.auth) {
      throw new HttpsError("unauthenticated", "Authentication required.");
    }
    const uid = request.auth.uid;
    const data = request.data ?? ({} as ReferralWithdrawalRequestData);

    const cfg = await loadReferralWithdrawalConfig();
    if (!cfg.withdrawalsEnabled) {
      throw new HttpsError(
        "failed-precondition",
        "Referral withdrawals are currently paused by platform administration."
      );
    }

    const rawAmount = Number(data.amount ?? 0);
    if (!Number.isFinite(rawAmount) || rawAmount <= 0) {
      throw new HttpsError("invalid-argument", "Enter a valid withdrawal amount.");
    }
    const amount = Math.round(rawAmount * 100) / 100;

    if (amount < cfg.minWithdrawalAmount) {
      throw new HttpsError(
        "invalid-argument",
        `Minimum withdrawal amount is ₦${cfg.minWithdrawalAmount.toLocaleString()}.`
      );
    }
    if (cfg.maxWithdrawalAmount > 0 && amount > cfg.maxWithdrawalAmount) {
      throw new HttpsError(
        "invalid-argument",
        `Maximum withdrawal per request is ₦${cfg.maxWithdrawalAmount.toLocaleString()}.`
      );
    }

    const bankCode = String(data.bankCode ?? "").trim();
    const bankName = String(data.bankName ?? "").trim();
    const accountNumber = String(data.accountNumber ?? "").replace(/\D/g, "");
    const accountName = String(data.accountName ?? "").trim();

    if (!bankName || accountNumber.length !== 10 || !accountName) {
      throw new HttpsError(
        "invalid-argument",
        "Valid bank name, 10-digit account number, and account holder name are required."
      );
    }

    const rawKey = String(data.idempotencyKey ?? "").trim() || `${Date.now()}`;
    const cleanKey = rawKey.replace(/[^a-zA-Z0-9_-]/g, "").slice(0, 64);
    const requestId = `wd_${uid.slice(0, 12)}_${cleanKey}`;

    const userRef = db().collection("users").doc(uid);
    const driverRef = db().collection("drivers").doc(uid);
    const walletRef = db().collection("wallets").doc(uid);
    const wdRef = db().collection("withdrawal_requests").doc(requestId);

    return await db().runTransaction(async (tx) => {
      const [userSnap, driverSnap, walletSnap, existingWdSnap] = await Promise.all([
        tx.get(userRef),
        tx.get(driverRef),
        tx.get(walletRef),
        tx.get(wdRef),
      ]);

      if (existingWdSnap.exists) {
        const ex = existingWdSnap.data()!;
        if (ex.uid !== uid) {
          throw new HttpsError("permission-denied", "Idempotency key conflict.");
        }
        return {
          success: true,
          requestId,
          amount: ex.amount ?? amount,
          status: ex.status ?? "pending",
          processingTimeNotice: cfg.processingTimeNotice,
        };
      }

      const uData = userSnap.exists ? (userSnap.data() ?? {}) : {};
      const dData = driverSnap.exists ? (driverSnap.data() ?? {}) : {};
      const wData = walletSnap.exists ? (walletSnap.data() ?? {}) : {};

      const isVerified =
        uData.isVerifiedCustomer === true ||
        uData.isProfileVerified === true ||
        dData.isProfileVerified === true ||
        ["verified", "approved"].includes(
          String(uData.verificationStatus ?? uData.customerVerificationStatus ?? "").toLowerCase()
        ) ||
        ["verified", "approved"].includes(
          String(dData.verificationStatus ?? "").toLowerCase()
        );

      if (!isVerified) {
        throw new HttpsError(
          "failed-precondition",
          "Your profile must be verified before requesting a referral withdrawal."
        );
      }

      const availableBalance = Number(
        uData.referralBalance ?? wData.seseCredits ?? 0
      );

      if (availableBalance < cfg.minWithdrawalAmount) {
        throw new HttpsError(
          "failed-precondition",
          `Minimum withdrawal balance is ₦${cfg.minWithdrawalAmount.toLocaleString()}.`
        );
      }
      if (amount > availableBalance) {
        throw new HttpsError(
          "failed-precondition",
          `Insufficient referral balance. Available: ₦${availableBalance.toFixed(2)}.`
        );
      }

      // Optional cooldown check
      if (cfg.withdrawalCooldownHours > 0) {
        const lastAt = uData.lastWithdrawalRequestedAt;
        const lastMs =
          lastAt && typeof lastAt.toMillis === "function" ? lastAt.toMillis() : 0;
        const cooldownMs = cfg.withdrawalCooldownHours * 60 * 60 * 1000;
        if (lastMs > 0 && Date.now() - lastMs < cooldownMs) {
          throw new HttpsError(
            "failed-precondition",
            `Please wait ${cfg.withdrawalCooldownHours} hours between withdrawal requests.`
          );
        }
      }

      const now = admin.firestore.FieldValue.serverTimestamp();
      const nextAvailable = Math.max(0, Math.round((availableBalance - amount) * 100) / 100);

      // Atomic deduction from available -> lockedReferralBalance
      tx.set(
        userRef,
        {
          referralBalance: nextAvailable,
          lockedReferralBalance: admin.firestore.FieldValue.increment(amount),
          lastWithdrawalRequestedAt: now,
          updatedAt: now,
        },
        { merge: true }
      );

      tx.set(
        walletRef,
        {
          seseCredits: nextAvailable,
          lockedReferralBalance: admin.firestore.FieldValue.increment(amount),
          updatedAt: now,
        },
        { merge: true }
      );

      tx.set(wdRef, {
        requestId,
        uid,
        userName: String(uData.fullName ?? dData.fullName ?? "SeSe Member"),
        userEmail: String(uData.email ?? request.auth?.token.email ?? ""),
        amount,
        currencyCode: "NGN",
        currencySymbol: "₦",
        bankCode,
        bankName,
        accountNumber,
        accountName,
        status: "pending",
        minThresholdAtRequest: cfg.minWithdrawalAmount,
        processingTimeNotice: cfg.processingTimeNotice,
        idempotencyKey: cleanKey,
        createdAt: now,
        updatedAt: now,
      });

      return {
        success: true,
        requestId,
        amount,
        remainingBalance: nextAvailable,
        status: "pending",
        processingTimeNotice: cfg.processingTimeNotice,
      };
    });
  }
);

// ── Bank Account Name Resolution (Paystack) ──────────────────────────────────

export const resolveBankAccountName = guardedOnCall<{
  accountNumber?: string;
  bankCode?: string;
}>(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Authentication required.");
  }
  const accountNumber = String(request.data?.accountNumber ?? "").replace(/\D/g, "");
  const bankCode = String(request.data?.bankCode ?? "").trim();
  if (accountNumber.length !== 10 || !bankCode) {
    throw new HttpsError(
      "invalid-argument",
      "A 10-digit account number and bank code are required."
    );
  }
  const secretKey = await getPaystackTransferSecretKey();
  if (!secretKey) {
    return { resolved: false, accountName: "", message: "Gateway not configured" };
  }
  try {
    const res = await fetch(
      `https://api.paystack.co/bank/resolve?account_number=${encodeURIComponent(
        accountNumber
      )}&bank_code=${encodeURIComponent(bankCode)}`,
      {
        headers: { Authorization: `Bearer ${secretKey}` },
      }
    );
    const json = (await res.json()) as {
      status?: boolean;
      data?: { account_name?: string };
      message?: string;
    };
    if (res.ok && json.status && json.data?.account_name) {
      return { resolved: true, accountName: json.data.account_name };
    }
    return {
      resolved: false,
      accountName: "",
      message: json.message ?? "Could not verify account name",
    };
  } catch (err) {
    console.warn("[resolveBankAccountName] lookup failed:", err);
    return { resolved: false, accountName: "", message: "Lookup unavailable" };
  }
});

// ── Super-Admin ONLY: Approve & Automatically Disburse Withdrawal ────────────

export const approveReferralWithdrawal = hubAdminOnCall<{
  requestId?: string;
}>(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Authentication required.");
  }
  const actor = await assertStrictSuperAdmin({
    uid: request.auth.uid,
    token: request.auth.token as Record<string, unknown>,
  });

  const requestId = String(request.data?.requestId ?? "").trim();
  if (!requestId) {
    throw new HttpsError("invalid-argument", "requestId is required.");
  }

  const secretKey = await getPaystackTransferSecretKey();
  if (!secretKey) {
    throw new HttpsError(
      "failed-precondition",
      "Payment gateway secret key is not configured in Super Admin Payout Settings."
    );
  }

  const wdRef = db().collection("withdrawal_requests").doc(requestId);

  // 1. Atomic lock: pending -> processing (prevents duplicate disbursement)
  const wdData = await db().runTransaction(async (tx) => {
    const snap = await tx.get(wdRef);
    if (!snap.exists || !snap.data()) {
      throw new HttpsError("not-found", "Withdrawal request not found.");
    }
    const d = snap.data()!;
    if (d.status !== "pending") {
      throw new HttpsError(
        "failed-precondition",
        `Withdrawal is already '${d.status}' and cannot be approved again.`
      );
    }
    tx.update(wdRef, {
      status: "processing",
      processingStartedAt: admin.firestore.FieldValue.serverTimestamp(),
      approvedByUid: actor.uid,
      approvedByEmail: actor.email,
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    });
    return d;
  });

  const uid = String(wdData.uid ?? "");
  const amount = Number(wdData.amount ?? 0);
  const amountKobo = Math.round(amount * 100);
  const bankCode = String(wdData.bankCode ?? "").trim();
  const accountNumber = String(wdData.accountNumber ?? "").trim();
  const accountName = String(wdData.accountName ?? "SeSe Member").trim();
  const transferRef = `SESE_REF_${requestId}`.replace(/[^a-zA-Z0-9_-]/g, "").slice(0, 90);

  try {
    // 2. Create Paystack Transfer Recipient
    const recipRes = await fetch("https://api.paystack.co/transferrecipient", {
      method: "POST",
      headers: {
        Authorization: `Bearer ${secretKey}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        type: "nuban",
        name: accountName,
        account_number: accountNumber,
        bank_code: bankCode,
        currency: "NGN",
      }),
    });
    const recipJson = (await recipRes.json()) as {
      status?: boolean;
      message?: string;
      data?: { recipient_code?: string };
    };
    if (!recipRes.ok || !recipJson.status || !recipJson.data?.recipient_code) {
      throw new Error(recipJson.message || "Failed to create transfer recipient.");
    }

    // 3. Initiate Paystack Transfer
    const xferRes = await fetch("https://api.paystack.co/transfer", {
      method: "POST",
      headers: {
        Authorization: `Bearer ${secretKey}`,
        "Content-Type": "application/json",
      },
      body: JSON.stringify({
        source: "balance",
        amount: amountKobo,
        recipient: recipJson.data.recipient_code,
        reference: transferRef,
        reason: `SeSe Ride Referral Payout (${requestId})`,
      }),
    });
    const xferJson = (await xferRes.json()) as {
      status?: boolean;
      message?: string;
      data?: { transfer_code?: string; reference?: string };
    };
    if (!xferRes.ok || !xferJson.status) {
      throw new Error(xferJson.message || "Transfer initiation failed.");
    }

    // 4. Mark Paid & clear lockedReferralBalance
    const now = admin.firestore.FieldValue.serverTimestamp();
    await db().runTransaction(async (tx) => {
      tx.update(wdRef, {
        status: "paid",
        transferReference: xferJson.data?.reference ?? transferRef,
        transferCode: xferJson.data?.transfer_code ?? "",
        paidAt: now,
        updatedAt: now,
      });
      if (uid) {
        tx.set(
          db().collection("users").doc(uid),
          {
            lockedReferralBalance: admin.firestore.FieldValue.increment(-amount),
            updatedAt: now,
          },
          { merge: true }
        );
        tx.set(
          db().collection("wallets").doc(uid),
          {
            lockedReferralBalance: admin.firestore.FieldValue.increment(-amount),
            updatedAt: now,
          },
          { merge: true }
        );
      }
    });

    await writeOperationalAuditLog({
      actorUid: actor.uid,
      actorEmail: actor.email,
      action: "referral_withdrawal_paid",
      targetCollection: "settlements",
      targetDocId: requestId,
      reason: `Disbursed ₦${amount.toFixed(2)} to ${wdData.bankName} (Ref: ${transferRef})`,
    });

    return {
      success: true,
      requestId,
      status: "paid",
      transferReference: xferJson.data?.reference ?? transferRef,
    };
  } catch (err) {
    const errMsg = err instanceof Error ? err.message : String(err);
    const now = admin.firestore.FieldValue.serverTimestamp();
    // Atomic refund back to user's available referral balance on gateway failure
    await db().runTransaction(async (tx) => {
      tx.update(wdRef, {
        status: "failed",
        failureReason: errMsg,
        updatedAt: now,
      });
      if (uid) {
        tx.set(
          db().collection("users").doc(uid),
          {
            referralBalance: admin.firestore.FieldValue.increment(amount),
            lockedReferralBalance: admin.firestore.FieldValue.increment(-amount),
            updatedAt: now,
          },
          { merge: true }
        );
        tx.set(
          db().collection("wallets").doc(uid),
          {
            seseCredits: admin.firestore.FieldValue.increment(amount),
            lockedReferralBalance: admin.firestore.FieldValue.increment(-amount),
            updatedAt: now,
          },
          { merge: true }
        );
      }
    });

    throw new HttpsError(
      "aborted",
      `Payout transfer failed and funds were refunded to user balance: ${errMsg}`
    );
  }
});

// ── Super-Admin ONLY: Reject Withdrawal & Refund Locked Balance ──────────────

export const rejectReferralWithdrawal = hubAdminOnCall<{
  requestId?: string;
  reason?: string;
}>(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Authentication required.");
  }
  const actor = await assertStrictSuperAdmin({
    uid: request.auth.uid,
    token: request.auth.token as Record<string, unknown>,
  });

  const requestId = String(request.data?.requestId ?? "").trim();
  const reason = String(request.data?.reason ?? "").trim() || "Declined by Super Admin";
  if (!requestId) {
    throw new HttpsError("invalid-argument", "requestId is required.");
  }

  const wdRef = db().collection("withdrawal_requests").doc(requestId);
  const now = admin.firestore.FieldValue.serverTimestamp();

  const refundInfo = await db().runTransaction(async (tx) => {
    const snap = await tx.get(wdRef);
    if (!snap.exists || !snap.data()) {
      throw new HttpsError("not-found", "Withdrawal request not found.");
    }
    const d = snap.data()!;
    if (d.status !== "pending") {
      throw new HttpsError(
        "failed-precondition",
        `Withdrawal is already '${d.status}' and cannot be rejected.`
      );
    }
    const uid = String(d.uid ?? "");
    const amount = Number(d.amount ?? 0);

    tx.update(wdRef, {
      status: "rejected",
      rejectionReason: reason,
      rejectedByUid: actor.uid,
      rejectedByEmail: actor.email,
      rejectedAt: now,
      updatedAt: now,
    });
    if (uid && amount > 0) {
      tx.set(
        db().collection("users").doc(uid),
        {
          referralBalance: admin.firestore.FieldValue.increment(amount),
          lockedReferralBalance: admin.firestore.FieldValue.increment(-amount),
          updatedAt: now,
        },
        { merge: true }
      );
      tx.set(
        db().collection("wallets").doc(uid),
        {
          seseCredits: admin.firestore.FieldValue.increment(amount),
          lockedReferralBalance: admin.firestore.FieldValue.increment(-amount),
          updatedAt: now,
        },
        { merge: true }
      );
    }
    return { uid, amount };
  });

  await writeOperationalAuditLog({
    actorUid: actor.uid,
    actorEmail: actor.email,
    action: "referral_withdrawal_rejected",
    targetCollection: "settlements",
    targetDocId: requestId,
    reason: `Refunded ₦${refundInfo.amount.toFixed(2)}: ${reason}`,
  });

  return { success: true, requestId, status: "rejected", refundedAmount: refundInfo.amount };
});

// ── Super-Admin ONLY: Locked Payment Gateway Secret Key Vault ────────────────

export const savePaymentSecretConfig = hubAdminOnCall<{
  paystackSecretKey?: string;
  provider?: string;
}>(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Authentication required.");
  }
  const actor = await assertStrictSuperAdmin({
    uid: request.auth.uid,
    token: request.auth.token as Record<string, unknown>,
  });
  const key = String(request.data?.paystackSecretKey ?? "").trim();
  if (!key || key.length < 12 || key.includes("•")) {
    throw new HttpsError("invalid-argument", "Enter a valid Paystack/OPay secret key.");
  }
  const masked =
    key.length > 8
      ? `${key.slice(0, 4)}••••••••${key.slice(-4)}`
      : "••••••••";

  // Strictly stored in `secure_secrets/payment_config`; NEVER logged to admin_audit_logs
  await db().doc("secure_secrets/payment_config").set(
    {
      paystackSecretKey: key,
      secretMasked: masked,
      provider: String(request.data?.provider ?? "paystack").trim().toLowerCase(),
      configured: true,
      updatedByUid: actor.uid,
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    },
    { merge: true }
  );

  return { success: true, configured: true, maskedPreview: masked };
});

export const getPaymentSecretStatus = hubAdminOnCall<Record<string, never>>(
  async (request) => {
    if (!request.auth) {
      throw new HttpsError("unauthenticated", "Authentication required.");
    }
    await assertStrictSuperAdmin({
      uid: request.auth.uid,
      token: request.auth.token as Record<string, unknown>,
    });
    const snap = await db().doc("secure_secrets/payment_config").get();
    const d = snap.data();
    const docKey =
      snap.exists &&
      typeof d?.paystackSecretKey === "string" &&
      !d.paystackSecretKey.includes("•")
        ? d.paystackSecretKey.trim()
        : "";
    const envKey = String(process.env.PAYSTACK_SECRET_KEY ?? "").trim();
    const effective = docKey || envKey;
    const maskedPreview =
      effective.length > 8
        ? `${effective.slice(0, 4)}••••••••${effective.slice(-4)}`
        : effective.length > 0
          ? "••••••••"
          : "";
    return {
      configured: effective.length > 0,
      maskedPreview,
      provider: String(d?.provider ?? "paystack"),
    };
  }
);
