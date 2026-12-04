import * as admin from "firebase-admin";

/**
 * SeSe Support Brain — Deterministic & Real-Time Level-1 Support Engine.
 *
 * Implements persistent dialogue state awareness, dynamic intent classification,
 * policy kernel rules, dynamic backend tool execution (instant refunds, verification audit,
 * wallet history), and human escalation protocols.
 */

const db = () => admin.firestore();

// ---------------------------------------------------------------------------
// Product Facts & Policy Kernel
// Sourced strictly from backend configuration (pricing.ts, payments.ts, tripSettlement.ts).
// ---------------------------------------------------------------------------

/** Per-vehicle pricing rates. */
const PRICING: Record<string, { base: number; perKm: number; perMin: number }> = {
  bicycle: { base: 300, perKm: 80, perMin: 10 },
  motorcycle: { base: 400, perKm: 120, perMin: 15 },
  tricycle: { base: 450, perKm: 130, perMin: 18 },
  car: { base: 600, perKm: 180, perMin: 25 },
  van: { base: 1200, perKm: 300, perMin: 40 },
  truck: { base: 1500, perKm: 400, perMin: 50 },
};

/** Default top-up bounds (overridden live by system_configs/financials). */
export const MIN_TOPUP_KOBO = 130_000; // ₦1,300.00
export const MAX_TOPUP_KOBO = 2_000_000; // ₦20,000.00
export const DEFAULT_MAX_DAILY_TOPUPS = 3;
export const DEFAULT_TOPUP_COOLDOWN_MINUTES = 60;

/** Driver online minimum balance rule (overridden live by system_configs/financials). */
export const MIN_WALLET_TO_ONLINE = 1.0; // ₦1.00

export interface LiveHubPolicySnapshot {
  minTopUpAmount: number;
  maxTopUpAmount: number;
  maxDailyTopUps: number;
  topUpCooldownMinutes: number;
  enforceTopUpFrequencyLimits: boolean;
  minWalletBalanceToOnline: number;
  platformBaseCommissionRate: number; // percent, e.g. 20
  userReferralCommissionRate: number; // fraction, e.g. 0.01
  agentReferralCommissionRate: number; // fraction, e.g. 0.02
  standardReferralDurationDays: number;
  agentReferralDurationDays: number;
  minReferralCashOutNaira: number;
  maxDailyReferralCashOutNaira: number;
  enablePaystack: boolean;
  enableOpay: boolean;
}

const DEFAULT_HUB_POLICY: LiveHubPolicySnapshot = {
  minTopUpAmount: 1300,
  maxTopUpAmount: 20000,
  maxDailyTopUps: DEFAULT_MAX_DAILY_TOPUPS,
  topUpCooldownMinutes: DEFAULT_TOPUP_COOLDOWN_MINUTES,
  enforceTopUpFrequencyLimits: true,
  minWalletBalanceToOnline: MIN_WALLET_TO_ONLINE,
  platformBaseCommissionRate: 20,
  userReferralCommissionRate: 0.01,
  agentReferralCommissionRate: 0.02,
  standardReferralDurationDays: 365,
  agentReferralDurationDays: 547,
  minReferralCashOutNaira: 5000,
  maxDailyReferralCashOutNaira: 20000,
  enablePaystack: true,
  enableOpay: true,
};

let cachedHubPolicy: { value: LiveHubPolicySnapshot; fetchedAt: number } | null = null;
const HUB_POLICY_CACHE_TTL_MS = 30_000;

export async function loadLiveHubPolicySnapshot(
  bypassCache = false
): Promise<LiveHubPolicySnapshot> {
  if (admin.apps.length === 0) return DEFAULT_HUB_POLICY;
  if (
    !bypassCache &&
    cachedHubPolicy &&
    Date.now() - cachedHubPolicy.fetchedAt < HUB_POLICY_CACHE_TTL_MS
  ) {
    return cachedHubPolicy.value;
  }

  try {
    const [finSnap, refSnap, keysSnap] = await Promise.all([
      db().collection("system_configs").doc("financials").get().catch(() => null),
      db().collection("system_config").doc("referral_settings").get().catch(() => null),
      db().collection("system_config").doc("remote_keys").get().catch(() => null),
    ]);

    const fin = (finSnap?.exists ? finSnap.data() : {}) as Record<string, unknown>;
    const ref = (refSnap?.exists ? refSnap.data() : {}) as Record<string, unknown>;
    const keys = (keysSnap?.exists ? keysSnap.data() : {}) as Record<string, unknown>;

    const num = (src: Record<string, unknown>, k: string, fb: number): number =>
      typeof src[k] === "number" && Number.isFinite(src[k] as number)
        ? (src[k] as number)
        : fb;
    const bool = (src: Record<string, unknown>, k: string, fb: boolean): boolean =>
      typeof src[k] === "boolean" ? (src[k] as boolean) : fb;

    const minTopUpAmount = Math.max(
      100,
      num(fin, "minTopUpAmount", DEFAULT_HUB_POLICY.minTopUpAmount)
    );
    const rawMaxTopUp = num(
      fin,
      "maxTopUpAmount",
      DEFAULT_HUB_POLICY.maxTopUpAmount
    );
    const maxTopUpAmount =
      rawMaxTopUp < minTopUpAmount ? minTopUpAmount : rawMaxTopUp;

    const value: LiveHubPolicySnapshot = {
      minTopUpAmount,
      maxTopUpAmount,
      maxDailyTopUps: Math.max(
        0,
        Math.floor(num(fin, "maxDailyTopUps", DEFAULT_HUB_POLICY.maxDailyTopUps))
      ),
      topUpCooldownMinutes: Math.max(
        0,
        Math.floor(
          num(
            fin,
            "topUpCooldownMinutes",
            DEFAULT_HUB_POLICY.topUpCooldownMinutes
          )
        )
      ),
      enforceTopUpFrequencyLimits: bool(
        fin,
        "enforceTopUpFrequencyLimits",
        DEFAULT_HUB_POLICY.enforceTopUpFrequencyLimits
      ),
      minWalletBalanceToOnline:
        typeof fin["minCreditUnitsToOnline"] === "number"
          ? (fin["minCreditUnitsToOnline"] as number)
          : num(
              fin,
              "minWalletBalanceToOnline",
              DEFAULT_HUB_POLICY.minWalletBalanceToOnline
            ),
      platformBaseCommissionRate: num(
        ref,
        "platformBaseCommissionRate",
        DEFAULT_HUB_POLICY.platformBaseCommissionRate
      ),
      userReferralCommissionRate: num(
        fin,
        "userReferralCommissionRate",
        DEFAULT_HUB_POLICY.userReferralCommissionRate
      ),
      agentReferralCommissionRate: num(
        fin,
        "agentReferralCommissionRate",
        DEFAULT_HUB_POLICY.agentReferralCommissionRate
      ),
      standardReferralDurationDays: Math.floor(
        num(
          fin,
          "standardReferralDurationDays",
          DEFAULT_HUB_POLICY.standardReferralDurationDays
        )
      ),
      agentReferralDurationDays: Math.floor(
        num(
          fin,
          "agentReferralDurationDays",
          DEFAULT_HUB_POLICY.agentReferralDurationDays
        )
      ),
      minReferralCashOutNaira: num(
        fin,
        "minReferralCashOutNaira",
        DEFAULT_HUB_POLICY.minReferralCashOutNaira
      ),
      maxDailyReferralCashOutNaira: num(
        fin,
        "maxDailyReferralCashOutNaira",
        DEFAULT_HUB_POLICY.maxDailyReferralCashOutNaira
      ),
      enablePaystack: bool(keys, "enablePaystack", true),
      enableOpay: bool(keys, "enableOpay", true),
    };

    cachedHubPolicy = { value, fetchedAt: Date.now() };
    return value;
  } catch (e) {
    console.warn(`[supportBrain] Failed to read live Hub config: ${e}`);
    return DEFAULT_HUB_POLICY;
  }
}

function formatCooldownPhrase(minutes: number): string {
  if (minutes >= 60 && minutes % 60 === 0) {
    const hrs = minutes / 60;
    return hrs === 1
      ? `1 hour (${minutes} minutes)`
      : `${hrs} hours (${minutes} minutes)`;
  }
  return minutes === 1 ? "1 minute" : `${minutes} minutes`;
}

function formatEnabledGateways(p: LiveHubPolicySnapshot): string {
  if (p.enablePaystack && p.enableOpay) return "Paystack or OPay Checkout";
  if (p.enablePaystack) return "Paystack";
  if (p.enableOpay) return "OPay Checkout";
  return "the active online payment gateway";
}

function formatTopUpRulesBullets(p: LiveHubPolicySnapshot): string {
  const lines: string[] = [
    `• Minimum top-up: ${nairaFloat(p.minTopUpAmount)}`,
    `• Maximum top-up: ${nairaFloat(p.maxTopUpAmount)} per transaction`,
  ];
  if (p.enforceTopUpFrequencyLimits) {
    if (p.maxDailyTopUps > 0) {
      lines.push(
        `• Daily limit: Maximum of ${p.maxDailyTopUps} top-up${p.maxDailyTopUps === 1 ? "" : "s"} per day`
      );
    }
    if (p.topUpCooldownMinutes > 0) {
      lines.push(
        `• Interval between top-ups: At least ${formatCooldownPhrase(p.topUpCooldownMinutes)} between consecutive top-ups`
      );
    }
  }
  return lines.join("\n");
}

/**
 * Builds a live, authoritative system-context block for the optional Gemini
 * fallback model in `supportBot.ts`, grounded directly in `sese_hub` configs.
 */
export async function buildLivePolicyGroundingPrompt(
  userRole: "customer" | "driver"
): Promise<string> {
  const p = await loadLiveHubPolicySnapshot();
  const gateways = formatEnabledGateways(p);
  const userRefPct = (p.userReferralCommissionRate * 100).toFixed(
    Number.isInteger(p.userReferralCommissionRate * 100) ? 0 : 2
  );
  const agentRefPct = (p.agentReferralCommissionRate * 100).toFixed(
    Number.isInteger(p.agentReferralCommissionRate * 100) ? 0 : 2
  );
  return (
    `[LIVE SESE HUB PLATFORM RULES — AUTHORITATIVE SOURCE OF TRUTH]\n` +
    `Active User Role: ${userRole}\n` +
    `- Customer Payments: SESE does NOT operate a stored-value customer wallet or customer deposit system. Customers pay directly per trip via Cash or ${gateways} at checkout.\n` +
    `- Driver Sese Credits Top-Up:\n` +
    `  * Available via Driver Menu → Sese Credits → "Top Up Sese Credits" using ${gateways}.\n` +
    `  * Minimum top-up amount: ${nairaFloat(p.minTopUpAmount)}\n` +
    `  * Maximum top-up amount: ${nairaFloat(p.maxTopUpAmount)} per top-up\n` +
    (p.enforceTopUpFrequencyLimits
      ? `  * Daily top-up frequency cap: Maximum ${p.maxDailyTopUps} top-ups per day\n` +
        `  * Cooldown interval: Minimum ${formatCooldownPhrase(p.topUpCooldownMinutes)} between consecutive top-ups\n`
      : `  * Daily frequency / cooldown limits: Currently disabled by admin\n`) +
    `  * Driver Sese Credits are strictly non-withdrawable platform service credits used to settle dispatch commissions.\n` +
    `- Driver Online Rule: Minimum Sese Credits balance to receive dispatches is ${nairaFloat(p.minWalletBalanceToOnline)}; standard platform commission is ${p.platformBaseCommissionRate}% on completed trips.\n` +
    `- Referral Program: Standard users earn ${userRefPct}% for ${p.standardReferralDurationDays} days; agents/staff earn ${agentRefPct}% for ${p.agentReferralDurationDays} days. Min cash-out is ${nairaFloat(p.minReferralCashOutNaira)}; max daily cash-out is ${nairaFloat(p.maxDailyReferralCashOutNaira)}.`
  );
}

function nairaFloat(amount: number): string {
  return `₦${amount.toLocaleString("en-NG", {
    minimumFractionDigits: 2,
    maximumFractionDigits: 2,
  })}`;
}

// ---------------------------------------------------------------------------
// Intent Classification Types & Categories
// ---------------------------------------------------------------------------

export type IntentCategory =
  | "ride_delivery_ops"
  | "financials_wallet"
  | "account_verification"
  | "platform_policies";

export function classifyIntent(text: string): IntentCategory {
  const norm = normalize(text);
  if (
    has(
      norm,
      "trip",
      "ride",
      "deliver",
      "delivery",
      "driver",
      "cancel",
      "wait",
      "late",
      "lost",
      "item",
      "parcel",
      "pin",
      "code",
      "pickup",
      "dropoff"
    )
  ) {
    return "ride_delivery_ops";
  }
  if (
    has(
      norm,
      "top up",
      "topup",
      "credit",
      "fund",
      "recharge",
      "wallet",
      "balance",
      "money",
      "coin",
      "sese coin",
      "convert",
      "payout",
      "withdraw",
      "referral",
      "commission",
      "refund",
      "charge"
    )
  ) {
    return "financials_wallet";
  }
  if (
    has(
      norm,
      "verify",
      "verification",
      "document",
      "nin",
      "license",
      "id",
      "selfie",
      "vehicle",
      "approval",
      "pending",
      "account",
      "bank"
    )
  ) {
    return "account_verification";
  }
  return "platform_policies";
}

// ---------------------------------------------------------------------------
// Text helpers
// ---------------------------------------------------------------------------

export function normalize(text: string): string {
  return text
    .toLowerCase()
    .replace(/[’']/g, "")
    .replace(/[^a-z0-9₦\s]/g, " ")
    .replace(/\s+/g, " ")
    .trim();
}

function has(text: string, ...phrases: string[]): boolean {
  const hay = normalize(text);
  return phrases.some((p) => {
    const needle = normalize(p);
    return needle.length > 0 && hay.includes(needle);
  });
}

// ---------------------------------------------------------------------------
// Result Type
// ---------------------------------------------------------------------------

export type BrainResult =
  | { kind: "reply"; reply: string; topic: string; intent: IntentCategory }
  | { kind: "escalate"; reason: string; intent?: IntentCategory };

// ---------------------------------------------------------------------------
// Safety & Escalation Checks
// ---------------------------------------------------------------------------

const SAFETY_PHRASES = [
  "accident", "crash", "crashed", "injur", "hospital", "ambulance", "police",
  "stolen", "theft", "stole", "robbery", "assault", "attack", "kidnap",
  "blood", "unconscious", "emergency", "danger", "threat", "crime",
  "harass", "unsafe", "scared",
];

export function isSafetyIssue(raw: string): boolean {
  return has(raw, ...SAFETY_PHRASES);
}

export const SAFETY_REPLY =
  "I'm very sorry this happened. Your safety comes first — if anyone is hurt " +
  "or you are in danger, please contact local emergency services now. " +
  "I am transferring your conversation and full details to a live SeSe Support Agent. An agent will join this chat shortly.";

export const HANDOVER_TEXT =
  "I am transferring your conversation and full details to a live SeSe Support Agent. An agent will join this chat shortly.";

const HUMAN_PHRASES = [
  "human", "agent", "real person", "customer service", "support agent",
  "speak to human", "speak to someone", "talk to human", "talk to someone",
  "representative", "manager", "escalate", "complaint", "supervisor", "customer care",
  "connect me to agent", "connect to agent", "human representative",
];

export function explicitlyWantsHuman(raw: string): boolean {
  return has(raw, ...HUMAN_PHRASES);
}

const HARD_ESCALATION_PHRASES = [
  "chargeback", "legal dispute", "fraudulent charge", "lawyer",
  "court", "police report", "stolen vehicle", "assault complaint",
];

export function needsHuman(raw: string): boolean {
  return has(raw, ...HARD_ESCALATION_PHRASES);
}

// ---------------------------------------------------------------------------
// Dynamic Backend Tool Calling & Automated Resolutions
// ---------------------------------------------------------------------------

export interface HistoryTurn {
  senderType: string;
  text: string;
}

export interface BrainContext {
  userId: string;
  userRole: "driver" | "customer";
  history?: HistoryTurn[];
}

/**
 * Tool 1: check_trip_refund_status
 * Inspects real cancelled trips for the user without faking gateway refunds.
 */
export async function checkTripRefundStatus(userId: string): Promise<string | null> {
  if (!userId) return null;
  try {
    const snap = await db()
      .collection("trips")
      .where("customerId", "==", userId)
      .where("status", "in", [
        "CANCELLED",
        "CANCELLED_BY_CUSTOMER",
        "CANCELLED_BY_DRIVER",
        "CANCELLED_WAITING_CASH_SETTLEMENT",
      ])
      .orderBy("updatedAt", "desc")
      .limit(5)
      .get();

    if (snap.empty) {
      return null;
    }

    for (const doc of snap.docs) {
      const data = doc.data();
      const cancelledBy = String(
        data["cancelledBy"] ?? data["cancellationSource"] ?? data["canceledBy"] ?? ""
      ).toLowerCase();
      const isAlreadyRefunded = data["refunded"] === true;
      const fareAmount =
        typeof data["fareAmount"] === "number"
          ? data["fareAmount"]
          : typeof data["fareKobo"] === "number"
            ? data["fareKobo"] / 100
            : 0;
      const paymentMethod = String(data["paymentMethod"] ?? "cash").toLowerCase();
      const paymentStatus = String(data["paymentStatus"] ?? "").toLowerCase();

      if (isAlreadyRefunded) {
        return (
          `Your cancelled trip (#${doc.id.slice(0, 8)}) is already marked as refunded` +
          (fareAmount > 0 ? ` (${nairaFloat(fareAmount)})` : "") +
          `. Online card/bank refunds typically reflect within 1–5 business days depending on your bank.`
        );
      }

      if (paymentMethod === "cash") {
        return (
          `Your recent cancelled trip (#${doc.id.slice(0, 8)}) was booked with Cash, so no online card payment was charged by SeSe. ` +
          `If you have an issue with a cash cancellation fee, reply 'Agent' and a human support specialist will review it.`
        );
      }

      if (
        cancelledBy === "driver" ||
        paymentStatus === "paid" ||
        paymentStatus === "succeeded" ||
        data["prePaid"] === true
      ) {
        return (
          `I found your cancelled online-paid trip (#${doc.id.slice(0, 8)}` +
          (fareAmount > 0 ? `, ${nairaFloat(fareAmount)}` : "") +
          `). Online refunds for Paystack/OPay transactions are verified and processed back to your original payment method. ` +
          `If your bank has not reversed the charge within 24 hours, reply 'Agent' with your payment reference so our billing team can trace it immediately.`
        );
      }
    }
    return null;
  } catch (e) {
    console.warn(`checkTripRefundStatus failed for ${userId}: ${e}`);
    return null;
  }
}

/**
 * Tool 2: check_verification_status
 * Reads actual users/{uid}, drivers/{uid}, and drivers/{uid}/vehicles docs.
 */
export async function checkVerificationStatus(userId: string): Promise<string | null> {
  if (!userId) return null;
  try {
    const [userDoc, driverDoc, vehiclesSnap] = await Promise.all([
      db().collection("users").doc(userId).get(),
      db().collection("drivers").doc(userId).get(),
      db().collection("drivers").doc(userId).collection("vehicles").limit(5).get(),
    ]);
    const userData = userDoc.data() ?? {};
    const driverData = driverDoc.data() ?? {};
    const kyc = (userData["kycData"] as Record<string, unknown> | undefined) ?? {};

    const customerStatus = String(userData["customerVerificationStatus"] ?? "unverified");
    const isVerifiedCustomer = userData["isVerifiedCustomer"] === true;
    const profileStatus = String(driverData["profileStatus"] ?? driverData["verificationStatus"] ?? "none");
    const isProfileVerified = driverData["isProfileVerified"] === true;
    const isVehicleVerified = driverData["isVehicleVerified"] === true;

    const pendingDocs: string[] = [];
    const missingDocs: string[] = [];

    const hasIdNumber = Boolean(
      driverData["idNumber"] ||
      driverData["licenseNo"] ||
      driverData["licenseNumber"] ||
      userData["idNumber"] ||
      userData["ninNumber"] ||
      userData["nin"] ||
      kyc["idNumber"]
    );
    const hasIdFront = Boolean(driverData["idFrontUrl"] || userData["idFrontUrl"] || kyc["idFrontUrl"]);
    const hasIdBack = Boolean(driverData["idBackUrl"] || userData["idBackUrl"] || kyc["idBackUrl"]);
    const hasSelfie = Boolean(
      driverData["selfieUrl"] ||
      driverData["photoUrl"] ||
      userData["selfieUrl"] ||
      userData["liveSelfieUrl"] ||
      kyc["selfieUrl"]
    );

    if (!isVerifiedCustomer && !isProfileVerified) {
      if (!hasIdNumber) missingDocs.push("Government ID / NIN / License Number");
      if (!hasIdFront) missingDocs.push("ID Front Photo");
      if (!hasIdBack) missingDocs.push("ID Back Photo");
      if (!hasSelfie) missingDocs.push("Live Selfie Capture");
    }

    if (driverDoc.exists) {
      const activeVehicles = vehiclesSnap.docs.filter((d) => {
        const lc = String(d.data()["lifecycleStatus"] ?? "ACTIVE").toUpperCase();
        return lc !== "ARCHIVED" && d.data()["is_deletion_requested"] !== true;
      });
      if (activeVehicles.length === 0) {
        missingDocs.push("Registered Vehicle");
      } else if (!isVehicleVerified) {
        pendingDocs.push("Vehicle Inspection & Approval");
      }
      if (driverData["complianceOrderPaused"] === true) {
        missingDocs.push("Expired Document Renewal (orders currently paused)");
      }
    }

    if (
      profileStatus === "pending" ||
      profileStatus === "pending_verification" ||
      profileStatus === "pending_review" ||
      driverData["isPendingReview"] === true
    ) {
      pendingDocs.push("Driver Profile Audit");
    }
    if (driverData["isPendingPhotoReview"] === true) {
      pendingDocs.push("Profile Photo Review");
    }

    let summary = `📋 Your Verification Status Overview:\n\n`;
    summary += `• Customer Verification: ${isVerifiedCustomer ? "Verified ✅" : customerStatus}\n`;
    if (driverDoc.exists) {
      summary += `• Driver Profile: ${isProfileVerified ? "Approved ✅" : profileStatus}\n`;
      summary += `• Vehicle Status: ${isVehicleVerified ? "Approved ✅" : (vehiclesSnap.empty ? "No vehicle added yet" : "Pending Review")}\n`;
    }

    if (missingDocs.length > 0) {
      summary += `\n⚠️ Action Needed: ${missingDocs.join(", ")}. You can upload or renew these directly in Profile / Fleet & Vehicles.`;
    } else if (pendingDocs.length > 0) {
      summary += `\n⏳ Currently under review by SeSe Hub: ${pendingDocs.join(", ")}. You will be notified as soon as approval completes.`;
    } else {
      summary += `\n🎉 All required documents are submitted and verified!`;
    }

    return summary;
  } catch (e) {
    console.warn(`checkVerificationStatus failed for ${userId}: ${e}`);
    return null;
  }
}

/**
 * Tool 3: check_wallet_history
 */
export async function checkWalletHistory(
  userId: string,
  userRole: "driver" | "customer" = "driver"
): Promise<string | null> {
  if (!userId) return null;
  try {
    if (userRole === "customer") {
      return (
        `💳 Customer Payments Info:\n\n` +
        `SeSe does not use a stored customer deposit wallet — trips are paid per booking via Cash, Paystack, or OPay Checkout. ` +
        `You can view your past trip receipts under Trips → History. If you were asking about Driver Sese Credits, switch to Driver Mode or reply 'Agent' for billing help.`
      );
    }

    const wSnap = await db().collection("wallets").doc(userId).get();
    const wData = wSnap.data() ?? {};
    const creditBalance =
      (wData["driverBalance"] as number) ??
      (wData["mainWalletBalance"] as number) ??
      (((wData["balance"] as number) ?? 0) / 100.0);

    const txSnap = await db()
      .collection("wallets")
      .doc(userId)
      .collection("transactions")
      .orderBy("createdAt", "desc")
      .limit(5)
      .get();

    let text = `💳 Driver Sese Credits Summary:\n\n`;
    text += `• Available Sese Credits: ${nairaFloat(creditBalance)}\n`;
    text += `• Note: Sese Credits are non-withdrawable platform service credits used strictly to settle dispatch commissions.\n\n`;

    if (txSnap.empty) {
      text += `Recent History: No recent credit movements recorded.`;
    } else {
      text += `Recent Credit History:\n`;
      for (const doc of txSnap.docs) {
        const d = doc.data();
        const label = String(d["label"] ?? d["paymentReference"] ?? d["type"] ?? "Credit transaction");
        let amt = 0.0;
        if (typeof d["amountKobo"] === "number") amt = d["amountKobo"] / 100.0;
        else if (typeof d["amount"] === "number") amt = d["amount"];
        text += `• ${label}: ${amt >= 0 ? "+" : ""}${nairaFloat(amt)}\n`;
      }
    }
    return text;
  } catch (e) {
    console.warn(`checkWalletHistory failed for ${userId}: ${e}`);
    return null;
  }
}

/**
 * Tool 4: check_active_or_recent_trip
 * Looks up the user's current or most recent trip to give real-time contextual answers.
 */
export async function checkActiveOrRecentTrip(
  userId: string,
  userRole: "driver" | "customer"
): Promise<string | null> {
  if (!userId) return null;
  try {
    const field = userRole === "driver" ? "driverId" : "customerId";
    const snap = await db()
      .collection("trips")
      .where(field, "==", userId)
      .orderBy("updatedAt", "desc")
      .limit(1)
      .get();
    if (snap.empty) return null;
    const doc = snap.docs[0];
    const d = doc.data();
    const status = String(d["status"] ?? "UNKNOWN");
    const pickup = String((d["pickup"] as Record<string, unknown> | undefined)?.["address"] ?? "Pickup");
    const dropoff = String((d["dropoff"] as Record<string, unknown> | undefined)?.["address"] ?? "Drop-off");
    const fare = typeof d["fareAmount"] === "number" ? nairaFloat(d["fareAmount"]) : String(d["fareFormatted"] ?? "");
    const driverName = String(d["driverName"] ?? (d["driver"] as Record<string, unknown> | undefined)?.["fullName"] ?? "");
    const pinRequired = d["deliveryPinRequired"] === true;

    let msg = `🚕 Latest Trip (#${doc.id.slice(0, 8)}):\n\n`;
    msg += `• Status: ${status.replace(/_/g, " ")}\n`;
    msg += `• Route: ${pickup} → ${dropoff}\n`;
    if (fare) msg += `• Fare: ${fare}\n`;
    if (driverName && userRole === "customer") msg += `• Driver: ${driverName}\n`;
    if (pinRequired) msg += `• Delivery PIN: Required at drop-off before completing delivery.\n`;
    msg += `\nYou can use in-app Chat or Call directly on the live trip screen, or reply 'Agent' if you need live intervention.`;
    return msg;
  } catch (e) {
    console.warn(`checkActiveOrRecentTrip failed for ${userId}: ${e}`);
    return null;
  }
}

// ---------------------------------------------------------------------------
// 4. Policy Kernel & Knowledge Articles
// ---------------------------------------------------------------------------

interface Article {
  topic: string;
  triggers: string[];
  answer: string;
  standalone?: boolean;
  dynamicAnswer?: (ctx: BrainContext) => Promise<string>;
}

const ARTICLES: Article[] = [
  {
    topic: "topup",
    triggers: [
      "top up", "topup", "credit account", "credit my account", "credit my wallet",
      "fund account", "fund wallet", "add credits", "credits topup", "sese credits topup",
      "minimum topup", "maximum topup", "max topup", "topup limit", "top up limit",
      "daily topup", "daily top up", "topup cooldown", "top up cooldown",
      "how many times can i top up", "how do i credit", "how to credit", "how do i fund",
      "how to fund", "recharge wallet", "paystack topup", "opay topup", "buy credits",
    ],
    answer: "",
    dynamicAnswer: async (ctx: BrainContext) => {
      const p = await loadLiveHubPolicySnapshot();
      const gateways = formatEnabledGateways(p);
      const limitsBlock = formatTopUpRulesBullets(p);
      const driverSteps =
        `To top up your Driver Sese Credits:\n\n` +
        `1. Open Sese Credits from the driver menu and tap "Top Up Sese Credits".\n` +
        `2. Select your gateway (${gateways}).\n` +
        `3. Enter an amount between ${nairaFloat(p.minTopUpAmount)} and ${nairaFloat(p.maxTopUpAmount)}.\n` +
        `4. Complete payment securely via ${gateways}.\n\n` +
        `Active Top-Up Limits:\n` +
        `${limitsBlock}\n\n` +
        `Your dispatch credits balance is updated immediately upon payment confirmation.\n\n` +
        `Note: Driver Sese Credits are strictly non-withdrawable platform service credits used to settle dispatch commissions.`;

      if (ctx.userRole === "customer") {
        return (
          `Customer Payments vs. Driver Sese Credits:\n\n` +
          `• Customer Mode: SESE does not use a stored-value customer wallet — customers pay directly per ride or delivery using Cash or ${gateways} at checkout.\n` +
          `• Driver Mode (Sese Credits): If you also drive on SESE and want to top up your dispatch credits, switch to Driver Mode and follow these steps:\n\n` +
          driverSteps
        );
      }
      return driverSteps;
    },
  },
  {
    topic: "customer_payment_rules",
    triggers: [
      "customer payment", "how customer pays", "card payment", "pay for trip",
      "pay for delivery", "customer wallet", "customer deposit", "do customers have wallet",
      "paystack card", "opay card", "how does customer pay",
    ],
    answer: "",
    dynamicAnswer: async () => {
      const p = await loadLiveHubPolicySnapshot();
      const gateways = formatEnabledGateways(p);
      return (
        `Customer Trip Payment Rules:\n\n` +
        `• Direct Trip Payments: Customer trips are paid directly per booking via Cash or ${gateways} online payment at checkout.\n` +
        `• No Customer Stored Wallet: SESE does not operate a stored-value customer wallet or customer deposit system.\n` +
        `• PCI-DSS Gateway Security: Online payments are processed directly through licensed PCI-DSS Level 1 payment gateways (${gateways}). SESE never stores raw card details.`
      );
    },
  },
  {
    topic: "cancellation_policy",
    triggers: [
      "cancellation fee", "cancel policy", "cancellation policy", "canceled trip",
      "cancel fee", "why was i charged cancel", "cancellation penalty", "cancel ride",
    ],
    answer:
      `Our Cancellation & Fare Refund Policy:\n\n` +
      `• Customer Cancellations: Free of charge before a driver accepts your booking or within 3 minutes of driver acceptance.\n` +
      `• Late Cancellations: If you cancel after the driver has arrived and waited beyond 5 minutes, a standard cancellation fee applies to compensate the driver's time.\n` +
      `• Driver-Initiated Cancellations: If a driver cancels an active trip, your request is re-queued automatically and any online card charge is released.`,
  },
  {
    topic: "driver_online_rules",
    triggers: [
      "online balance", "minimum balance driver", "driver online rule", "online threshold",
      "hold dispatch", "dispatch hold", "why am i not getting trips", "driver balance requirement",
      "commission rate", "platform commission",
    ],
    answer: "",
    dynamicAnswer: async () => {
      const p = await loadLiveHubPolicySnapshot();
      return (
        `Driver Online Status & Sese Credits Rules:\n\n` +
        `• Toggle Status: You can toggle your status to ONLINE at any credit balance.\n` +
        `• Minimum Dispatch Credits: If your Sese Credits fall below ${nairaFloat(p.minWalletBalanceToOnline)}, a warning is displayed and trip dispatches are held.\n` +
        `• Commission Rate: Standard platform commission is ${p.platformBaseCommissionRate}% on completed trips, settled via Sese Credits.\n` +
        `• Top Up: To receive new trip offers immediately, top up your Sese Credits (${nairaFloat(p.minTopUpAmount)} – ${nairaFloat(p.maxTopUpAmount)} per top-up).`
      );
    },
  },
  {
    topic: "sese_coin_rules",
    triggers: [
      "sese coin", "sese coins", "bonus balance", "promo balance", "referral earnings",
      "convert coin", "convert bonus", "auto sweep", "autosweep", "convert to main",
    ],
    answer:
      `Direct Trip Payments & Driver Sese Credits:\n\n` +
      `• Direct Trip Payments: Customer trips are paid directly per order via Cash or Paystack card checkout. SESE does not operate a stored-value customer wallet or withdrawal system.\n` +
      `• Non-Withdrawable Dispatch Credits: Driver Sese Credits are strictly non-withdrawable platform service credits used to settle trip commissions.\n` +
      `• Paystack/OPay Top-Up: Drivers can top up their Sese Credits balance via Paystack or OPay whenever required to cover commissions.\n` +
      `• Zero Cash-Out: Sese Credits carry zero cash value and cannot be withdrawn, transferred, or cashed out.`,
  },
  {
    topic: "terms_of_service",
    triggers: [
      "terms of service", "terms of use", "terms and conditions", "platform rules",
      "rules of use", "legal terms", "prohibited goods", "contractor status", "our rules",
    ],
    answer:
      `SESE Technology LTD — Terms of Service Highlights:\n\n` +
      `• Intermediary Technology Platform: SESE connects passengers and senders with independent third-party driver partners.\n` +
      `• Single Unified Account: Every user or driver is permitted exactly one account tied to a verified identity (NIN/BVN) across both customer and driver modes.\n` +
      `• Prohibited Goods: Deliveries must contain no illegal drugs, weapons, toxic materials, stolen items, or counterfeit property.\n` +
      `• Independent Contractors: Driver partners are independent contractors solely responsible for local taxes and vehicle maintenance.\n` +
      `• Full Terms of Service: https://sesetech.com/terms`,
  },
  {
    topic: "privacy_policy",
    triggers: [
      "privacy policy", "privacy", "data protection", "phone number masking",
      "location tracking", "is my data safe", "sell my data", "privacy rules",
    ],
    answer:
      `SESE Technology LTD — Privacy & Data Protection Policy:\n\n` +
      `• Data Security: SESE never sells your personal information or raw location data to third parties.\n` +
      `• Phone Number Masking: Phone numbers can be masked into placeholders (e.g. 080****5678) to keep your personal contact private during trips.\n` +
      `• Location Privacy: GPS location tracking is active only when you are online or during an active trip.\n` +
      `• Full Privacy Policy: https://sesetech.com/PrivacyPolicy`,
  },
  {
    topic: "account_deletion",
    triggers: [
      "delete account", "how to delete account", "remove my account", "close account",
      "erase data", "account deletion",
    ],
    answer:
      `Account & Data Deletion Policy:\n\n` +
      `• In-App Deletion: Open Settings → Legal & Compliance → Delete Account.\n` +
      `• Web Portal: https://sesetech.com/delete\n` +
      `• Requirements: No active trips or pending deliveries in progress.\n` +
      `• 30-Day Archival: Deleted accounts enter a 30-day soft archive for regulatory compliance before permanent PII erasure.`,
  },
  {
    topic: "verification_requirements",
    triggers: [
      "verification requirement", "how to get verified", "kyc document",
      "driver document", "vehicle document", "selfie requirement", "nin requirement",
      "how to verify", "account verification",
    ],
    answer:
      `Account Verification & Driver KYC Requirements:\n\n` +
      `• Customer Verification: National Identification Number (NIN) or Government ID, ID Front & Back photos, and a Live Selfie capture.\n` +
      `• Driver Verification: Valid Driver's License, Vehicle Licence, Proof of Insurance, Vehicle Inspection Certificate, and Live Selfie.\n` +
      `• Unified Member ID: Sequential ID (e.g. SC0001 for customers, SD0001 for drivers) is assigned automatically once verification is complete.`,
  },
  {
    topic: "referral_rules",
    triggers: [
      "referral code", "referral reward", "referral bonus", "invite friend",
      "how referral works", "1% referral", "residual revenue",
    ],
    answer: "",
    dynamicAnswer: async () => {
      const p = await loadLiveHubPolicySnapshot();
      const userPct = (p.userReferralCommissionRate * 100).toFixed(
        Number.isInteger(p.userReferralCommissionRate * 100) ? 0 : 2
      );
      const agentPct = (p.agentReferralCommissionRate * 100).toFixed(
        Number.isInteger(p.agentReferralCommissionRate * 100) ? 0 : 2
      );
      return (
        `SESE Referral Program Rules:\n\n` +
        `• Unified Code: You share a single referral code (e.g. MB4321) across customer and driver modes.\n` +
        `• Residual Revenue: Standard referrers earn ${userPct}% residual revenue from completed base fares (${agentPct}% for approved agents/staff).\n` +
        `• Active Windows: Standard users enjoy a ${p.standardReferralDurationDays}-day active referral window (${p.agentReferralDurationDays} days for agents/staff).\n` +
        `• Referral Cash-Out Thresholds: Minimum ${nairaFloat(p.minReferralCashOutNaira)}, maximum ${nairaFloat(p.maxDailyReferralCashOutNaira)} per day.`
      );
    },
  },
  {
    topic: "calling_and_chat",
    triggers: [
      "in app call", "voice call", "call driver", "call customer", "chat rule", "voice note",
    ],
    answer:
      `In-App Audio Calling & Chat Standards:\n\n` +
      `• In-App VoIP Calling: Calls are powered by encrypted WebRTC / Agora RTC without revealing raw cellular phone numbers.\n` +
      `• Trip Chat: Restricted to text messages and photos (no audio notes on trip chat).\n` +
      `• Support Chat: Supports text, photos, and voice notes up to 5MB.`,
  },
  {
    topic: "safety_emergency",
    triggers: ["sos", "panic button", "safety tools", "emergency number", "safety features"],
    answer:
      `Safety & Emergency Procedures:\n\n` +
      `• In-App SOS Panic Button: Tap the SOS icon during any active trip to alert SeSe Safety coordinators with live GPS location.\n` +
      `• Emergency Services: In immediate life-safety emergencies, please contact local emergency services (112/199) directly.`,
  },
  {
    topic: "single_account_architecture",
    triggers: [
      "single account", "customer and driver", "switch role", "unified code",
      "referral code driver", "same account",
    ],
    answer:
      `Single Unified Account Architecture:\n\n` +
      `• A user operating as both a Customer and a Driver uses a single unified account ID (users/{userId}).\n` +
      `• You share a unified referral code (e.g. MB4321) across both roles.\n` +
      `• Verification completed as a customer carries over when registering a vehicle to drive!`,
  },
  {
    topic: "payments_and_credits",
    triggers: [
      "withdraw", "withdrawal", "cash out", "cashout", "payout", "payout desk",
      "external bank payout", "bank transfer payout", "sese credits",
    ],
    answer: "",
    dynamicAnswer: async () => {
      const p = await loadLiveHubPolicySnapshot();
      const gateways = formatEnabledGateways(p);
      return (
        `Payment & Sese Credits Policy:\n\n` +
        `• Direct Trip Payments: Customer trips are paid directly per order via Cash or ${gateways} online payment. SESE does not operate a stored-value customer wallet or bank withdrawal system.\n` +
        `• Sese Credits: Driver service credits are non-withdrawable platform credits strictly used to settle dispatch commissions. Drivers can top up via ${gateways}.\n` +
        `• Active Top-Up Rules:\n${formatTopUpRulesBullets(p)}\n` +
        `• Zero Cash-Out: Sese Credits cannot be withdrawn, transferred, or cashed out.`
      );
    },
  },
  {
    topic: "fare",
    triggers: ["how much", "fare", "price", "pricing", "cost of", "charges", "calculate fare"],
    answer:
      `Fares are calculated automatically before you confirm:\n\n` +
      `Trip Fare = Base Fee + (Distance × per-km rate) + (Time × per-minute rate).\n` +
      `Base fees start from ${nairaFloat(PRICING.bicycle.base)} (Bicycle) up to ${nairaFloat(PRICING.truck.base)} (Truck). ` +
      `For a Car, the base fare is ${nairaFloat(PRICING.car.base)} plus ₦${PRICING.car.perKm}/km and ₦${PRICING.car.perMin}/min.`,
  },
  {
    topic: "how_to_book",
    triggers: [
      "how to book", "book a ride", "book delivery", "send parcel", "send package",
      "order a ride", "request ride", "request delivery", "how do i order",
    ],
    answer:
      `How to Book a Ride or Delivery:\n\n` +
      `1. Open the SeSe Ride home screen and choose Ride or Delivery.\n` +
      `2. Enter your Pickup and Drop-off addresses (or pin them on the map).\n` +
      `3. Select your vehicle category (Bicycle, Motorcycle, Tricycle/Keke, Car, Van, or Truck) and payment method (Cash, Paystack, or OPay).\n` +
      `4. Tap Confirm to dispatch nearby verified drivers (or accept driver bids in the pool).`,
  },
  {
    topic: "delivery_pin",
    triggers: [
      "delivery pin", "dropoff pin", "drop off pin", "pin code", "verify pin",
      "skip pin", "recipient pin", "receiver pin", "otp delivery",
    ],
    answer:
      `Delivery PIN & Drop-off Confirmation:\n\n` +
      `• When a Delivery PIN is enabled, the recipient shares the 4-digit PIN with the driver upon receiving the parcel so the driver can complete delivery.\n` +
      `• If the recipient forgot the PIN, the sender can view it on the Live Trip screen or approve drop-off directly when the driver requests drop-off approval.\n` +
      `• Never share your Delivery PIN before inspecting and receiving your parcel.`,
  },
  {
    topic: "driver_late_or_issue",
    triggers: [
      "driver late", "driver not moving", "driver stuck", "wrong route", "driver taking long",
      "driver didnt come", "driver did not come", "cant reach driver", "driver not picking",
      "no driver found", "searching long", "taking too long",
    ],
    answer:
      `Driver Delay or Live Trip Help:\n\n` +
      `• Use the in-app Chat or Call button on your Live Trip screen to contact your driver directly.\n` +
      `• If a driver has not arrived or isn't moving, you can cancel free within 3 minutes of acceptance (or tap Reassign / Boost Fare if still searching).\n` +
      `• If your driver asks for extra cash outside the agreed fare or refuses to complete a trip, reply 'Agent' with your Trip ID and we will step in right away.`,
  },
  {
    topic: "lost_item",
    triggers: [
      "lost item", "forgot my", "left my", "left bag", "left phone", "forgot phone",
      "missing item", "lost property", "forgot something",
    ],
    answer:
      `Lost Item in a Vehicle:\n\n` +
      `1. Open Trips → History and tap the completed trip to check the driver's details.\n` +
      `2. If the trip ended recently, use the in-app Contact / Call option to coordinate a return with your driver.\n` +
      `3. If you can no longer reach the driver, reply 'Agent' with your Trip ID and a description of the item so our team can contact the driver immediately.`,
  },
  {
    topic: "payment_troubleshooting",
    triggers: [
      "payment failed", "card declined", "opay failed", "opay not working", "paystack failed",
      "double charge", "charged twice", "debited", "overcharged", "switch to cash",
      "checkout failed", "bank transfer", "payment pending",
    ],
    answer:
      `Payment & Checkout Troubleshooting:\n\n` +
      `• Pending OPay / Paystack Payment: Tap "I've Paid — Verify" on the checkout screen or wait 30 seconds for automatic confirmation.\n` +
      `• Card / Checkout Failed: Try switching between Paystack and OPay, using the Browser fallback button, or switching the trip to Cash.\n` +
      `• Debited Twice or Uncredited Top-Up: Automatic gateway verification prevents duplicate settlement, and any failed debit reverses within 24 hours. Reply 'Agent' with your payment reference if you need a manual trace.`,
  },
  {
    topic: "bidding_and_pool",
    triggers: [
      "bid", "bidding", "counter offer", "order pool", "marketplace", "boost fare",
      "driver offer", "accept bid", "reject bid",
    ],
    answer:
      `Order Pool & Bidding Guide:\n\n` +
      `• Customers can boost their fare or review driver bids when an order enters the pool — accepting a bid assigns that driver immediately at the agreed fare.\n` +
      `• Drivers can view nearby open orders in the Order Pool, submit a bid, and wait for the customer's confirmation before heading to pickup.`,
  },
  {
    topic: "waiting_and_split",
    triggers: [
      "waiting fee", "waiting time", "split payment", "receiver pays", "sender pays",
    ],
    answer:
      `Waiting Fees & Split Payments:\n\n` +
      `• Waiting Time: Drivers wait free for the grace period after arriving at pickup; extended waiting beyond the grace window may incur a per-minute waiting fee shown on the trip receipt.\n` +
      `• Payment Modes: Deliveries support Sender Pays, Receiver Pays, or Split Payment (shared between sender and receiver).`,
  },
  {
    topic: "driver_go_online_issues",
    triggers: [
      "cant go online", "cannot go online", "unable to go online", "not receiving orders",
      "no orders", "floating bubble", "overlay permission", "gps not working", "location permission",
      "expired document", "renew document", "document renewal",
    ],
    answer: "",
    dynamicAnswer: async () => {
      const p = await loadLiveHubPolicySnapshot();
      return (
        `Driver Online & Dispatch Checklist:\n\n` +
        `1. Verification: Make sure your Driver Profile AND at least one Vehicle are Approved, and no documents (Driver's License, Vehicle License, Insurance, Inspection) are expired — renew expired docs under Profile → Document Compliance.\n` +
        `2. Sese Credits: Ensure your Sese Credits balance is at least ${nairaFloat(p.minWalletBalanceToOnline)}.\n` +
        `3. Permissions: Enable Location (Allow all the time / While in use), Notifications, and Display Over Other Apps (for the floating bubble & incoming order alerts).\n` +
        `If all 3 look good and you still can't go online, reply 'Agent' and we'll inspect your account live.`
      );
    },
  },
  {
    topic: "login_and_account",
    triggers: [
      "cant login", "cannot login", "login issue", "otp not received", "verification code",
      "forgot password", "reset password", "google sign in", "suspended", "account blocked",
      "change phone", "change email", "update profile",
    ],
    answer:
      `Login, OTP & Account Help:\n\n` +
      `• Forgot Password: Tap "Forgot Password" on the login screen to receive a reset link via email.\n` +
      `• OTP Delayed: Check your spam/junk folder or SMS signal, wait 60 seconds, and tap Resend OTP.\n` +
      `• Profile Updates: Update your name, address, or photo in Profile & Settings (verified profile photos can be updated once every 180 days).\n` +
      `• Suspended or Restricted Account: Reply 'Agent' with your registered email/phone to request a compliance review.`,
  },
  {
    topic: "receipts_and_history",
    triggers: [
      "receipt", "trip history", "past trips", "invoice", "earnings", "commission history",
    ],
    answer:
      `Receipts, Trip History & Driver Earnings:\n\n` +
      `• Customers: Open the Trips tab to view completed trips, fare breakdowns, and receipts.\n` +
      `• Drivers: Open Earnings / Sese Credits to see daily/weekly totals, completed trips, and commission ledger entries.`,
  },
  {
    topic: "app_bug_or_crash",
    triggers: [
      "app crash", "black screen", "freezing", "app slow", "map not loading", "chat not working",
      "call not working", "bug", "error", "glitch",
    ],
    answer:
      `Quick App Troubleshooting:\n\n` +
      `1. Check that you have a stable mobile data or Wi-Fi connection.\n` +
      `2. Close and reopen SeSe Ride (make sure you are on the latest version).\n` +
      `3. Confirm Location, Microphone (for in-app calls), and Notification permissions are allowed in phone settings.\n` +
      `If the issue persists, reply 'Agent' and tell us which screen it happened on so our engineering team can fix it.`,
  },
  {
    topic: "capabilities",
    triggers: [
      "what can you do", "what do you do", "how can you help", "what can i ask",
      "your capabilities", "how do you work", "help menu", "what do you help with",
    ],
    standalone: true,
    answer:
      "Here's what I can help you with right away:\n\n" +
      "• Trips & Deliveries: fares, bookings, delivery PINs & cancellations\n" +
      "• Driver Sese Credits: Paystack / OPay top-ups & credit history\n" +
      "• Verification & KYC: checking account/vehicle approval & missing documents\n" +
      "• Refunds: checking automatic refunds on canceled prepaid trips\n" +
      "• Policies: Terms of Service, Privacy Policy & Referral program\n\n" +
      "Just ask about any of these, or reply 'Agent' anytime to speak with a human support agent.",
  },
  {
    topic: "greeting",
    triggers: ["hello", "hey there", "good morning", "good evening", "good afternoon", "hiya"],
    standalone: true,
    answer:
      "Hi! I am the SeSe Virtual Assistant. I can help you with trip bookings, wallet top-ups, fares, verification status, Terms of Service, and Privacy Policies. How can I assist you today?",
  },
  {
    topic: "thanks",
    triggers: ["thanks", "thank you", "cheers", "appreciate it"],
    answer: "You're very welcome! Let me know if you need anything else.",
  },
  {
    topic: "farewell",
    triggers: ["bye", "goodbye", "see you", "take care", "thats all", "nothing else"],
    standalone: true,
    answer: "Take care! Reach out anytime if you need help with trips, Sese Credits, or your account.",
  },
];

const ACKNOWLEDGMENT_PHRASES = new Set([
  "ok",
  "okay",
  "alright",
  "all right",
  "k",
  "kk",
  "got it",
  "understood",
  "noted",
  "cool",
  "sure",
  "fine",
  "sounds good",
  "no problem",
  "np",
  "yes",
  "yeah",
  "yep",
  "alright then",
  "okay then",
  "ok then",
]);

function hasWord(text: string, word: string): boolean {
  return new RegExp(`(^|\\s)${normalize(word).replace(/\s+/g, "\\s+")}($|\\s)`).test(text);
}

function bestArticle(text: string): Article | null {
  let best: Article | null = null;
  let bestScore = 0;

  if ((hasWord(text, "hi") || hasWord(text, "hey")) && text.split(" ").length <= 3) {
    return ARTICLES.find((a) => a.topic === "greeting") ?? null;
  }

  if (ACKNOWLEDGMENT_PHRASES.has(text)) {
    return {
      topic: "acknowledgment",
      triggers: [],
      answer:
        "Got it! Let me know whenever you have a question about trips, Sese Credits, verification, or anything else — or reply 'Agent' if you'd like to speak with a human agent.",
    };
  }

  if (text === "help" || text === "menu" || text === "options") {
    return ARTICLES.find((a) => a.topic === "capabilities") ?? null;
  }

  let standaloneMatch: Article | null = null;
  for (const article of ARTICLES) {
    let score = 0;
    for (const trigger of article.triggers) {
      const t = normalize(trigger);
      if (text.includes(t)) {
        score += t.includes(" ") ? 3 : 1;
      }
    }
    if (article.standalone) {
      if (score > 0 && !standaloneMatch) {
        standaloneMatch = article;
      }
      continue;
    }
    if (score > bestScore) {
      bestScore = score;
      best = article;
    }
  }
  if (bestScore >= 1 && best) return best;
  return standaloneMatch;
}

// ---------------------------------------------------------------------------
// Main Dialogue Entry Point
// ---------------------------------------------------------------------------

export async function respondTo(
  userText: string,
  ctx: BrainContext
): Promise<BrainResult> {
  const norm = normalize(userText);
  const intent = classifyIntent(userText);

  if (!norm) {
    return {
      kind: "reply",
      topic: "empty",
      intent,
      reply: "I didn't catch that — could you please rephrase your question?",
    };
  }

  // 1. Safety Concerns & Physical Disputes — Highest Priority Escalation
  if (isSafetyIssue(userText)) {
    return { kind: "escalate", reason: "safety", intent: "ride_delivery_ops" };
  }

  // 2. Explicit Human Request or Hard Legal/Fraud Escalations
  if (explicitlyWantsHuman(userText)) {
    return { kind: "escalate", reason: "user-requested", intent };
  }
  if (needsHuman(userText)) {
    return { kind: "escalate", reason: "policy", intent };
  }

  // 3. Automated Backend Tool Resolutions
  // Tool 1: Refund Check for canceled trips
  if (
    has(
      userText,
      "refund",
      "canceled trip",
      "driver canceled",
      "driver cancelled",
      "missing fare",
      "charged for canceled",
      "prepaid fare",
      "deducted fare"
    )
  ) {
    const refundResult = await checkTripRefundStatus(ctx.userId);
    if (refundResult) {
      return {
        kind: "reply",
        topic: "trip_refund_auto_resolved",
        intent: "financials_wallet",
        reply: refundResult,
      };
    }
  }

  // Tool 2: Account & Verification Status Lookup
  if (
    has(
      userText,
      "verification status",
      "am i verified",
      "my account approval",
      "my vehicle approval",
      "missing document",
      "pending review",
      "kyc status"
    )
  ) {
    const verifyResult = await checkVerificationStatus(ctx.userId);
    if (verifyResult) {
      return {
        kind: "reply",
        topic: "verification_status_lookup",
        intent: "account_verification",
        reply: verifyResult,
      };
    }
  }

  // Tool 3: Wallet History & Ledger Lookup
  if (
    has(
      userText,
      "check my balance",
      "my wallet balance",
      "my balance",
      "my credits",
      "my sese credits",
      "my transaction history",
      "my topup history",
      "my wallet history",
      "how much do i have"
    )
  ) {
    const walletResult = await checkWalletHistory(ctx.userId, ctx.userRole);
    if (walletResult) {
      return {
        kind: "reply",
        topic: "wallet_history_lookup",
        intent: "financials_wallet",
        reply: walletResult,
      };
    }
  }

  // Tool 4: Active / Recent Trip Status Lookup
  if (
    has(
      userText,
      "my trip status",
      "where is my driver",
      "where is my ride",
      "my current trip",
      "my active trip",
      "track my order",
      "status of my order",
      "my last trip",
      "my recent trip"
    )
  ) {
    const tripResult = await checkActiveOrRecentTrip(ctx.userId, ctx.userRole);
    if (tripResult) {
      return {
        kind: "reply",
        topic: "trip_status_lookup",
        intent: "ride_delivery_ops",
        reply: tripResult,
      };
    }
  }

  // 4. Contextual & Multi-turn Dialogue Awareness
  if (ctx.history && ctx.history.length > 0) {
    const lastTurn = ctx.history[ctx.history.length - 1];
    const previousText = normalize(lastTurn?.text ?? "");

    if (
      has(previousText, "sese coin", "convert", "bonus balance") &&
      has(norm, "how", "can i", "withdraw", "process")
    ) {
      return {
        kind: "reply",
        topic: "sese_coin_followup",
        intent: "financials_wallet",
        reply:
          `Sese Credits Policy:\n\n` +
          `Driver dispatch credits are non-withdrawable service units strictly used for trip commission settlement. Customer trips are paid per-order via cash or Paystack card payment.`,
      };
    }
  }

  // 5. Policy Knowledge Base Match
  const article = bestArticle(norm);
  if (article) {
    const reply = article.dynamicAnswer
      ? await article.dynamicAnswer(ctx)
      : article.answer;
    return { kind: "reply", topic: article.topic, intent, reply };
  }

  // 6. Interactive AI Guidance Response — Active AI Retention
  return {
    kind: "reply",
    topic: "general_help_guidance",
    intent,
    reply:
      "I am the SeSe Virtual Assistant and I can help you with:\n" +
      "1. Wallet Top-Up & Sese Credits (Paystack/OPay)\n" +
      "2. Trip Fares, Booking & Delivery PINs\n" +
      "3. Account Verification & Document Uploads\n" +
      "4. Terms of Service, Privacy Policy & Platform Rules\n\n" +
      "Could you please rephrase or specify your question? If you prefer to speak directly with a human support agent, just reply 'Agent'.",
  };
}
