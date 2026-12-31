import * as admin from "firebase-admin";
import { onDocumentUpdated } from "firebase-functions/v2/firestore";
import { HttpsError } from "firebase-functions/v2/https";

const db = () => admin.firestore();

export function nairaToKobo(naira: number): number {
  return Math.round(naira * 100);
}

/**
 * Pure, server-authoritative customer Sese Credits discount calculator.
 * Never trusts client-sent discount amounts: caps discount at min(baseFare, availableSeseCredits).
 *
 * Example: Trip Fare = ₦2,500, Bonus Credits = ₦500 ->
 *   originalFare = 2500, discountAmount = 500, amountToPay = 2000.
 */
export function computeCustomerCreditDiscount(params: {
  baseFare: number;
  availableSeseCredits: number;
  applyCredits: boolean;
}): { originalFare: number; discountAmount: number; amountToPay: number } {
  const originalFare = Math.max(0, Number(params.baseFare.toFixed(2)));
  if (!params.applyCredits || originalFare <= 0) {
    return { originalFare, discountAmount: 0, amountToPay: originalFare };
  }
  const usableCredits = Math.max(0, Number(params.availableSeseCredits.toFixed(2)));
  const discountAmount = Number(Math.min(originalFare, usableCredits).toFixed(2));
  const amountToPay = Number(Math.max(0, originalFare - discountAmount).toFixed(2));
  return { originalFare, discountAmount, amountToPay };
}

export interface FinancialMutationLog {
  tripId?: string;
  type: string;
  accountId: string;
  amountNaira: number;
  amountKobo: number;
  currency: string;
  stage?: string;
  actor?: string;
  role?: string;
  reason?: string;
  note?: string;
  timestamp: number;
  invariantsChecked?: boolean;
}

export function logFinancialMutation(log: FinancialMutationLog): void {
  console.log(`[FINANCIAL_MUTATION] ${JSON.stringify(log)}`);
}

export function persistFinancialAuditLogInTx(
  tx: admin.firestore.Transaction,
  log: FinancialMutationLog
): void {
  const docId = log.stage
    ? `${log.tripId}_${log.type}_${log.stage}`
    : `${log.tripId}_${log.type}`;
  const auditRef = db().collection("financial_audit_logs").doc(docId);
  tx.set(
    auditRef,
    {
      ...log,
      createdAt: admin.firestore.FieldValue.serverTimestamp(),
    },
    { merge: true }
  );
  logFinancialMutation(log);
}

export async function persistFinancialAuditLog(
  log: FinancialMutationLog
): Promise<void> {
  const docId = log.stage
    ? `${log.tripId}_${log.type}_${log.stage}`
    : `${log.tripId}_${log.type}`;
  await db()
    .collection("financial_audit_logs")
    .doc(docId)
    .set(
      {
        ...log,
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
      },
      { merge: true }
    );
  logFinancialMutation(log);
}

export interface TripTransitionLog {
  tripId: string;
  from: string;
  to: string;
  actor: string;
  role: string;
  reason?: string;
  timestamp: number;
}

export function logTripTransition(log: TripTransitionLog): void {
  console.log(`[TRIP_TRANSITION] ${JSON.stringify(log)}`);
}

export function persistTripChangeLogInTx(
  tx: admin.firestore.Transaction,
  log: TripTransitionLog
): void {
  const auditRef = db().collection("trip_transition_logs").doc();
  tx.set(auditRef, {
    ...log,
    createdAt: admin.firestore.FieldValue.serverTimestamp(),
  });
  logTripTransition(log);
}

export async function persistTripChangeLog(
  log: TripTransitionLog
): Promise<void> {
  await db().collection("trip_transition_logs").add({
    ...log,
    createdAt: admin.firestore.FieldValue.serverTimestamp(),
  });
  logTripTransition(log);
}

export async function closeTripCalls(tripId: string, reason: string): Promise<void> {
  if (!tripId) return;
  try {
    const firestore = db();
    const [metaSnap, directSnap] = await Promise.all([
      firestore
        .collection("calls")
        .where("metadata.tripId", "==", tripId)
        .where("status", "in", ["ringing", "connecting", "connected", "idle"])
        .get(),
      firestore
        .collection("calls")
        .where("tripId", "==", tripId)
        .where("status", "in", ["ringing", "connecting", "connected", "idle"])
        .get(),
    ]);

    const batch = firestore.batch();
    const seen = new Set<string>();

    for (const doc of [...metaSnap.docs, ...directSnap.docs]) {
      if (seen.has(doc.id)) continue;
      seen.add(doc.id);
      batch.update(doc.ref, {
        status: "ended",
        endedAt: admin.firestore.FieldValue.serverTimestamp(),
        endReason: reason,
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      });
    }

    if (seen.size > 0) {
      await batch.commit();
      console.log(`[closeTripCalls] Terminated ${seen.size} active call(s) for trip ${tripId} (${reason}).`);
    }
  } catch (e: any) {
    console.warn(`[closeTripCalls] Failed to terminate calls for trip ${tripId}: ${e?.message ?? e}`);
  }
}

export interface CancellationSettlementParams {
  tripId: string;
  cancelledBy: string;
  actorId: string;
  role: string;
  reason?: string;
  paidWaitingFee?: number;
  useCashSettlement?: boolean;
}

export interface CancellationSettlementResult {
  ok: boolean;
  alreadyCancelled?: boolean;
  status: string;
  paidWaitingFee: number;
  escrowRefunded: number;
  cashSettlementPending?: boolean;
}

export interface CommissionSplitResult {
  commissionAmount: number;
  bonusReferralSplitPercent: number;
  seseCreditSplitPercent: number;
  bonusShare: number;
  creditShare: number;
  newReferralBonusBalance: number;
  newSeseCredits: number;
  spilloverOccurred: boolean;
}

/**
 * Pure server-side commission split calculator (unit-tested):
 * - Rule A (referralBonusBalance >= targetBonusShare): deduct exact targetBonusShare
 *   from Referral/Bonus and remaining (C - bonusShare) from Sese Credits (even if 0 or negative).
 * - Rule B (0 < referralBonusBalance < targetBonusShare): drain Referral/Bonus to 0
 *   (never negative) and spill the shortfall onto Sese Credits.
 * - Rule C (referralBonusBalance <= 0): deduct 100% from Sese Credits.
 */
export function computeCommissionSplit(params: {
  commissionAmount: number;
  referralBonusBalance: number;
  seseCredits: number;
  bonusReferralCommissionSplitPercent: number;
}): CommissionSplitResult {
  const C = Math.max(0, Number(params.commissionAmount.toFixed(2)));
  const P = Math.max(
    0,
    Math.min(100, Number(params.bonusReferralCommissionSplitPercent))
  );
  const availBonus = Math.max(
    0,
    Number(params.referralBonusBalance.toFixed(2))
  );
  const curCredits = Number(params.seseCredits.toFixed(2));

  const targetBonusShare = Number(((C * P) / 100).toFixed(2));
  let bonusShare = 0;
  let spilloverOccurred = false;

  if (availBonus <= 0 || targetBonusShare <= 0) {
    bonusShare = 0;
  } else if (availBonus >= targetBonusShare) {
    bonusShare = targetBonusShare;
  } else {
    bonusShare = availBonus;
    spilloverOccurred = true;
  }

  const creditShare = Number((C - bonusShare).toFixed(2));
  const newReferralBonusBalance = Number((availBonus - bonusShare).toFixed(2));
  const newSeseCredits = Number((curCredits - creditShare).toFixed(2));

  return {
    commissionAmount: C,
    bonusReferralSplitPercent: P,
    seseCreditSplitPercent: Number((100 - P).toFixed(2)),
    bonusShare,
    creditShare,
    newReferralBonusBalance,
    newSeseCredits,
    spilloverOccurred,
  };
}

/**
 * Driver trip acceptance balance gate:
 * - Allow accepting trips whenever `referralBonusBalance > 0`, even if `seseCredits < 0`.
 * - Block only when `referralBonusBalance <= 0` AND `seseCredits < minWalletBalanceToOnline` (default 0).
 */
export function canDriverAcceptTripsByBalance(params: {
  seseCredits: number;
  referralBonusBalance: number;
  minWalletBalanceToOnline?: number;
}): boolean {
  const minBal =
    typeof params.minWalletBalanceToOnline === "number" &&
    Number.isFinite(params.minWalletBalanceToOnline)
      ? params.minWalletBalanceToOnline
      : 0;
  if (params.referralBonusBalance > 0) return true;
  return params.seseCredits >= minBal;
}

/**
 * Server-authoritative trip completion settlement.
 * Computes flat platform commission, debits commission from driver Sese Credits,
 * clears driver collected debt, releases customer card escrow, and marks trip settled.
 * ZERO streaks, ZERO bonuses, ZERO cashbacks, ZERO referral earnings.
 */
export async function handleTripCompletion(
  tripId: string,
  after: admin.firestore.DocumentData
): Promise<void> {
  const driverId: string = String(after["driver"]?.["driverId"] ?? after["driverId"] ?? "");
  if (!driverId) {
    console.warn(`handleTripCompletion[${tripId}]: no driverId, skipping completion settlement`);
    return;
  }

  const fareTiers: Array<{ tierId: string; fareAmount: number }> =
    Array.isArray(after["fareTiers"]) ? after["fareTiers"] : [];
  const selectedTiers: string[] = Array.isArray(after["selectedTiers"])
    ? after["selectedTiers"]
    : [];
  const matchedTier = fareTiers.find((t) =>
    selectedTiers.includes(t.tierId)
  );

  const baseFare: number = Number(
    after["base_trip_fare"] ??
      after["baseTripFare"] ??
      after["broadcast_fare"] ??
      after["broadcastFare"] ??
      after["baseFare"] ??
      after["proposedFare"] ??
      after["fareAmount"] ??
      matchedTier?.fareAmount ??
      fareTiers[0]?.fareAmount ??
      0
  );

  const recoveredDebt: number = Number(
    after["outstanding_debt"] ??
      after["outstandingDebt"] ??
      after["recoveredDebt"] ??
      after["paymentBreakdown"]?.["outstanding_debt"] ??
      after["paymentBreakdown"]?.["recoveredDebt"] ??
      after["outstandingBalanceIncluded"] ??
      0
  );

  const paymentMethod: string = String(
    after["paymentMethod"] ?? "cash"
  ).toLowerCase();

  if (baseFare <= 0) {
    console.warn(`handleTripCompletion[${tripId}]: baseFare=0, skipping`);
    return;
  }

  // Resolve driver data
  const driverSnap = await db().collection("drivers").doc(driverId).get();
  const driverData = driverSnap.exists ? driverSnap.data()! : {};

  // Resolve platform base commission rate & Hub-configurable commission split:
  let baseCommissionRate = 0.20;
  let bonusReferralCommissionSplitPercent = 50;
  try {
    const [globalSnap, refSnap, dispatchSnap, finSnap, platFinSnap] = await Promise.all([
      db().collection("system_configs").doc("global_default").get().catch(() => null),
      db().collection("system_config").doc("referral_settings").get().catch(() => null),
      db().collection("system_settings").doc("dispatch").get().catch(() => null),
      db().collection("system_configs").doc("financials").get().catch(() => null),
      db().collection("platformConfig").doc("financials").get().catch(() => null),
    ]);
    const streakCfg = (globalSnap?.exists
      ? (globalSnap.data()?.dailyStreakConfig as Record<string, unknown> | undefined)
      : undefined) ?? {};
    const refData = (refSnap?.exists ? refSnap.data() : {}) as Record<string, unknown>;
    const dData = (dispatchSnap?.exists ? dispatchSnap.data() : {}) as Record<string, unknown>;
    const finData = (finSnap?.exists ? finSnap.data() : {}) as Record<string, unknown>;
    const platFinData = (platFinSnap?.exists ? platFinSnap.data() : {}) as Record<string, unknown>;

    const rawSplit =
      finData["bonusReferralCommissionSplitPercent"] ??
      platFinData["bonusReferralCommissionSplitPercent"];
    if (typeof rawSplit === "number" && Number.isFinite(rawSplit)) {
      bonusReferralCommissionSplitPercent = Math.max(0, Math.min(100, rawSplit));
    }

    if (typeof streakCfg["baseCommissionRate"] === "number" && Number.isFinite(streakCfg["baseCommissionRate"] as number)) {
      const r = streakCfg["baseCommissionRate"] as number;
      baseCommissionRate = r > 1 ? r / 100 : r;
    } else if (typeof refData["platformBaseCommissionRate"] === "number" && Number.isFinite(refData["platformBaseCommissionRate"] as number)) {
      const r = refData["platformBaseCommissionRate"] as number;
      baseCommissionRate = r > 1 ? r / 100 : r;
    } else if (typeof dData["baseCommissionRate"] === "number") {
      baseCommissionRate = dData["baseCommissionRate"] as number;
    } else if (typeof dData["driverCommissionRate"] === "number") {
      baseCommissionRate = dData["driverCommissionRate"] as number;
    }
    baseCommissionRate = Math.min(0.5, Math.max(0, baseCommissionRate));
  } catch (e) {
    console.warn(`handleTripCompletion[${tripId}]: failed to read commission config: ${e}`);
  }

  const commissionAmount = Number((baseFare * baseCommissionRate).toFixed(2));
  const commissionDebitKobo = nairaToKobo(commissionAmount);

  const tripRef = db().collection("trips").doc(tripId);
  const driverWalletRef = db().collection("wallets").doc(driverId);
  const customerId = String(after["customerId"] ?? after["userId"] ?? "");
  const custWalletRef = customerId ? db().collection("wallets").doc(customerId) : null;
  const driverUserRef = db().collection("users").doc(driverId);
  const custUserRef = customerId ? db().collection("users").doc(customerId) : null;

  await db().runTransaction(async (tx) => {
    // 1. ALL READS FIRST
    const liveTripSnap = await tx.get(tripRef);
    if (!liveTripSnap.exists) {
      console.warn(`handleTripCompletion[${tripId}]: trip not found in transaction`);
      return;
    }
    const liveTrip = liveTripSnap.data()!;
    const orderCode =
      (liveTrip.orderCode as string | undefined) ||
      (liveTrip.displayOrderId as string | undefined) ||
      "";
    const orderDisplayLabel = orderCode || tripId;

    const tripStatus = String(liveTrip.status ?? "");
    if (tripStatus !== "COMPLETED") {
      console.warn(
        `handleTripCompletion[${tripId}]: status is '${tripStatus}', not 'COMPLETED'. Aborting settlement.`
      );
      return;
    }
    if (
      liveTrip.settlement?.settled === true ||
      liveTrip.settlement?.commissionSettled === true ||
      liveTrip.settlement?.cancellationSettled === true
    ) {
      console.log(`handleTripCompletion[${tripId}]: already settled or cancelled, skipping duplicate run`);
      return;
    }

    const settlementDocRef = db().collection("settlement_records").doc(`${tripId}_completed_settlement`);
    const settlementDocSnap = await tx.get(settlementDocRef);
    if (settlementDocSnap.exists) {
      console.log(`handleTripCompletion[${tripId}]: settlement record already exists, skipping duplicate run`);
      return;
    }

    const custWalletSnap = custWalletRef ? await tx.get(custWalletRef) : null;
    const driverWalletSnap = await tx.get(driverWalletRef);
    const driverUserSnap = await tx.get(driverUserRef);

    // 2. Platform Commission Split Debit (Referral / Bonus Balance + Sese Credits)
    const driverWalletData = driverWalletSnap.exists
      ? (driverWalletSnap.data() ?? {})
      : {};
    const driverUserData = driverUserSnap.exists
      ? (driverUserSnap.data() ?? {})
      : {};
    const currentReferralBonus =
      typeof driverWalletData.referralBalance === "number"
        ? driverWalletData.referralBalance
        : typeof driverUserData.referralBalance === "number"
          ? driverUserData.referralBalance
          : 0;
    const currentSeseCredits =
      typeof driverWalletData.seseCredits === "number"
        ? driverWalletData.seseCredits
        : 0;

    const commissionSplit = computeCommissionSplit({
      commissionAmount,
      referralBonusBalance: currentReferralBonus,
      seseCredits: currentSeseCredits,
      bonusReferralCommissionSplitPercent,
    });

    if (commissionDebitKobo > 0) {
      const walletDelta: Record<string, unknown> = {
        userId: driverId,
        currency: "NGN",
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      };
      if (commissionSplit.bonusShare > 0) {
        walletDelta.referralBalance = commissionSplit.newReferralBonusBalance;
      }
      if (commissionSplit.creditShare > 0) {
        walletDelta.seseCredits = admin.firestore.FieldValue.increment(
          -commissionSplit.creditShare
        );
      }
      tx.set(driverWalletRef, walletDelta, { merge: true });

      if (commissionSplit.bonusShare > 0) {
        tx.set(
          driverUserRef,
          {
            referralBalance: commissionSplit.newReferralBonusBalance,
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          },
          { merge: true }
        );
      }

      const driverSeqId = (driverData.sequentialId as string | undefined) || null;
      const nowServerTs = admin.firestore.FieldValue.serverTimestamp();
      const nowAuditMs = Date.now();

      if (commissionSplit.bonusShare > 0) {
        const bonusKobo = nairaToKobo(commissionSplit.bonusShare);
        const bonusNote = `Commission split (₦${commissionSplit.bonusShare.toFixed(0)} Referral/Bonus) for trip ${orderDisplayLabel}`;
        tx.set(
          driverWalletRef.collection("transactions").doc(`${tripId}_commission_bonus`),
          {
            type: "platform_commission_bonus",
            role: "driver",
            sequentialId: driverSeqId,
            userId: driverSeqId || driverId,
            uid: driverId,
            amount: -bonusKobo,
            amountKobo: -bonusKobo,
            amountNaira: -commissionSplit.bonusShare,
            tripId,
            ...(orderCode ? { orderCode, displayOrderId: orderCode } : {}),
            currency: "NGN",
            note: bonusNote,
            createdAt: nowServerTs,
          }
        );
        persistFinancialAuditLogInTx(tx, {
          tripId,
          type: "commission_referral_bonus",
          accountId: driverId,
          amountNaira: -commissionSplit.bonusShare,
          amountKobo: -bonusKobo,
          currency: "NGN",
          note: bonusNote,
          timestamp: nowAuditMs,
          stage: "completion",
        });
      }

      if (commissionSplit.creditShare > 0) {
        const creditKobo = nairaToKobo(commissionSplit.creditShare);
        const creditNote =
          commissionSplit.bonusShare > 0
            ? `Commission split (₦${commissionSplit.creditShare.toFixed(0)} Sese Credits) for trip ${orderDisplayLabel}`
            : `Platform commission (₦${commissionSplit.creditShare.toFixed(0)} Sese Credits) for trip ${orderDisplayLabel}`;
        tx.set(
          driverWalletRef.collection("transactions").doc(`${tripId}_commission`),
          {
            type: "platform_commission",
            role: "driver",
            sequentialId: driverSeqId,
            userId: driverSeqId || driverId,
            uid: driverId,
            amount: -creditKobo,
            amountKobo: -creditKobo,
            amountNaira: -commissionSplit.creditShare,
            tripId,
            ...(orderCode ? { orderCode, displayOrderId: orderCode } : {}),
            currency: "NGN",
            note: creditNote,
            createdAt: nowServerTs,
          }
        );
        persistFinancialAuditLogInTx(tx, {
          tripId,
          type: "commission",
          accountId: driverId,
          amountNaira: -commissionSplit.creditShare,
          amountKobo: -creditKobo,
          currency: "NGN",
          note: creditNote,
          timestamp: nowAuditMs,
          stage: "completion",
        });
      }
    }

    // 2b. Platform Discount Reimbursement to Driver (Atomic, Idempotent)
    // When a customer applied non-withdrawable Sese Credits (e.g. ₦500 off a ₦2,500 trip),
    // the customer pays ₦2,000 and the platform credits the ₦500 difference into the
    // driver's Sese Credits in this same atomic transaction so the driver receives full ₦2,500 value.
    const creditDiscountApplied = Math.max(
      0,
      Number(
        liveTrip.creditDiscountApplied ??
          liveTrip.seseCreditsDiscount ??
          after["creditDiscountApplied"] ??
          after["seseCreditsDiscount"] ??
          0
      )
    );
    const discountReimburseKobo = nairaToKobo(creditDiscountApplied);
    if (discountReimburseKobo > 0) {
      // Atomic debit of customer's non-withdrawable Sese Credits (idempotent per tripId)
      if (custWalletRef && custWalletSnap) {
        const custDebitTxRef = custWalletRef
          .collection("transactions")
          .doc(`${tripId}_welcome_bonus_discount`);
        const liveCustCredits =
          typeof custWalletSnap.data()?.seseCredits === "number"
            ? (custWalletSnap.data()!.seseCredits as number)
            : 0;
        const actualCustDebit = Math.min(
          creditDiscountApplied,
          Math.max(0, liveCustCredits)
        );
        if (actualCustDebit > 0) {
          tx.set(
            custWalletRef,
            {
              userId: customerId,
              seseCredits: admin.firestore.FieldValue.increment(-actualCustDebit),
              currency: "NGN",
              updatedAt: admin.firestore.FieldValue.serverTimestamp(),
            },
            { merge: true }
          );
          const custDebitKobo = nairaToKobo(actualCustDebit);
          tx.set(custDebitTxRef, {
            type: "welcome_bonus_discount",
            role: "customer",
            uid: customerId,
            userId: customerId,
            amount: -custDebitKobo,
            amountKobo: -custDebitKobo,
            amountNaira: -actualCustDebit,
            tripId,
            ...(orderCode ? { orderCode, displayOrderId: orderCode } : {}),
            currency: "NGN",
            note: `Sese Credits discount applied to trip ${orderDisplayLabel}`,
            createdAt: admin.firestore.FieldValue.serverTimestamp(),
          });
        }
      }
      tx.set(
        driverWalletRef,
        {
          userId: driverId,
          seseCredits: admin.firestore.FieldValue.increment(creditDiscountApplied),
          currency: "NGN",
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );

      const driverSeqId = (driverData.sequentialId as string | undefined) || null;
      const reimburseTxRef = driverWalletRef
        .collection("transactions")
        .doc(`${tripId}_platform_discount_reimbursement`);
      tx.set(reimburseTxRef, {
        type: "platform_discount_reimbursement",
        role: "driver",
        sequentialId: driverSeqId,
        userId: driverSeqId || driverId,
        uid: driverId,
        amount: discountReimburseKobo,
        amountKobo: discountReimburseKobo,
        amountNaira: creditDiscountApplied,
        tripId,
        ...(orderCode ? { orderCode, displayOrderId: orderCode } : {}),
        currency: "NGN",
        note: `Platform reimbursement for customer credit discount on trip ${orderDisplayLabel}`,
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
      });

      persistFinancialAuditLogInTx(tx, {
        tripId,
        type: "platform_discount_reimbursement",
        accountId: driverId,
        amountNaira: creditDiscountApplied,
        amountKobo: discountReimburseKobo,
        currency: "NGN",
        note: `Platform reimbursement for ₦${creditDiscountApplied} customer credit discount on trip ${tripId}`,
        timestamp: Date.now(),
        stage: "completion",
      });
    }

    // 3. Platform Debt Settlement (Driver debited if collected in cash)
    const liveCashToCollect = Number(liveTrip.cashToCollect ?? after["cashToCollect"] ?? 0);
    const liveRecoveredDebt = Number(
      liveTrip.outstanding_debt ??
      liveTrip.outstandingDebt ??
      liveTrip.recoveredDebt ??
      liveTrip.paymentBreakdown?.outstanding_debt ??
      liveTrip.paymentBreakdown?.recoveredDebt ??
      recoveredDebt
    );
    const recoveredDebtKobo = nairaToKobo(liveRecoveredDebt);
    if (recoveredDebtKobo > 0 && (paymentMethod === "cash" || liveCashToCollect > 0)) {
      tx.set(
        driverWalletRef,
        {
          userId: driverId,
          seseCredits: admin.firestore.FieldValue.increment(-liveRecoveredDebt),
          currency: "NGN",
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );

      const debtDebitTxRef = driverWalletRef
        .collection("transactions")
        .doc(`${tripId}_recovered_debt_debit`);
      tx.set(debtDebitTxRef, {
        type: "recovered_debt_debit",
        role: "driver",
        amount: -recoveredDebtKobo,
        amountKobo: -recoveredDebtKobo,
        amountNaira: -liveRecoveredDebt,
        tripId,
        currency: "NGN",
        note: `Platform debt collected in cash from customer on trip ${tripId}`,
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
      });

      persistFinancialAuditLogInTx(tx, {
        tripId,
        type: "recovered_debt_debit",
        accountId: driverId,
        amountNaira: -liveRecoveredDebt,
        amountKobo: -recoveredDebtKobo,
        currency: "NGN",
        note: `Driver debited for platform debt collected in cash on trip ${tripId}`,
        timestamp: Date.now(),
        stage: "completion",
      });

      if (custWalletRef) {
        // Only clear negative seseCredits on the wallet if the customer actually holds
        // negative credit debt; do not inflate positive driver seseCredits when debt
        // was tracked solely on users/{customerId}.outstandingNegativeBalance.
        const custCredits =
          custWalletSnap?.exists && typeof custWalletSnap.data()?.seseCredits === "number"
            ? Number(custWalletSnap.data()!.seseCredits)
            : 0;
        if (custCredits < 0) {
          const restoreAmount = Math.min(liveRecoveredDebt, Math.abs(custCredits));
          tx.set(
            custWalletRef,
            {
              userId: customerId,
              seseCredits: admin.firestore.FieldValue.increment(restoreAmount),
              currency: "NGN",
              updatedAt: admin.firestore.FieldValue.serverTimestamp(),
            },
            { merge: true }
          );
        }

        const custDebtCreditTxRef = custWalletRef
          .collection("transactions")
          .doc(`${tripId}_debt_settled`);
        tx.set(custDebtCreditTxRef, {
          type: "debt_settled_cash",
          role: "customer",
          amount: recoveredDebtKobo,
          amountKobo: recoveredDebtKobo,
          amountNaira: liveRecoveredDebt,
          tripId,
          currency: "NGN",
          note: `Outstanding debt settled via cash payment to driver on trip ${tripId}`,
          createdAt: admin.firestore.FieldValue.serverTimestamp(),
        });
      }

      if (custUserRef) {
        tx.set(
          custUserRef,
          { outstandingNegativeBalance: 0 },
          { merge: true }
        );
      }
    }

    // 4. Atomically increment completedTrips
    tx.set(
      driverUserRef,
      { completedTrips: admin.firestore.FieldValue.increment(1) },
      { merge: true }
    );
    if (custUserRef) {
      tx.set(
        custUserRef,
        { completedTrips: admin.firestore.FieldValue.increment(1) },
        { merge: true }
      );
    }

    // 5. Settle Trip Wallet Escrow & Credit Driver if Card Payment
    const walletCoverage = Number(
      liveTrip.walletCoverageAmount ??
      liveTrip.paymentBreakdown?.walletCoverageAmount ??
      after["walletCoverageAmount"] ??
      0
    );
    if (walletCoverage > 0 && !liveTrip.walletSettledAt) {
      const coverageKobo = nairaToKobo(walletCoverage);
      const custWData = custWalletSnap?.exists ? custWalletSnap.data()! : {};
      const currentCustEscrow = Number(custWData["escrowBalance"] ?? walletCoverage);
      const newCustEscrow = Math.max(0, currentCustEscrow - walletCoverage);

      if (custWalletRef) {
        tx.set(
          custWalletRef,
          {
            escrowBalance: newCustEscrow,
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          },
          { merge: true }
        );

        tx.set(custWalletRef.collection("transactions").doc(`${tripId}_payment`), {
          type: "trip_payment",
          role: "customer",
          amountNaira: -walletCoverage,
          amountKobo: -coverageKobo,
          amount: -coverageKobo,
          tripId,
          ...(orderCode ? { orderCode, displayOrderId: orderCode } : {}),
          currency: "NGN",
          note: `Payment for trip ${orderDisplayLabel}`,
          createdAt: admin.firestore.FieldValue.serverTimestamp(),
        });

        persistFinancialAuditLogInTx(tx, {
          tripId,
          type: "wallet_settlement_customer_debit",
          accountId: customerId,
          amountNaira: -walletCoverage,
          amountKobo: -coverageKobo,
          currency: "NGN",
          note: `Customer trip payment settled for trip ${tripId}`,
          timestamp: Date.now(),
          stage: "completion",
        });
      }

      tx.set(
        driverWalletRef,
        {
          userId: driverId,
          seseCredits: admin.firestore.FieldValue.increment(walletCoverage),
          currency: "NGN",
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );

      tx.set(driverWalletRef.collection("transactions").doc(`${tripId}_wallet_settlement`), {
        type: "trip_wallet_settlement",
        role: "driver",
        amountNaira: walletCoverage,
        amountKobo: coverageKobo,
        amount: coverageKobo,
        tripId,
        ...(orderCode ? { orderCode, displayOrderId: orderCode } : {}),
        currency: "NGN",
        note: `Wallet fare portion credited for trip ${orderDisplayLabel}`,
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
      });

      persistFinancialAuditLogInTx(tx, {
        tripId,
        type: "wallet_settlement_driver_credit",
        accountId: driverId,
        amountNaira: walletCoverage,
        amountKobo: coverageKobo,
        currency: "NGN",
        note: `Driver fare credited for trip ${tripId}`,
        timestamp: Date.now(),
        stage: "completion",
      });
    }

    // 6. Canonical Trip Settlement Metadata
    const tripUpdate: Record<string, any> = {
      "settlement.settled": true,
      "settlement.commissionRate": baseCommissionRate,
      "settlement.commissionAmount": commissionAmount,
      "settlement.commissionBonusShare": commissionSplit.bonusShare,
      "settlement.commissionCreditShare": commissionSplit.creditShare,
      "settlement.commissionSplitPercent":
        commissionSplit.bonusReferralSplitPercent,
      "settlement.commissionSpillover": commissionSplit.spilloverOccurred,
      "settlement.commissionSettled": true,
      "settlement.commissionSettledAt": admin.firestore.FieldValue.serverTimestamp(),
      "settlement.settledAt": admin.firestore.FieldValue.serverTimestamp(),
      "settlement.walletSettled": true,
      walletSettledAt: admin.firestore.FieldValue.serverTimestamp(),
      "paymentBreakdown.walletSettled": true,
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    };
    if (!liveTrip.completedAt && !after["completedAt"]) {
      tripUpdate["completedAt"] = admin.firestore.FieldValue.serverTimestamp();
    }
    tx.update(tripRef, tripUpdate);

    tx.set(settlementDocRef, {
      tripId,
      driverId,
      customerId,
      baseFare,
      commissionAmount,
      commissionDebitKobo,
      commissionBonusShare: commissionSplit.bonusShare,
      commissionCreditShare: commissionSplit.creditShare,
      commissionSplitPercent: commissionSplit.bonusReferralSplitPercent,
      commissionSpillover: commissionSplit.spilloverOccurred,
      recoveredDebt,
      paymentMethod,
      settledAt: admin.firestore.FieldValue.serverTimestamp(),
      createdAt: admin.firestore.FieldValue.serverTimestamp(),
    });

    tx.set(
      db().collection("driver_status").doc(driverId),
      {
        activeTripId: null,
        activeTripStatus: null,
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      },
      { merge: true }
    );

    persistTripChangeLogInTx(tx, {
      tripId,
      from: String(liveTrip.status ?? "IN_PROGRESS"),
      to: "COMPLETED",
      actor: driverId,
      role: "driver",
      reason: "trip_completed_settled",
      timestamp: Date.now(),
    });
  });

  console.log(
    `handleTripCompletion[${tripId}] driver=${driverId} fare=${baseFare} commission=${commissionAmount}`
  );

  try {
    await processTripReferralAccumulation(tripId, after);
  } catch (e) {
    console.warn(`handleTripCompletion[${tripId}]: referral accumulation warning: ${e}`);
  }
}

/**
 * 1% Referral Credit Accumulation on Completed Trips.
 * Checks if passenger or driver was referred by a valid referrerId.
 * Verifies referral is within active duration window:
 *   - standardReferralDurationDays (default 365) for regular users
 *   - adminReferralDurationDays (default 548) for Hub Admins/Staff
 * Atomically credits 1% (configured referralCommissionPercent) of base fare into referrer's referralBalance,
 * keyed idempotently by `${tripId}_referral_credit_${role}` so it can never credit twice.
 */
export async function processTripReferralAccumulation(
  tripId: string,
  after: admin.firestore.DocumentData
): Promise<void> {
  const baseFare = Number(
    after["base_trip_fare"] ??
      after["baseTripFare"] ??
      after["broadcast_fare"] ??
      after["broadcastFare"] ??
      after["baseFare"] ??
      after["proposedFare"] ??
      after["fareAmount"] ??
      0
  );
  if (baseFare <= 0) return;

  // 1. Fetch dispatch settings
  let referralCommissionPercent = 1.0;
  let standardReferralDurationDays = 365;
  let adminReferralDurationDays = 548;

  try {
    const dispatchSnap = await db().collection("system_settings").doc("dispatch").get();
    if (dispatchSnap.exists) {
      const dData = dispatchSnap.data()!;
      if (typeof dData["referralCommissionPercent"] === "number") {
        referralCommissionPercent = dData["referralCommissionPercent"];
      }
      if (typeof dData["standardReferralDurationDays"] === "number") {
        standardReferralDurationDays = dData["standardReferralDurationDays"];
      }
      if (typeof dData["adminReferralDurationDays"] === "number") {
        adminReferralDurationDays = dData["adminReferralDurationDays"];
      }
    }
  } catch (e) {
    console.warn(`processTripReferralAccumulation[${tripId}]: failed to read dispatch config: ${e}`);
  }

  if (referralCommissionPercent <= 0) return;

  const creditAmountNaira = Number(((baseFare * referralCommissionPercent) / 100).toFixed(2));
  const creditAmountKobo = nairaToKobo(creditAmountNaira);
  if (creditAmountNaira <= 0 || creditAmountKobo <= 0) return;

  const customerId = String(after["customerId"] ?? after["userId"] ?? "");
  const driverId = String(after["driver"]?.["driverId"] ?? after["driverId"] ?? "");

  const actors = [
    { refereeId: customerId, collection: "users", role: "customer" },
    { refereeId: driverId, collection: "drivers", role: "driver" },
  ];

  for (const { refereeId, collection, role } of actors) {
    if (!refereeId) continue;

    try {
      let refereeSnap = await db().collection(collection).doc(refereeId).get();
      if (!refereeSnap.exists) {
        const altCollection = collection === "users" ? "drivers" : "users";
        refereeSnap = await db().collection(altCollection).doc(refereeId).get();
      }
      if (!refereeSnap.exists) continue;

      const refereeData = refereeSnap.data()!;
      const rawReferredBy = String(
        refereeData.referredBy ??
          refereeData.referrerId ??
          refereeData.referred_by_code ??
          ""
      ).trim();
      if (!rawReferredBy) continue;

      let referrerId = "";
      const normalizedRef = rawReferredBy.toUpperCase();
      // 1. Resolve via official verified Member ID index (unique_sequential_ids/{SC0001|SD0001|SH0001})
      const seqSnap = await db().collection("unique_sequential_ids").doc(normalizedRef).get();
      if (seqSnap.exists) {
        referrerId = String(seqSnap.data()?.ownerUid ?? "").trim();
      }
      // 2. Fallback: query users / drivers by sequentialId directly
      if (!referrerId) {
        const uQuery = await db().collection("users").where("sequentialId", "==", normalizedRef).limit(1).get();
        if (!uQuery.empty) {
          referrerId = uQuery.docs[0].id;
        }
      }
      if (!referrerId) {
        const dQuery = await db().collection("drivers").where("sequentialId", "==", normalizedRef).limit(1).get();
        if (!dQuery.empty) {
          referrerId = dQuery.docs[0].id;
        }
      }
      // 3. Fallback: direct UID (if already stored as UID)
      if (!referrerId) {
        referrerId = rawReferredBy;
      }

      if (!referrerId || referrerId === refereeId) continue;

      let referrerSnap = await db().collection("users").doc(referrerId).get();
      let referrerColl = "users";
      if (!referrerSnap.exists) {
        referrerSnap = await db().collection("drivers").doc(referrerId).get();
        referrerColl = "drivers";
      }
      if (!referrerSnap.exists) continue;

      const referrerData = referrerSnap.data()!;

      const referrerRoleStr = String(referrerData.role ?? "").toLowerCase();
      const isHubAdminOrStaff =
        ["admin", "hub_admin", "operations_admin", "hub_staff", "super_admin", "dispatch_operations"].includes(referrerRoleStr) ||
        referrerData.isHubStaff === true ||
        referrerData.isAdmin === true;

      const maxDays = isHubAdminOrStaff ? adminReferralDurationDays : standardReferralDurationDays;

      let refereeSignupMs = Date.now();
      const rawSignup = refereeData.referralSignupAt ?? refereeData.createdAt;
      if (rawSignup) {
        if (typeof rawSignup.toMillis === "function") {
          refereeSignupMs = rawSignup.toMillis();
        } else if (typeof rawSignup === "number") {
          refereeSignupMs = rawSignup;
        } else if (rawSignup instanceof Date) {
          refereeSignupMs = rawSignup.getTime();
        }
      }

      const ageInDays = (Date.now() - refereeSignupMs) / (1000 * 60 * 60 * 24);
      if (ageInDays > maxDays) {
        console.log(`processTripReferralAccumulation[${tripId}]: referral from ${refereeId} to ${referrerId} expired (${ageInDays.toFixed(1)} days > ${maxDays} days)`);
        continue;
      }

      const txId = `${tripId}_referral_credit_${role}`;
      const referrerWalletRef = db().collection("wallets").doc(referrerId);
      const txRef = referrerWalletRef.collection("transactions").doc(txId);

      await db().runTransaction(async (tx) => {
        const txSnap = await tx.get(txRef);
        if (txSnap.exists) {
          console.log(`processTripReferralAccumulation[${tripId}]: tx ${txId} already processed, skipping`);
          return;
        }

        const isDriverReferrer = referrerColl === "drivers" || String(referrerData.role ?? "").toLowerCase() === "driver";
        tx.set(
          referrerWalletRef,
          {
            userId: referrerId,
            referralBalance: admin.firestore.FieldValue.increment(creditAmountNaira),
            currency: "NGN",
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          },
          { merge: true }
        );

        tx.set(txRef, {
          type: "referral_credit",
          role: isDriverReferrer ? "driver" : "customer",
          amount: creditAmountKobo,
          amountKobo: creditAmountKobo,
          amountNaira: creditAmountNaira,
          tripId,
          refereeId,
          currency: "NGN",
          note: `${referralCommissionPercent}% Referral credit earned from completed trip ${tripId}`,
          createdAt: admin.firestore.FieldValue.serverTimestamp(),
        });

        const profileRef = db().collection(referrerColl).doc(referrerId);
        tx.set(
          profileRef,
          {
            referralBalance: admin.firestore.FieldValue.increment(creditAmountNaira),
            totalReferralCreditsEarned: admin.firestore.FieldValue.increment(creditAmountNaira),
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          },
          { merge: true }
        );

        // Mirror tracking stats to referrals subcollection
        const refTrackPayload = {
          totalEarnedNaira: admin.firestore.FieldValue.increment(creditAmountNaira),
          completedTrips: admin.firestore.FieldValue.increment(1),
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        };
        tx.set(
          db().collection("users").doc(referrerId).collection("referrals").doc(refereeId),
          refTrackPayload,
          { merge: true }
        );
        tx.set(
          db().collection("drivers").doc(referrerId).collection("referrals").doc(refereeId),
          refTrackPayload,
          { merge: true }
        );

        persistFinancialAuditLogInTx(tx, {
          tripId,
          type: "referral_credit",
          accountId: referrerId,
          amountNaira: creditAmountNaira,
          amountKobo: creditAmountKobo,
          currency: "NGN",
          note: `${referralCommissionPercent}% Referral credit earned from completed trip ${tripId}`,
          timestamp: Date.now(),
          stage: "completion",
        });
      });

      console.log(`processTripReferralAccumulation[${tripId}] credited ${creditAmountNaira} NGN to referrer ${referrerId}`);
    } catch (err) {
      console.warn(`processTripReferralAccumulation[${tripId}] error for ${refereeId}:`, err);
    }
  }
}

/**
 * Server-authoritative cancellation settlement.
 * Releases escrow holds, settles waiting fees, and marks cancellation.
 */
export async function handleTripCancellationSettlement(
  params: CancellationSettlementParams
): Promise<CancellationSettlementResult> {
  const { tripId, cancelledBy, actorId, role, reason, paidWaitingFee, useCashSettlement } = params;
  const tripRef = db().collection("trips").doc(tripId);

  return await db().runTransaction(async (tx) => {
    // 1. ALL READS FIRST
    const tripSnap = await tx.get(tripRef);
    if (!tripSnap.exists) {
      throw new HttpsError("not-found", `Trip ${tripId} not found.`);
    }
    const trip = tripSnap.data()!;
    const currentStatus = String(trip.status ?? "");

    if (
      currentStatus === "COMPLETED" ||
      trip.settlement?.commissionSettled === true ||
      (trip.settlement?.settled === true && !trip.settlement?.cancellationSettled)
    ) {
      throw new HttpsError("failed-precondition", "Cannot cancel an already completed or settled trip.");
    }

    if (
      (currentStatus === "CANCELLED" ||
       currentStatus === "CANCELLED_BY_CUSTOMER" ||
       currentStatus === "CANCELLED_BY_DRIVER" ||
       currentStatus === "CANCELLED_WAITING_CASH_SETTLEMENT") &&
      trip.settlement?.cancellationSettled === true
    ) {
      return {
        ok: true,
        alreadyCancelled: true,
        status: currentStatus,
        paidWaitingFee: Number(trip.paidWaitingFee ?? 0),
        escrowRefunded: 0,
        cashSettlementPending: currentStatus === "CANCELLED_WAITING_CASH_SETTLEMENT",
      };
    }

    const customerId = String(trip.customerId ?? trip.userId ?? "");
    const driverId = String(trip.driver?.driverId ?? trip.driverId ?? "");
    const orderCode =
      (trip.orderCode as string | undefined) ||
      (trip.displayOrderId as string | undefined) ||
      "";
    const orderDisplayLabel = orderCode || tripId;
    const custWalletRef = customerId ? db().collection("wallets").doc(customerId) : null;
    const driverWalletRef = driverId ? db().collection("wallets").doc(driverId) : null;
    const custUserRef = customerId ? db().collection("users").doc(customerId) : null;

    const custWalletSnap = custWalletRef ? await tx.get(custWalletRef) : null;
    if (driverWalletRef) await tx.get(driverWalletRef);
    const custUserSnap = custUserRef ? await tx.get(custUserRef) : null;

    // 2. FINANCIAL CALCULATIONS & INVARIANT CHECKS
    const walletCoverage = Number(
      trip.walletCoverageAmount ??
      trip.paymentBreakdown?.walletCoverageAmount ??
      0
    );
    const isEscrowLocked = trip.escrowLocked !== false && !trip.escrowRefundedAt;
    const currentCustEscrow = Number(custWalletSnap?.data()?.escrowBalance ?? walletCoverage);
    const refundAmount = (isEscrowLocked && walletCoverage > 0) ? walletCoverage : 0;
    const newCustEscrow = Math.max(0, currentCustEscrow - refundAmount);

    const waitingFee = Math.max(0, Number(paidWaitingFee ?? 0));
    const isCashWaiting = useCashSettlement === true && waitingFee > 0;
    const targetStatus = isCashWaiting
      ? "CANCELLED_WAITING_CASH_SETTLEMENT"
      : "CANCELLED";

    // 3. ATOMIC WRITES
    // Waiting Fee Settlement (if not cash)
    if (waitingFee > 0 && !isCashWaiting && custWalletRef && driverWalletRef) {
      const feeKobo = nairaToKobo(waitingFee);
      const wData = custWalletSnap?.exists ? custWalletSnap.data()! : {};
      const uData = custUserSnap?.exists ? custUserSnap.data()! : {};
      const currentBalance = typeof wData.seseCredits === "number" ? wData.seseCredits : 0;
      const isTrustedCustomer = Number(uData.completedTripCount ?? 0) >= 5;

      if (currentBalance < waitingFee && !isTrustedCustomer) {
        throw new HttpsError(
          "failed-precondition",
          `INSUFFICIENT_FUNDS: Your wallet balance (₦${currentBalance}) is insufficient for the ₦${waitingFee} paid waiting fee.`
        );
      }

      if (currentBalance >= waitingFee) {
        tx.set(
          custWalletRef,
          {
            userId: customerId,
            seseCredits: admin.firestore.FieldValue.increment(-waitingFee),
            currency: "NGN",
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          },
          { merge: true }
        );
        tx.set(
          custWalletRef.collection("transactions").doc(`${tripId}_waiting_fee_paid`),
          {
            type: "waiting_fee_paid",
            role: "customer",
            amountNaira: -waitingFee,
            amountKobo: -feeKobo,
            amount: -feeKobo,
            tripId,
            currency: "NGN",
            note: `Paid waiting fee for trip ${tripId}`,
            createdAt: admin.firestore.FieldValue.serverTimestamp(),
          }
        );
      } else {
        const shortage = waitingFee - Math.max(0, currentBalance);
        if (custUserRef) {
          tx.set(
            custUserRef,
            { outstandingNegativeBalance: admin.firestore.FieldValue.increment(shortage) },
            { merge: true }
          );
        }
        if (currentBalance > 0) {
          tx.set(
            custWalletRef,
            {
              userId: customerId,
              seseCredits: 0,
              currency: "NGN",
              updatedAt: admin.firestore.FieldValue.serverTimestamp(),
            },
            { merge: true }
          );
          tx.set(
            custWalletRef.collection("transactions").doc(`${tripId}_waiting_fee_paid`),
            {
              type: "waiting_fee_paid",
              role: "customer",
              amountNaira: -currentBalance,
              amountKobo: -nairaToKobo(currentBalance),
              amount: -nairaToKobo(currentBalance),
              tripId,
              currency: "NGN",
              note: `Partial waiting fee paid for trip ${tripId}`,
              createdAt: admin.firestore.FieldValue.serverTimestamp(),
            }
          );
        }
      }

      tx.set(
        driverWalletRef,
        {
          userId: driverId,
          seseCredits: admin.firestore.FieldValue.increment(waitingFee),
          currency: "NGN",
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );
      tx.set(
        driverWalletRef.collection("transactions").doc(`${tripId}_waiting_fee_credited`),
        {
          type: "waiting_fee_credited",
          role: "driver",
          amountNaira: waitingFee,
          amountKobo: feeKobo,
          amount: feeKobo,
          tripId,
          currency: "NGN",
          note: `Paid waiting fee credited for trip ${tripId}`,
          createdAt: admin.firestore.FieldValue.serverTimestamp(),
        }
      );

      persistFinancialAuditLogInTx(tx, {
        tripId,
        type: "waiting_fee_paid",
        accountId: customerId,
        amountNaira: -waitingFee,
        amountKobo: -feeKobo,
        currency: "NGN",
        actor: actorId,
        role,
        reason,
        timestamp: Date.now(),
        stage: "cancellation",
      });
      persistFinancialAuditLogInTx(tx, {
        tripId,
        type: "waiting_fee_credited",
        accountId: driverId,
        amountNaira: waitingFee,
        amountKobo: feeKobo,
        currency: "NGN",
        actor: actorId,
        role,
        reason,
        timestamp: Date.now(),
        stage: "cancellation",
      });
    }

    // Escrow refund execution
    if (refundAmount > 0 && custWalletRef) {
      const coverageKobo = nairaToKobo(refundAmount);
      tx.set(
        custWalletRef,
        {
          userId: customerId,
          seseCredits: admin.firestore.FieldValue.increment(refundAmount),
          escrowBalance: newCustEscrow,
          currency: "NGN",
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );
      tx.set(
        custWalletRef.collection("transactions").doc(`${tripId}_escrow_refund`),
        {
          type: "trip_escrow_refund",
          role: "customer",
          amountNaira: refundAmount,
          amountKobo: coverageKobo,
          amount: coverageKobo,
          tripId,
          ...(orderCode ? { orderCode, displayOrderId: orderCode } : {}),
          currency: "NGN",
          note: `Escrow hold released for cancelled trip ${orderDisplayLabel}`,
          createdAt: admin.firestore.FieldValue.serverTimestamp(),
        }
      );
      persistFinancialAuditLogInTx(tx, {
        tripId,
        type: "escrow_refund",
        accountId: customerId,
        amountNaira: refundAmount,
        amountKobo: coverageKobo,
        currency: "NGN",
        actor: actorId,
        role,
        reason,
        timestamp: Date.now(),
        stage: "cancellation",
      });
    }

    // Update trip document
    const tripUpdates: Record<string, any> = {
      status: targetStatus,
      cancellationSource: cancelledBy,
      cancellationReason: reason,
      escrowLocked: false,
      escrowRefundedAt: admin.firestore.FieldValue.serverTimestamp(),
      "settlement.cancellationSettled": true,
      "settlement.settled": true,
      "settlement.settledAt": admin.firestore.FieldValue.serverTimestamp(),
      paidWaitingFee: waitingFee,
      pendingCashFee: isCashWaiting ? waitingFee : 0,
      pingDriverId: null,
      pingDriverIds: [],
      pingExpiresAt: null,
      tierExpiresAt: null,
      statusHistory: admin.firestore.FieldValue.arrayUnion({
        from: currentStatus,
        to: targetStatus,
        actor: actorId,
        role,
        reason,
        timestamp: Date.now(),
      }),
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    };

    if (driverId) {
      tx.set(
        db().collection("driver_status").doc(driverId),
        {
          activeTripId: null,
          activeTripStatus: null,
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );
    }

    tx.update(tripRef, tripUpdates);

    persistTripChangeLogInTx(tx, {
      tripId,
      from: currentStatus,
      to: targetStatus,
      actor: actorId,
      role,
      reason,
      timestamp: Date.now(),
    });

    return {
      ok: true,
      status: targetStatus,
      paidWaitingFee: waitingFee,
      escrowRefunded: refundAmount,
      cashSettlementPending: isCashWaiting,
    };
  });
}

/**
 * Firestore trigger: fires when a trip transitions to COMPLETED.
 */
export const onTripCompleted = onDocumentUpdated(
  "trips/{tripId}",
  async (event) => {
    const before = event.data?.before?.data();
    const after = event.data?.after?.data();
    if (!before || !after) return;

    if (before["status"] === "COMPLETED" || after["status"] !== "COMPLETED") {
      return;
    }

    const tripId = event.params.tripId;
    await Promise.all([
      handleTripCompletion(tripId, after),
      closeTripCalls(tripId, "trip_completed"),
    ]);
  }
);

/**
 * Firestore trigger: fires when a trip transitions to CANCELLED.
 */
export const onTripCancelled = onDocumentUpdated(
  "trips/{tripId}",
  async (event) => {
    const before = event.data?.before?.data();
    const after = event.data?.after?.data();
    if (!before || !after) return;

    if (before["status"] === "CANCELLED" || after["status"] !== "CANCELLED") {
      return;
    }

    const tripId = event.params.tripId;
    closeTripCalls(tripId, "trip_cancelled").catch((e: any) =>
      console.warn(`[onTripCancelled] closeTripCalls error for ${tripId}:`, e)
    );
  }
);
