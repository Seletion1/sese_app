import * as admin from "firebase-admin";
import { HttpsError } from "firebase-functions/v2/https";
import { guardedOnCall, requireAccountActive } from "./accountGuard";
import { nairaToKobo, persistFinancialAuditLogInTx } from "./tripSettlement";

const db = () => admin.firestore();

/**
 * Hub-editable bonus configuration stored inside the existing
 * `system_configs/financials` document (NGN base currency, converted
 * dynamically via the existing Exchange Rate API for all countries).
 */
export interface WelcomeBonusConfig {
  welcomeBonusDriver: number;
  welcomeBonusCustomer: number;
  referralInstantBonusReferrer: number;
  referralInstantBonusCustomer: number;
  referralInstantBonusDriver: number;
  referralBonusReplacesWelcome: boolean;
}

export const DEFAULT_WELCOME_BONUS_CONFIG: WelcomeBonusConfig = {
  welcomeBonusDriver: 1000,
  welcomeBonusCustomer: 500,
  referralInstantBonusReferrer: 500,
  referralInstantBonusCustomer: 500,
  referralInstantBonusDriver: 500,
  referralBonusReplacesWelcome: true,
};

function nonNegNum(raw: unknown, fallback: number): number {
  const n = typeof raw === "number" ? raw : Number(raw);
  if (!Number.isFinite(n) || n < 0) return fallback;
  return Number(n.toFixed(2));
}

export function parseWelcomeBonusConfig(
  raw: Record<string, unknown> | undefined | null
): WelcomeBonusConfig {
  const m = raw ?? {};
  return {
    welcomeBonusDriver: nonNegNum(m.welcomeBonusDriver, 1000),
    welcomeBonusCustomer: nonNegNum(m.welcomeBonusCustomer, 500),
    referralInstantBonusReferrer: nonNegNum(m.referralInstantBonusReferrer, 500),
    referralInstantBonusCustomer: nonNegNum(m.referralInstantBonusCustomer, 500),
    referralInstantBonusDriver: nonNegNum(m.referralInstantBonusDriver, 500),
    referralBonusReplacesWelcome: m.referralBonusReplacesWelcome !== false,
  };
}

export async function getWelcomeBonusConfig(): Promise<WelcomeBonusConfig> {
  try {
    const snap = await db().collection("system_configs").doc("financials").get();
    if (!snap.exists) return { ...DEFAULT_WELCOME_BONUS_CONFIG };
    return parseWelcomeBonusConfig(snap.data() as Record<string, unknown>);
  } catch {
    return { ...DEFAULT_WELCOME_BONUS_CONFIG };
  }
}

export interface ComputedSignupBonuses {
  recipientAmountNaira: number;
  recipientType: "welcome_bonus" | "referral_instant_bonus";
  referrerAmountNaira: number;
}

/**
 * Pure, deterministic bonus calculator (unit-testable):
 * - Direct signup: `welcomeBonusDriver` (₦1,000) or `welcomeBonusCustomer` (₦500).
 * - Referred signup:
 *   - Referrer gets `referralInstantBonusReferrer` (₦500).
 *   - Referred customer gets `referralInstantBonusCustomer` (₦500).
 *   - Referred driver gets `referralInstantBonusDriver` (₦500) by default
 *     (`referralBonusReplacesWelcome = true` prevents accidental double-stacking),
 *     or `welcomeBonusDriver + referralInstantBonusDriver` if stacking is enabled.
 */
export function computeSignupBonusAmounts(params: {
  role: "driver" | "customer";
  hasReferrer: boolean;
  config: WelcomeBonusConfig;
}): ComputedSignupBonuses {
  const { role, hasReferrer, config } = params;
  if (!hasReferrer) {
    return {
      recipientAmountNaira:
        role === "driver"
          ? config.welcomeBonusDriver
          : config.welcomeBonusCustomer,
      recipientType: "welcome_bonus",
      referrerAmountNaira: 0,
    };
  }

  const baseWelcome =
    role === "driver"
      ? config.welcomeBonusDriver
      : config.welcomeBonusCustomer;
  const referralInstant =
    role === "driver"
      ? config.referralInstantBonusDriver
      : config.referralInstantBonusCustomer;

  const recipientAmountNaira = config.referralBonusReplacesWelcome
    ? referralInstant
    : Number((baseWelcome + referralInstant).toFixed(2));

  return {
    recipientAmountNaira,
    recipientType: "referral_instant_bonus",
    referrerAmountNaira: config.referralInstantBonusReferrer,
  };
}

/**
 * Atomically & idempotently credits first-time signup / instant referral
 * bonuses strictly into the unified `Referral / Bonus Balance` (`referralBalance`).
 *
 * Anti-abuse:
 * - Deterministic idempotency doc `bonus_grants/{uid}_signup_bonus` guarantees
 *   one bonus per verified identity (never credited twice).
 * - Never touches withdrawable `Referral Credits` (ongoing % earnings remain
 *   strictly separate and web-only withdrawable on sesetech.com).
 */
export async function grantSignupBonusesIfEligible(params: {
  uid: string;
  role: "driver" | "customer";
  referrerUid?: string | null;
}): Promise<{ granted: boolean; recipientAmountNaira: number; referrerAmountNaira: number }> {
  const uid = String(params.uid ?? "").trim();
  if (!uid) return { granted: false, recipientAmountNaira: 0, referrerAmountNaira: 0 };

  const cleanReferrer = String(params.referrerUid ?? "").trim();
  const validReferrerUid =
    cleanReferrer && cleanReferrer !== uid ? cleanReferrer : null;

  const config = await getWelcomeBonusConfig();
  const computed = computeSignupBonusAmounts({
    role: params.role,
    hasReferrer: validReferrerUid != null,
    config,
  });

  if (computed.recipientAmountNaira <= 0 && computed.referrerAmountNaira <= 0) {
    return { granted: false, recipientAmountNaira: 0, referrerAmountNaira: 0 };
  }

  const grantRef = db().collection("bonus_grants").doc(`${uid}_signup_bonus`);
  const walletRef = db().collection("wallets").doc(uid);
  const referrerWalletRef = validReferrerUid
    ? db().collection("wallets").doc(validReferrerUid)
    : null;

  let didGrant = false;

  await db().runTransaction(async (tx) => {
    // All reads first
    const [grantSnap, walletSnap, refWalletSnap] = await Promise.all([
      tx.get(grantRef),
      tx.get(walletRef),
      referrerWalletRef ? tx.get(referrerWalletRef) : Promise.resolve(null),
    ]);

    if (grantSnap.exists) {
      return; // Idempotent: already granted once for this account
    }

    const nowTs = admin.firestore.FieldValue.serverTimestamp();
    const nowMs = Date.now();

    // Reserve idempotency doc
    tx.set(grantRef, {
      uid,
      role: params.role,
      referrerUid: validReferrerUid,
      recipientAmountNaira: computed.recipientAmountNaira,
      recipientType: computed.recipientType,
      referrerAmountNaira: computed.referrerAmountNaira,
      nonWithdrawable: true,
      createdAt: nowTs,
    });

    // Credit recipient Referral / Bonus Balance (unified balance on Refer & Earn)
    if (computed.recipientAmountNaira > 0) {
      const kobo = nairaToKobo(computed.recipientAmountNaira);
      tx.set(
        walletRef,
        {
          userId: uid,
          referralBalance: admin.firestore.FieldValue.increment(
            computed.recipientAmountNaira
          ),
          currency: (walletSnap.data()?.currency as string | undefined) || "NGN",
          updatedAt: nowTs,
        },
        { merge: true }
      );
      tx.set(
        db().collection("users").doc(uid),
        {
          referralBalance: admin.firestore.FieldValue.increment(
            computed.recipientAmountNaira
          ),
          updatedAt: nowTs,
        },
        { merge: true }
      );
      tx.set(
        walletRef.collection("transactions").doc(`${uid}_signup_bonus`),
        {
          type: computed.recipientType,
          role: params.role,
          uid,
          userId: uid,
          amount: kobo,
          amountKobo: kobo,
          amountNaira: computed.recipientAmountNaira,
          currency: "NGN",
          note:
            computed.recipientType === "referral_instant_bonus"
              ? "Welcome referral bonus (Referral / Bonus Balance)"
              : "First-time welcome bonus (Referral / Bonus Balance)",
          createdAt: nowTs,
        }
      );
      persistFinancialAuditLogInTx(tx, {
        tripId: `signup_${uid}`,
        type: computed.recipientType,
        accountId: uid,
        amountNaira: computed.recipientAmountNaira,
        amountKobo: kobo,
        currency: "NGN",
        note: "First-time signup bonus credited to Referral / Bonus Balance",
        timestamp: nowMs,
      });
    }

    // Credit referrer Referral / Bonus Balance
    if (
      validReferrerUid &&
      referrerWalletRef &&
      computed.referrerAmountNaira > 0
    ) {
      const refKobo = nairaToKobo(computed.referrerAmountNaira);
      tx.set(
        referrerWalletRef,
        {
          userId: validReferrerUid,
          referralBalance: admin.firestore.FieldValue.increment(
            computed.referrerAmountNaira
          ),
          currency:
            (refWalletSnap?.data()?.currency as string | undefined) || "NGN",
          updatedAt: nowTs,
        },
        { merge: true }
      );
      tx.set(
        db().collection("users").doc(validReferrerUid),
        {
          referralBalance: admin.firestore.FieldValue.increment(
            computed.referrerAmountNaira
          ),
          updatedAt: nowTs,
        },
        { merge: true }
      );
      tx.set(
        referrerWalletRef
          .collection("transactions")
          .doc(`${uid}_referrer_instant_bonus`),
        {
          type: "referral_instant_bonus",
          uid: validReferrerUid,
          userId: validReferrerUid,
          referredUid: uid,
          amount: refKobo,
          amountKobo: refKobo,
          amountNaira: computed.referrerAmountNaira,
          currency: "NGN",
          note: "Instant referral bonus (Referral / Bonus Balance)",
          createdAt: nowTs,
        }
      );
      persistFinancialAuditLogInTx(tx, {
        tripId: `referral_signup_${uid}`,
        type: "referral_instant_bonus",
        accountId: validReferrerUid,
        amountNaira: computed.referrerAmountNaira,
        amountKobo: refKobo,
        currency: "NGN",
        note: `Instant referral bonus for referring ${uid}`,
        timestamp: nowMs,
      });
    }

    didGrant = true;
  });

  return {
    granted: didGrant,
    recipientAmountNaira: didGrant ? computed.recipientAmountNaira : 0,
    referrerAmountNaira: didGrant ? computed.referrerAmountNaira : 0,
  };
}

/**
 * Callable: claimWelcomeBonus
 * Server-authoritative first-time bonus claim (never trusts client amounts).
 */
export const claimWelcomeBonus = guardedOnCall<{ role?: string }>(
  async (request) => {
    if (!request.auth) {
      throw new HttpsError("unauthenticated", "Authentication required.");
    }
    const uid = request.auth.uid;
    const role: "driver" | "customer" =
      String(request.data?.role ?? "").toLowerCase() === "driver"
        ? "driver"
        : "customer";

    await requireAccountActive(uid, role);

    const userSnap = await db().collection("users").doc(uid).get();
    const userData = (userSnap.data() ?? {}) as Record<string, unknown>;
    const referrerUid = String(
      userData.referredBy ?? userData.referrerUid ?? ""
    ).trim();

    return grantSignupBonusesIfEligible({
      uid,
      role,
      referrerUid: referrerUid || null,
    });
  }
);
