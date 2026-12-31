import * as admin from "firebase-admin";
import { createHmac, timingSafeEqual } from "node:crypto";
import { HttpsError, onRequest } from "firebase-functions/v2/https";

import { requireAccountActive, guardedOnCall, hubAdminOnCall } from "./accountGuard";
import { assertHubStaffOrAdmin } from "./verification";

/**
 * Paystack Collections (inline card, bank transfer, USSD, mobile money).
 *
 * Money flow (zero-trust — the client NEVER touches amounts):
 *   1. `initializePayment` (callable): validates the caller + amount, mints a
 *      `payment_intents/{reference}` doc (PENDING), and initializes the
 *      transaction with Paystack. Returns the hosted `authorizationUrl` the
 *      app opens for the user to pay.
 *   2. User pays on Paystack's hosted checkout (test mode accepts test cards).
 *   3. `verifyPayment` (callable): verifies the reference server-side with
 *      Paystack, checks the amount/currency match the intent, then credits
 *      `wallets/{uid}` EXACTLY ONCE (idempotent) and writes the wallet
 *      transaction record.
 *   4. `paystackWebhook` (HTTPS): same settlement driven by Paystack's
 *      `charge.success` event (signature-verified). Either path settles;
 *      the second one no-ops via the idempotency guard.
 *
 * Secrets: the Paystack SECRET key lives ONLY here, read from
 * `process.env.PAYSTACK_API_KEY` (plain `.env` var, git-ignored) with a
 * fallback to `process.env.PAYSTACK_SECRET_KEY`.
 * The public key (`pk_test_...`) is safe to embed in the client.
 */

const db = () => admin.firestore();

const PAYSTACK_BASE =
  process.env.PAYSTACK_BASE_URL ?? "https://api.paystack.co";

/** Floor/ceiling per direct trip payment in kobo (₦100 – ₦500,000). */
const MIN_AMOUNT_KOBO = 10_000;
const MAX_TRIP_PAYMENT_KOBO = 50_000_000;

/** Default driver Sese Credits top-up policy (overridden live by system_configs/financials). */
export interface TopUpPolicyConfig {
  minTopUpAmount: number; // Naira (default 1300)
  maxTopUpAmount: number; // Naira (default 20000)
  maxDailyTopUps: number; // Successful top-ups per WAT day (default 3)
  topUpCooldownMinutes: number; // Min minutes between consecutive top-ups (default 60)
  enforceTopUpFrequencyLimits: boolean; // Default true
}

export const DEFAULT_TOPUP_POLICY: TopUpPolicyConfig = {
  minTopUpAmount: 1300,
  maxTopUpAmount: 20000,
  maxDailyTopUps: 3,
  topUpCooldownMinutes: 60,
  enforceTopUpFrequencyLimits: true,
};

const TOPUP_TX_TYPES = new Set([
  "credit_topup",
  "driver_credit_topup",
  "wallet_topup",
  "topup",
]);

function formatNairaShort(amountNaira: number): string {
  const rounded = Math.round(amountNaira * 100) / 100;
  const hasDecimals = Math.abs(rounded - Math.trunc(rounded)) > 0.001;
  return `₦${rounded.toLocaleString("en-NG", {
    minimumFractionDigits: hasDecimals ? 2 : 0,
    maximumFractionDigits: hasDecimals ? 2 : 0,
  })}`;
}

export function formatIntervalMinutes(minutes: number): string {
  if (minutes >= 60 && minutes % 60 === 0) {
    const hrs = minutes / 60;
    return hrs === 1 ? "1 hour" : `${hrs} hours`;
  }
  return minutes === 1 ? "1 minute" : `${minutes} minutes`;
}

/** WAT (Africa/Lagos, UTC+1) calendar day bucket for consistent daily limits. */
function watDayIndex(epochMs: number): number {
  return Math.floor((epochMs + 60 * 60 * 1000) / (24 * 60 * 60 * 1000));
}

export function parseTopUpPolicy(
  raw?: Record<string, unknown> | null
): TopUpPolicyConfig {
  const data = raw ?? {};
  const num = (k: string, fb: number): number =>
    typeof data[k] === "number" && Number.isFinite(data[k] as number)
      ? (data[k] as number)
      : fb;
  const minTopUp = Math.max(
    100,
    num("minTopUpAmount", DEFAULT_TOPUP_POLICY.minTopUpAmount)
  );
  const rawMax = num("maxTopUpAmount", DEFAULT_TOPUP_POLICY.maxTopUpAmount);
  const maxTopUp = rawMax < minTopUp ? minTopUp : rawMax;
  const maxDailyTopUps = Math.max(
    0,
    Math.floor(num("maxDailyTopUps", DEFAULT_TOPUP_POLICY.maxDailyTopUps))
  );
  const topUpCooldownMinutes = Math.max(
    0,
    Math.floor(
      num("topUpCooldownMinutes", DEFAULT_TOPUP_POLICY.topUpCooldownMinutes)
    )
  );
  const enforceTopUpFrequencyLimits =
    typeof data["enforceTopUpFrequencyLimits"] === "boolean"
      ? (data["enforceTopUpFrequencyLimits"] as boolean)
      : DEFAULT_TOPUP_POLICY.enforceTopUpFrequencyLimits;
  return {
    minTopUpAmount: minTopUp,
    maxTopUpAmount: maxTopUp,
    maxDailyTopUps,
    topUpCooldownMinutes,
    enforceTopUpFrequencyLimits,
  };
}

export async function loadTopUpPolicy(): Promise<TopUpPolicyConfig> {
  if (admin.apps.length === 0) return DEFAULT_TOPUP_POLICY;
  try {
    const snap = await db().collection("system_configs").doc("financials").get();
    if (snap.exists) {
      return parseTopUpPolicy(snap.data() as Record<string, unknown>);
    }
  } catch (e) {
    console.warn(`[payments] Failed to load system_configs/financials, using defaults: ${e}`);
  }
  return DEFAULT_TOPUP_POLICY;
}

/**
 * Pure validator for Driver Sese Credits top-up limits (amount bounds, daily
 * frequency cap, and cooldown spacing between consecutive top-ups).
 */
export function validateTopUpAgainstPolicy(params: {
  amountKobo: number;
  policy: TopUpPolicyConfig;
  recentSuccessTopUpMs: number[];
  nowMs?: number;
}): { ok: true } | { ok: false; code: "invalid-argument" | "resource-exhausted"; message: string } {
  const { amountKobo, policy, recentSuccessTopUpMs } = params;
  const now = params.nowMs ?? Date.now();
  const minKobo = Math.round(policy.minTopUpAmount * 100);
  const maxKobo = Math.round(policy.maxTopUpAmount * 100);

  if (!Number.isFinite(amountKobo) || amountKobo < minKobo) {
    return {
      ok: false,
      code: "invalid-argument",
      message: `Minimum top-up is ${formatNairaShort(policy.minTopUpAmount)}.`,
    };
  }
  if (amountKobo > maxKobo) {
    return {
      ok: false,
      code: "invalid-argument",
      message: `Maximum top-up is ${formatNairaShort(policy.maxTopUpAmount)} per transaction.`,
    };
  }

  if (policy.enforceTopUpFrequencyLimits) {
    const todayIdx = watDayIndex(now);
    const todaysCount = recentSuccessTopUpMs.filter(
      (ms) => Number.isFinite(ms) && watDayIndex(ms) === todayIdx
    ).length;

    if (policy.maxDailyTopUps > 0 && todaysCount >= policy.maxDailyTopUps) {
      return {
        ok: false,
        code: "resource-exhausted",
        message: `Daily top-up limit reached (${todaysCount}/${policy.maxDailyTopUps} top-ups used today). Please try again tomorrow.`,
      };
    }

    if (policy.topUpCooldownMinutes > 0 && recentSuccessTopUpMs.length > 0) {
      const latestMs = Math.max(...recentSuccessTopUpMs.filter((ms) => Number.isFinite(ms)));
      if (Number.isFinite(latestMs)) {
        const cooldownMs = policy.topUpCooldownMinutes * 60 * 1000;
        const elapsedMs = now - latestMs;
        if (elapsedMs >= 0 && elapsedMs < cooldownMs) {
          const remainingMins = Math.max(1, Math.ceil((cooldownMs - elapsedMs) / 60000));
          const intervalLabel = formatIntervalMinutes(policy.topUpCooldownMinutes);
          return {
            ok: false,
            code: "resource-exhausted",
            message: `Please wait ${remainingMins} minute${remainingMins === 1 ? "" : "s"} before making another top-up (minimum ${intervalLabel} interval between top-ups).`,
          };
        }
      }
    }
  }

  return { ok: true };
}

type PaymentPurpose = "driver_credit" | "trip_payment";

async function paystackSecret(): Promise<string> {
  // Prefer Hub-managed secret in system_config/paystack_secrets so admin
  // updates in SeseHub take effect immediately even if .env holds a fallback.
  if (admin.apps.length > 0) {
    try {
      const snap = await db().collection("system_config").doc("paystack_secrets").get();
      if (snap.exists) {
        const sec = String(snap.data()?.secretKey ?? "").trim();
        if (sec) return sec;
      }
    } catch (_) {}
  }

  const envSecret =
    process.env.PAYSTACK_API_KEY ?? process.env.PAYSTACK_SECRET_KEY;
  if (envSecret && envSecret.trim()) {
    return envSecret.trim();
  }

  throw new HttpsError("failed-precondition", "PAYSTACK_NOT_CONFIGURED");
}

// OPay Cashier API base URL.
// Live (production): https://liveapi.opaycheckout.com
// Sandbox (testing): https://testapi.opaycheckout.com
// The old "cashierapi.opaycheckout.com" domain no longer resolves (NXDOMAIN).
const DEFAULT_OPAY_LIVE_BASE = "https://liveapi.opaycheckout.com";
const DEFAULT_OPAY_SANDBOX_BASE = "https://testapi.opaycheckout.com";
const DEFAULT_OPAY_WEBHOOK_URL = "https://opaywebhook-23bmurvu5a-uc.a.run.app";

export interface OPayConfig {
  secretKey: string;
  publicKey: string;
  merchantId: string;
  baseUrl: string;
  baseUrlExplicit: boolean;
}

export async function opayConfig(): Promise<OPayConfig> {
  let secret = "";
  let publicKey = "";
  let merchantId = "";
  let baseUrl = (process.env.OPAY_BASE_URL ?? "").trim();
  let baseUrlExplicit = baseUrl.length > 0;

  // 1. Check Hub-managed system_config/opay_secrets and mirror docs first.
  if (admin.apps.length > 0) {
    try {
      const snap = await db().collection("system_config").doc("opay_secrets").get();
      if (snap.exists) {
        const d = snap.data() ?? {};
        const s = String(
          d.secretKey ?? d.secret_key ?? d.opaySecretKey ?? d.opay_secret_key ?? ""
        ).trim();
        if (s) secret = s;
        const m = String(
          d.merchantId ?? d.merchant_id ?? d.opayMerchantId ?? d.opay_merchant_id ?? ""
        ).trim();
        if (m) merchantId = m;
        const p = String(
          d.publicKey ?? d.public_key ?? d.opayPublicKey ?? d.opay_public_key ?? ""
        ).trim();
        if (p) publicKey = p;
        const explicitBase = String(d.baseUrl ?? d.opayBaseUrl ?? "").trim();
        const modeRaw = String(d.mode ?? d.environment ?? "").trim().toLowerCase();
        if (!baseUrl && explicitBase) {
          baseUrl = explicitBase;
          baseUrlExplicit = true;
        } else if (!baseUrl && typeof d.sandboxMode === "boolean") {
          baseUrl = d.sandboxMode ? DEFAULT_OPAY_SANDBOX_BASE : DEFAULT_OPAY_LIVE_BASE;
          baseUrlExplicit = true;
        } else if (!baseUrl && (modeRaw === "sandbox" || modeRaw === "test")) {
          baseUrl = DEFAULT_OPAY_SANDBOX_BASE;
          baseUrlExplicit = true;
        } else if (!baseUrl && (modeRaw === "live" || modeRaw === "production")) {
          baseUrl = DEFAULT_OPAY_LIVE_BASE;
          baseUrlExplicit = true;
        }
      }
    } catch (e) {
      console.warn("opayConfig: error reading system_config/opay_secrets:", e);
    }

    const configDocs = ["system_config/remote_keys", "system_configs/global_default", "system_config/global_default"];
    for (const docPath of configDocs) {
      if (secret && merchantId && publicKey && baseUrlExplicit) break;
      try {
        const [coll, docId] = docPath.split("/");
        const keySnap = await db().collection(coll).doc(docId).get();
        if (keySnap.exists) {
          const d = keySnap.data() ?? {};
          if (!secret) {
            const s = String(d.opaySecretKey ?? d.opay_secret_key ?? "").trim();
            if (s) secret = s;
          }
          if (!merchantId) {
            const m = String(d.opayMerchantId ?? d.opay_merchant_id ?? "").trim();
            if (m) merchantId = m;
          }
          if (!publicKey) {
            const p = String(d.opayPublicKey ?? d.opay_public_key ?? "").trim();
            if (p) publicKey = p;
          }
          if (!baseUrlExplicit && typeof d.opaySandboxMode === "boolean") {
            baseUrl = d.opaySandboxMode
              ? DEFAULT_OPAY_SANDBOX_BASE
              : DEFAULT_OPAY_LIVE_BASE;
            baseUrlExplicit = true;
          }
        }
      } catch (_) {}
    }
  }

  // 2. Fallback to environment secrets (.env / Secrets Manager).
  if (!secret) {
    secret = (process.env.OPAY_SECRET_KEY ?? process.env.OPAY_PRV_KEY ?? "").trim();
  }
  if (!publicKey) {
    publicKey = (process.env.OPAY_PUBLIC_KEY ?? process.env.OPAY_PUB_KEY ?? "").trim();
  }
  if (!merchantId) {
    merchantId = (process.env.OPAY_MERCHANT_ID ?? "").trim();
  }

  if (!secret || !merchantId || !publicKey) {
    console.error(
      `opayConfig failed: secret=${secret ? "PRESENT" : "MISSING"}, merchantId=${merchantId ? merchantId : "MISSING"}, publicKey=${publicKey ? "PRESENT" : "MISSING"}`
    );
    throw new HttpsError("failed-precondition", "OPAY_NOT_CONFIGURED");
  }

  return {
    secretKey: secret,
    publicKey,
    merchantId,
    baseUrl: baseUrl || DEFAULT_OPAY_LIVE_BASE,
    baseUrlExplicit,
  };
}

export interface OpayCashierCreatePayloadInput {
  reference: string;
  amountKobo: number;
  callbackUrl: string;
  webhookUrl?: string;
  email: string;
  uid: string;
  purpose: PaymentPurpose;
}

/**
 * Builds the request payload for OPay `/api/v1/international/cashier/create`.
 * OPay requires `amount: { total: <integer kobo>, currency }` and integer `expireAt`.
 * `returnUrl` redirects the user's browser; `callbackUrl` receives server-to-server webhooks.
 */
export function buildOpayCashierCreatePayload(input: OpayCashierCreatePayloadInput) {
  const productName =
    input.purpose === "trip_payment" ? "Trip Payment" : "Sese Credits Top-Up";
  const productDescription = "SeSe Ride Direct Checkout";
  const amountTotal = Math.round(input.amountKobo);
  const sep = input.callbackUrl.includes("?") ? "&" : "?";
  const encodedRef = encodeURIComponent(input.reference);
  const returnUrl = `${input.callbackUrl}${sep}reference=${encodedRef}`;
  const cancelUrl = `${input.callbackUrl}${sep}status=cancelled&reference=${encodedRef}`;
  const webhookUrl = (input.webhookUrl ?? process.env.OPAY_WEBHOOK_URL ?? DEFAULT_OPAY_WEBHOOK_URL).trim();
  const userName = (input.email.split("@")[0] || "SeSe User").slice(0, 64);

  return {
    country: "NG",
    reference: input.reference,
    amount: {
      total: amountTotal,
      currency: "NGN",
    },
    returnUrl,
    callbackUrl: webhookUrl,
    cancelUrl,
    expireAt: 30,
    userInfo: {
      userEmail: input.email,
      userId: input.uid,
      userName,
    },
    product: {
      name: productName,
      description: productDescription,
    },
    productList: [
      {
        productId: input.purpose,
        name: productName,
        description: productDescription,
        price: amountTotal,
        quantity: 1,
      },
    ],
  };
}

/**
 * Extracts integer Kobo amount and uppercase ISO currency from an OPay status
 * or webhook payload, handling both object `{ total, currency }` (minor unit)
 * and legacy flat string/number formats safely.
 */
export function parseOpayAmountAndCurrency(data: Record<string, unknown>): {
  paidKobo: number;
  currency: string;
} {
  const rawAmt = data["amount"];
  if (rawAmt !== null && typeof rawAmt === "object") {
    const obj = rawAmt as Record<string, unknown>;
    const currency = String(obj["currency"] ?? data["currency"] ?? "NGN").toUpperCase();
    const total = Number(obj["total"] ?? 0);
    return {
      paidKobo: Number.isFinite(total) ? Math.round(total) : 0,
      currency,
    };
  }

  const currency = String(data["currency"] ?? "NGN").toUpperCase();
  const paidNaira =
    typeof rawAmt === "number" ? rawAmt : parseFloat(String(rawAmt ?? "0"));
  return {
    paidKobo: Number.isFinite(paidNaira) ? Math.round(paidNaira * 100) : 0,
    currency,
  };
}

/**
 * Recursively sorts an object's keys alphabetically, as required by OPay's
 * HMAC-SHA512 signature algorithm for status/query endpoints.
 */
function sortObjectKeys(obj: unknown): unknown {
  if (Array.isArray(obj)) return obj.map(sortObjectKeys);
  if (obj !== null && typeof obj === "object") {
    return Object.keys(obj as Record<string, unknown>)
      .sort()
      .reduce((acc: Record<string, unknown>, key) => {
        acc[key] = sortObjectKeys((obj as Record<string, unknown>)[key]);
        return acc;
      }, {});
  }
  return obj;
}

/**
 * POSTs to the OPay Cashier API with the correct authentication strategy:
 *
 *  - Cashier Create  (/cashier/create):  `Authorization: Bearer {publicKey}`
 *    OPay accepts the raw Public Key as the Bearer token for payment initiation.
 *
 *  - Cashier Status  (/cashier/status):  `Authorization: Bearer {HMAC-SHA512}`
 *    Keys of the JSON payload must be sorted alphabetically before hashing.
 *
 * Both variants also require the `MerchantId` header.
 * Any network-level error (DNS, timeout, refused) is re-thrown as an
 * `HttpsError('unavailable', …)` so the Flutter client shows a human-readable
 * message rather than a generic "internal" fallback.
 */
async function opayPost(path: string, body: unknown, config: OPayConfig) {
  // Determine the correct Authorization strategy for this endpoint.
  const isCashierCreate = path.endsWith("/cashier/create");

  // For status/query endpoints OPay requires the payload keys sorted
  // alphabetically before computing the HMAC-SHA512 signature.
  const sortedBody = isCashierCreate ? body : sortObjectKeys(body);
  const jsonBody = JSON.stringify(sortedBody);

  // Build the Authorization header value.
  // • Cashier Create → raw Public Key Bearer token (OPay docs §Cashier Create)
  // • Cashier Status → HMAC-SHA512 of sorted JSON using the Secret Key
  const authToken = isCashierCreate
    ? config.publicKey
    : createHmac("sha512", config.secretKey)
        .update(Buffer.from(jsonBody))
        .digest("hex");

  const headers = {
    Authorization: `Bearer ${authToken}`,
    MerchantId: config.merchantId,
    "Content-Type": "application/json",
  };

  // Wrap the entire call in a try/catch so DNS failures (ENOTFOUND) and
  // network timeouts are surfaced as a typed HttpsError rather than an
  // unhandled JS TypeError that would render as a generic "internal" error
  // on the client without a human-readable message.
  try {
    const res = await fetch(`${config.baseUrl}${path}`, {
      method: "POST",
      headers,
      body: jsonBody,
    });

    const json = (await res.json().catch(() => ({}))) as {
      code?: string;
      message?: string;
      data?: Record<string, unknown>;
    };

    console.log(`opayPost ${path} → code=${json.code} message=${json.message ?? "(none)"}`);

    if (json.code === "00000" || json.code === "SUCCESS") {
      return json.data ?? {};
    }

    // OPay returned a non-success response code — surface it as a
    // failed-precondition so the Flutter _mapError case can display the
    // actual OPay error message to the driver instead of a generic fallback.
    const finalMessage = json.message ?? (res.ok ? `HTTP ${res.status}` : `HTTP ${res.status}`);
    const finalCode = json.code ?? String(res.status);
    console.error(`opayPost ${path} non-success: code=${finalCode} message=${finalMessage}`);
    throw new HttpsError(
      "failed-precondition",
      `OPay error (${finalCode}): ${finalMessage}`
    );
  } catch (e) {
    // Re-throw typed HttpsErrors unchanged so callers see the right code/message.
    if (e instanceof HttpsError) throw e;
    // Network-level failures (DNS ENOTFOUND, connection refused, timeout).
    const cause = (e as NodeJS.ErrnoException)?.code ?? "";
    const isNetwork = ["ENOTFOUND", "ECONNREFUSED", "ETIMEDOUT", "ECONNRESET"].includes(cause);
    console.error(`opayPost ${path} network error (${cause}):`, e);
    throw new HttpsError(
      "unavailable",
      isNetwork
        ? `OPay API unreachable. Check OPay service status or contact support.`
        : `OPay request failed: ${(e as Error)?.message ?? "unknown error"}`
    );
  }
}

async function opayGetStatus(reference: string, orderNo: string, config: OPayConfig) {
  const payload: Record<string, string> = {
    country: "NG",
    reference,
  };
  const cleanOrderNo = orderNo.trim();
  if (cleanOrderNo && cleanOrderNo !== reference) {
    payload.orderNo = cleanOrderNo;
  }
  return opayPost(
    "/api/v1/international/cashier/status",
    payload,
    config
  );
}

function newReference(uid: string): string {
  const rand = Math.random().toString(36).slice(2, 10);
  return `sese_${uid.slice(0, 8)}_${Date.now().toString(36)}${rand}`;
}

async function paystackPost(path: string, body: unknown, secret: string) {
  const res = await fetch(`${PAYSTACK_BASE}${path}`, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${secret}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify(body),
  });
  const json = (await res.json()) as {
    status?: boolean;
    message?: string;
    data?: Record<string, unknown>;
  };
  if (!res.ok || json.status !== true) {
    throw new HttpsError(
      "internal",
      `Paystack error: ${json.message ?? `HTTP ${res.status}`}`
    );
  }
  return json.data ?? {};
}

async function paystackGet(path: string, secret: string) {
  const res = await fetch(`${PAYSTACK_BASE}${path}`, {
    method: "GET",
    headers: { Authorization: `Bearer ${secret}` },
  });
  const json = (await res.json()) as {
    status?: boolean;
    message?: string;
    data?: Record<string, unknown>;
  };
  if (!res.ok || json.status !== true) {
    throw new HttpsError(
      "internal",
      `Paystack error: ${json.message ?? `HTTP ${res.status}`}`
    );
  }
  return json.data ?? {};
}

interface InitializePaymentData {
  amountKobo?: number;
  purpose?: string;
  tripId?: string;
  email?: string;
  transactionPin?: string;
  gateway?: "paystack" | "opay";
}

/**
 * Callable: starts a Paystack or OPay collection for the caller.
 * Returns `{ authorizationUrl, accessCode, reference, gateway }`.
 */
export const initializePayment = guardedOnCall<InitializePaymentData>(
  async (request) => {
    if (!request.auth) {
      throw new HttpsError("unauthenticated", "You must sign in to pay.");
    }
    const uid = request.auth.uid;

    // ── Security gates (must run before any business logic) ───────────────
    // App Check: rejects calls from non-genuine app builds / scripts.
    // Suspension gate: banned/suspended users cannot initiate payments even
    // when Firestore rules have not yet propagated to all SDK caches.
    await requireAccountActive(uid, "customer");

    const d = request.data ?? {};
    const gateway = d.gateway === "opay" ? "opay" : "paystack";
    const rawPurpose = String(d.purpose ?? "");
    const purpose: PaymentPurpose =
      rawPurpose === "trip_payment" ? "trip_payment" : "driver_credit";

    const amountKobo =
      typeof d.amountKobo === "number" ? Math.round(d.amountKobo) : NaN;

    if (purpose === "trip_payment") {
      if (!Number.isFinite(amountKobo) || amountKobo < MIN_AMOUNT_KOBO) {
        throw new HttpsError("invalid-argument", "Min payment ₦100");
      }
      if (amountKobo > MAX_TRIP_PAYMENT_KOBO) {
        throw new HttpsError("invalid-argument", "Max trip payment ₦500,000");
      }
    } else {
      // Enforce live Hub rules from system_configs/financials for Sese Credits top-ups:
      // min amount, max amount (default ₦20,000), max daily count (default 3/day),
      // and cooldown interval between consecutive top-ups (default 60 mins).
      const topUpPolicy = await loadTopUpPolicy();
      const recentSuccessTopUpMs: number[] = [];
      if (
        topUpPolicy.enforceTopUpFrequencyLimits &&
        (topUpPolicy.maxDailyTopUps > 0 || topUpPolicy.topUpCooldownMinutes > 0)
      ) {
        try {
          const txSnap = await db()
            .collection("wallets")
            .doc(uid)
            .collection("transactions")
            .orderBy("createdAt", "desc")
            .limit(25)
            .get();
          for (const doc of txSnap.docs) {
            const tx = doc.data();
            const txType = String(tx["type"] ?? "").toLowerCase();
            const txStatus = String(tx["status"] ?? "").toLowerCase();
            if (!TOPUP_TX_TYPES.has(txType) || txStatus !== "success") {
              continue;
            }
            const created = tx["createdAt"] as
              | admin.firestore.Timestamp
              | { toMillis?: () => number }
              | number
              | undefined;
            let ms: number | null = null;
            if (typeof created === "number" && Number.isFinite(created)) {
              ms = created;
            } else if (created && typeof (created as { toMillis?: () => number }).toMillis === "function") {
              ms = (created as { toMillis: () => number }).toMillis();
            }
            if (ms != null && Number.isFinite(ms)) {
              recentSuccessTopUpMs.push(ms);
            }
          }
        } catch (e) {
          console.warn(`[payments] Could not inspect recent top-up history for ${uid}: ${e}`);
        }
      }

      const check = validateTopUpAgainstPolicy({
        amountKobo,
        policy: topUpPolicy,
        recentSuccessTopUpMs,
      });
      if (!check.ok) {
        throw new HttpsError(check.code, check.message);
      }
    }

    const tripId = typeof d.tripId === "string" ? d.tripId.trim() : "";
    let authoritativeAmountKobo = amountKobo;
    if (purpose === "trip_payment") {
      if (!tripId) {
        throw new HttpsError(
          "invalid-argument",
          "tripId is required for trip payments."
        );
      }
      const tripSnap = await db().collection("trips").doc(tripId).get();
      if (!tripSnap.exists) {
        throw new HttpsError("not-found", "Trip not found.");
      }
      const tripData = tripSnap.data() ?? {};
      if (String(tripData["customerId"] ?? "") !== uid) {
        throw new HttpsError(
          "permission-denied",
          "You can only initiate payment for your own trip."
        );
      }
      const tripStatus = String(tripData["status"] ?? "").toUpperCase();
      if (tripStatus === "COMPLETED" || tripStatus === "CANCELLED") {
        throw new HttpsError(
          "failed-precondition",
          "This trip is already closed and cannot be paid for."
        );
      }
      // Server-authoritative fare enforcement: never let a client initiate
      // a ₦100 checkout for a higher-fare trip and flip the trip to paid.
      const tiers = Array.isArray(tripData["fareTiers"])
        ? (tripData["fareTiers"] as Array<Record<string, unknown>>)
        : [];
      const tierFare = tiers.length > 0 ? Number(tiers[0]["fareAmount"] ?? 0) : 0;
      const creditDiscount = Number(
        tripData["creditDiscountApplied"] ??
          tripData["seseCreditsDiscount"] ??
          0
      );
      const rawFareAfterDiscount = tripData["fareAfterDiscount"];
      const serverFareNaira = Number(
        (creditDiscount > 0 &&
        typeof rawFareAfterDiscount === "number" &&
        Number.isFinite(rawFareAfterDiscount) &&
        rawFareAfterDiscount >= 0
          ? rawFareAfterDiscount
          : undefined) ??
          tripData["totalFare"] ??
          tripData["totalCustomerPayable"] ??
          tripData["finalFare"] ??
          tripData["proposedFare"] ??
          tripData["fare"] ??
          tripData["baseFare"] ??
          tierFare ??
          0
      );
      const serverFareKobo =
        Number.isFinite(serverFareNaira) && serverFareNaira > 0
          ? Math.round(serverFareNaira * 100)
          : 0;
      if (serverFareKobo >= MIN_AMOUNT_KOBO && amountKobo < serverFareKobo) {
        throw new HttpsError(
          "invalid-argument",
          "Payment amount cannot be less than the authorized trip fare."
        );
      }
      if (serverFareKobo >= MIN_AMOUNT_KOBO) {
        authoritativeAmountKobo = serverFareKobo;
      }
    }

    const email =
      request.auth.token.email ??
      (typeof d.email === "string" ? d.email.trim() : "");
    if (!email || !email.includes("@")) {
      throw new HttpsError(
        "invalid-argument",
        "A valid email is required for the receipt."
      );
    }

    const reference = newReference(uid);
    const intentRef = db().collection("payment_intents").doc(reference);

    if (gateway === "opay") {
      const config = await opayConfig();
      await intentRef.set({
        reference,
        userId: uid,
        email,
        amountKobo: authoritativeAmountKobo,
        currency: "NGN",
        purpose,
        gateway: "opay",
        tripId: tripId || null,
        status: "INITIALIZED",
        opayOrderNo: null,
        authorizationUrl: null,
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      });

      let orderNo = "";
      let authorizationUrl = "";
      let resolvedBaseUrl = config.baseUrl;
      const callbackUrl =
        process.env.OPAY_CALLBACK_URL ?? "https://sese-ride.web.app/payment/callback";

      try {
        const payload = buildOpayCashierCreatePayload({
          reference,
          amountKobo: authoritativeAmountKobo,
          callbackUrl,
          email,
          uid,
          purpose,
        });
        let data: Record<string, unknown>;
        try {
          data = await opayPost(
            "/api/v1/international/cashier/create",
            payload,
            config
          );
        } catch (firstErr) {
          const msg = firstErr instanceof Error ? firstErr.message : String(firstErr);
          const isMerchantNull =
            msg.includes("00003") || msg.toLowerCase().includes("merchant is null");
          // If no explicit Live/Sandbox mode was set in Hub yet and OPay Live returned
          // `00003: merchant is null`, automatically retry once against OPay Sandbox
          // (`testapi.opaycheckout.com`) so sandbox credentials work immediately.
          if (isMerchantNull && !config.baseUrlExplicit) {
            const alternateBase =
              config.baseUrl === DEFAULT_OPAY_LIVE_BASE
                ? DEFAULT_OPAY_SANDBOX_BASE
                : DEFAULT_OPAY_LIVE_BASE;
            console.warn(
              `initializePayment(opay): ${config.baseUrl} returned merchant-not-found; retrying on ${alternateBase}`
            );
            data = await opayPost(
              "/api/v1/international/cashier/create",
              payload,
              { ...config, baseUrl: alternateBase, baseUrlExplicit: true }
            );
            resolvedBaseUrl = alternateBase;
            const detectedSandbox = alternateBase === DEFAULT_OPAY_SANDBOX_BASE;
            db()
              .collection("system_config")
              .doc("opay_secrets")
              .set(
                {
                  sandboxMode: detectedSandbox,
                  mode: detectedSandbox ? "sandbox" : "live",
                  baseUrl: alternateBase,
                  updatedAt: admin.firestore.FieldValue.serverTimestamp(),
                },
                { merge: true }
              )
              .catch(() => {});
          } else {
            throw firstErr;
          }
        }
        orderNo = String(data["orderNo"] ?? "");
        authorizationUrl = String(data["cashierUrl"] ?? "");
        if (!authorizationUrl) {
          throw new HttpsError("internal", "OPay returned no checkout URL.");
        }
        await intentRef.update({
          status: "PENDING",
          opayOrderNo: orderNo,
          opayBaseUrl: resolvedBaseUrl,
          authorizationUrl,
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        });
      } catch (e) {
        await intentRef.update({
          status: "FAILED",
          failureReason: e instanceof Error ? e.message : String(e),
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        });
        throw e;
      }

      return { authorizationUrl, accessCode: orderNo, reference, gateway: "opay" };
    }

    // Default: Paystack payment initialization
    const secret = await paystackSecret();
    await intentRef.set({
      reference,
      userId: uid,
      email,
      amountKobo: authoritativeAmountKobo,
      currency: "NGN",
      purpose,
      gateway: "paystack",
      tripId: tripId || null,
      status: "INITIALIZED",
      paystackAccessCode: null,
      paystackReference: null,
      createdAt: admin.firestore.FieldValue.serverTimestamp(),
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    });

    let accessCode = "";
    let authorizationUrl = "";
    const callbackUrl =
      process.env.PAYSTACK_CALLBACK_URL ?? "https://sesetech.com/payment/callback";

    try {
      const data = await paystackPost(
        "/transaction/initialize",
        {
          email,
          amount: authoritativeAmountKobo,
          currency: "NGN",
          reference,
          callback_url: callbackUrl,
          metadata: {
            userId: uid,
            amount: authoritativeAmountKobo,
            transactionType: purpose === "trip_payment" ? "trip_payment" : "driver_credit_topup",
            purpose,
            gateway: "paystack",
          },
        },
        secret
      );
      accessCode = String(data["access_code"] ?? "");
      authorizationUrl = String(data["authorization_url"] ?? "");
      if (!authorizationUrl) {
        throw new HttpsError("internal", "Paystack returned no checkout URL.");
      }
      await intentRef.update({
        status: "PENDING",
        paystackAccessCode: accessCode,
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      });
    } catch (e) {
      await intentRef.update({
        status: "FAILED",
        failureReason: e instanceof Error ? e.message : String(e),
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      });
      throw e;
    }

    return { authorizationUrl, accessCode, reference, gateway: "paystack" };
  }
);

/** Alias export for initializePayment */
export const initializePaystackTopUp = initializePayment;

/**
 * Settles a PENDING intent after a successful Paystack verification.
 * Idempotent: concurrent callers (verify callable + webhook) settle once —
 * the Firestore transaction bails when the intent is already SUCCEEDED.
 * Returns `{ settled: boolean, creditedKobo: number }`.
 */
async function settleIntent(
  reference: string,
  verifiedAmountKobo: number
): Promise<{ settled: boolean; creditedKobo: number }> {
  const intentRef = db().collection("payment_intents").doc(reference);
  const ledgerRef = db().collection("wallet_ledger").doc(reference);

  const settlementResult = await db().runTransaction(async (tx) => {
    // ── Idempotency Check (wallet_ledger) ──────────────────────────────
    const ledgerSnap = await tx.get(ledgerRef);
    if (ledgerSnap.exists) {
      console.log(`[payments] Duplicate webhook / settlement processing blocked for ledger: ${reference}`);
      return { settled: false, creditedKobo: 0, shouldDispatchTrip: false, tripId: "" };
    }

    const snap = await tx.get(intentRef);
    if (!snap.exists) {
      throw new HttpsError("not-found", "Payment reference not found.");
    }
    const intent = snap.data()!;
    if (intent["status"] === "SUCCEEDED") {
      return { settled: false, creditedKobo: 0, shouldDispatchTrip: false, tripId: "" };
    }
    // Allow settling PENDING/INITIALIZED — and also recover a prematurely-FAILED
    // intent if no ledger entry exists yet and the gateway authoritatively confirmed SUCCESS.
    if (
      intent["status"] !== "PENDING" &&
      intent["status"] !== "INITIALIZED" &&
      intent["status"] !== "FAILED"
    ) {
      throw new HttpsError(
        "failed-precondition",
        "This payment is no longer payable."
      );
    }

    const expected = Number(intent["amountKobo"] ?? 0);
    if (verifiedAmountKobo !== expected) {
      throw new HttpsError(
        "data-loss",
        "Paid amount does not match the payment request."
      );
    }

    const uid = String(intent["userId"] ?? "");
    if (!uid) {
      throw new HttpsError("data-loss", "Payment intent has no owner.");
    }

    const walletRef = db().collection("wallets").doc(uid);
    const tripId = typeof intent["tripId"] === "string" ? intent["tripId"].trim() : "";
    const isTripPayment = intent["purpose"] === "trip_payment" && tripId.length > 0;
    const gateway = String(intent["gateway"] ?? "paystack");

    // Pre-read trip (if trip_payment) and user inside the transaction BEFORE writes.
    let tripSnap: admin.firestore.DocumentSnapshot | null = null;
    if (isTripPayment) {
      tripSnap = await tx.get(db().collection("trips").doc(tripId));
    }

    // ── Automatic split-debt recovery (top-ups ONLY — never forgive debt for free on trip_payment) ──
    let creditKobo = verifiedAmountKobo;
    let recoveredKobo = 0;
    let seqId: string | null = null;
    try {
      const userSnap = await tx.get(db().collection("users").doc(uid));
      const userData = (userSnap.data() ?? {}) as Record<string, unknown>;
      seqId = (userData.sequentialId as string | undefined) || null;
      if (!isTripPayment) {
        const statsRaw = ((userData.splitStats ?? {}) as Record<string, unknown>);
        const debt = typeof statsRaw.splitDebtKobo === "number" && Number.isFinite(statsRaw.splitDebtKobo)
          ? Math.max(0, Math.floor(statsRaw.splitDebtKobo))
          : 0;
        if (debt > 0) {
          recoveredKobo = Math.min(debt, verifiedAmountKobo);
          creditKobo = verifiedAmountKobo - recoveredKobo;
          tx.set(
            db().collection("users").doc(uid),
            {
              splitStats: {
                splitDebtKobo: admin.firestore.FieldValue.increment(-recoveredKobo),
              },
            },
            { merge: true }
          );
        }
      }
    } catch (e) {
      console.warn(`verifyPayment: debt-recovery skipped for ${uid}: ${e}`);
      creditKobo = verifiedAmountKobo;
      recoveredKobo = 0;
    }

    const currentTripStatus = String(tripSnap?.data()?.["status"] ?? "").toUpperCase();
    const canActivateTrip =
      isTripPayment &&
      tripSnap?.exists === true &&
      (currentTripStatus === "PENDING_PAYMENT" || currentTripStatus === "");

    if (canActivateTrip) {
      const tripRef = db().collection("trips").doc(tripId);
      tx.set(
        tripRef,
        {
          paidViaCard: true,
          paymentMethod: "online",
          paymentGateway: gateway,
          paymentStatus: "paid",
          chargeStatus: "captured",
          status: "SEARCHING_DRIVER",
          broadcastReady: true,
          cashToCollect: 0,
          paidAmount: verifiedAmountKobo / 100,
          paymentReference: reference,
          paystackReference: reference,
          authorizationCode: (intent["authorizationCode"] as string | undefined) ?? null,
          verifiedAt: admin.firestore.FieldValue.serverTimestamp(),
          paidAt: admin.firestore.FieldValue.serverTimestamp(),
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          statusHistory: admin.firestore.FieldValue.arrayUnion({
            from: "pending_payment",
            to: "SEARCHING_DRIVER",
            actor: uid,
            role: "customer",
            reason: "payment_verified",
            timestamp: Date.now(),
          }),
        },
        { merge: true }
      );
    } else {
      // Driver Sese Credits top-up (or fallback credit if a trip was already cancelled before late webhook)
      tx.set(
        walletRef,
        {
          userId: uid,
          seseCredits: admin.firestore.FieldValue.increment(creditKobo / 100),
          currency: "NGN",
          lastTopUpAt: admin.firestore.FieldValue.serverTimestamp(),
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );
    }

    const txRef = walletRef.collection("transactions").doc(reference);
    tx.set(txRef, {
      type: intent["purpose"] === "trip_payment" ? "trip_payment" : "credit_topup",
      role: (intent["role"] as string) || (intent["purpose"] === "trip_payment" ? "customer" : "driver"),
      sequentialId: seqId,
      userId: seqId || uid,
      uid,
      amountKobo: verifiedAmountKobo,
      amount: verifiedAmountKobo / 100,
      status: "success",
      currency: "NGN",
      gateway,
      paymentReference: reference,
      tripId: tripId || null,
      createdAt: admin.firestore.FieldValue.serverTimestamp(),
    });
    if (recoveredKobo > 0) {
      tx.set(walletRef.collection("transactions").doc(), {
        type: "SPLIT_DEBT_RECOVERY",
        amountKobo: -recoveredKobo,
        amount: -recoveredKobo / 100,
        status: "success",
        currency: "NGN",
        note: `Recovered ₦${(recoveredKobo / 100).toLocaleString("en-NG")} of split debt from this top-up.`,
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
      });
    }

    tx.update(intentRef, {
      status: "SUCCEEDED",
      settledAt: admin.firestore.FieldValue.serverTimestamp(),
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    });

    tx.set(ledgerRef, {
      status: "success",
      reference,
      userId: uid,
      amountKobo: verifiedAmountKobo,
      timestamp: admin.firestore.FieldValue.serverTimestamp(),
    });

    return {
      settled: true,
      creditedKobo: verifiedAmountKobo,
      shouldDispatchTrip: canActivateTrip,
      tripId,
    };
  });

  if (settlementResult.settled && settlementResult.shouldDispatchTrip && settlementResult.tripId) {
    try {
      const { dispatchTrip } = await import("./trips");
      await dispatchTrip(settlementResult.tripId);
    } catch (err) {
      console.warn(`settleIntent: post-settlement dispatch failed for ${reference}: ${err}`);
    }
  }

  return {
    settled: settlementResult.settled,
    creditedKobo: settlementResult.creditedKobo,
  };
}

interface VerifyPaymentData {
  reference?: string;
}

/**
 * Callable: verifies the caller's payment with Paystack and credits the
 * wallet on success. Safe to call repeatedly (second call reports
 * `{ settled: false }`).
 */
export const verifyPayment = guardedOnCall<VerifyPaymentData>(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "You must sign in.");
  }
  // ── Security gates ────────────────────────────────────────────────────────
  await requireAccountActive(request.auth.uid, "customer");
  const reference = String(request.data?.reference ?? "").trim();
  if (!reference) {
    throw new HttpsError("invalid-argument", "reference is required.");
  }

  const intentSnap = await db()
    .collection("payment_intents")
    .doc(reference)
    .get();
  if (!intentSnap.exists) {
    throw new HttpsError("not-found", "Payment reference not found.");
  }
  if (intentSnap.data()!["userId"] !== request.auth.uid) {
    throw new HttpsError("permission-denied", "Not your payment.");
  }

  if (intentSnap.data()!["status"] === "SUCCEEDED") {
    return { settled: false, creditedKobo: 0, alreadySettled: true };
  }

  const gateway = String(intentSnap.data()!["gateway"] ?? "paystack");

  if (gateway === "opay") {
    const config = await opayConfig();
    const intentBaseUrl = String(intentSnap.data()!["opayBaseUrl"] ?? "").trim();
    const effectiveConfig: OPayConfig = intentBaseUrl
      ? { ...config, baseUrl: intentBaseUrl, baseUrlExplicit: true }
      : config;
    const orderNo = String(intentSnap.data()!["opayOrderNo"] ?? "");
    const data = await opayGetStatus(reference, orderNo, effectiveConfig);
    const opayStatus = String(data["status"] ?? "").toUpperCase();

    if (opayStatus !== "SUCCESS") {
      const isTerminalFailure = ["FAIL", "FAILED", "CLOSE", "CLOSED", "CANCELLED"].includes(
        opayStatus
      );
      if (isTerminalFailure) {
        await intentSnap.ref.update({
          status: "FAILED",
          failureReason: `OPay status: ${opayStatus}`,
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        });
        throw new HttpsError(
          "failed-precondition",
          "Payment was not successful. No money was taken from your wallet flow."
        );
      }
      // INITIAL / PENDING: do NOT mark FAILED so the user or webhook can settle once completed.
      throw new HttpsError(
        "failed-precondition",
        "Payment is still pending confirmation. Wait a moment and tap Verify again."
      );
    }
    const { paidKobo, currency } = parseOpayAmountAndCurrency(data);
    if (currency !== "NGN") {
      throw new HttpsError("data-loss", "Unexpected payment currency.");
    }
    return settleIntent(reference, paidKobo);
  }

  const secret = await paystackSecret();
  const data = await paystackGet(
    `/transaction/verify/${encodeURIComponent(reference)}`,
    secret
  );

  const paystackStatus = String(data["status"] ?? "").toLowerCase();
  if (paystackStatus !== "success") {
    const isTerminalFailure = ["failed", "abandoned", "reversed"].includes(paystackStatus);
    if (isTerminalFailure) {
      await intentSnap.ref.update({
        status: "FAILED",
        failureReason: `Paystack status: ${paystackStatus || "unknown"}`,
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      });
      throw new HttpsError(
        "failed-precondition",
        "Payment was not successful. No money was taken from your wallet flow."
      );
    }
    throw new HttpsError(
      "failed-precondition",
      "Payment is still pending confirmation. Wait a moment and tap Verify again."
    );
  }
  if (String(data["currency"] ?? "NGN") !== "NGN") {
    throw new HttpsError("data-loss", "Unexpected payment currency.");
  }

  const paidKobo = Number(data["amount"] ?? 0);
  return settleIntent(reference, paidKobo);
});

/**
 * HTTPS webhook: `charge.success` settlement driven by Paystack.
 * Verifies the `x-paystack-signature` HMAC before trusting the payload.
 * Configure the URL in the Paystack dashboard (Settings → Webhooks).
 *
 * This is the single HMAC-verified ingress for Paystack webhook events.
 */
export const paystackWebhook = onRequest(async (req, res) => {
  if (req.method !== "POST") {
    res.status(405).send("Method not allowed");
    return;
  }
  let secret = "";
  try {
    secret = await paystackSecret();
  } catch (e) {
    console.error("paystackWebhook secret error:", e);
    res.status(500).send("Payments not configured");
    return;
  }

  const signature = String(req.headers["x-paystack-signature"] ?? "");
  const rawBody: Buffer =
    (req as unknown as { rawBody?: Buffer }).rawBody ??
    Buffer.from(JSON.stringify(req.body ?? {}));
  const expected = createHmac("sha512", secret).update(rawBody).digest("hex");

  const sigBuf = Buffer.from(signature, "hex");
  const expBuf = Buffer.from(expected, "hex");
  if (
    !signature ||
    sigBuf.length === 0 ||
    sigBuf.length !== expBuf.length ||
    !timingSafeEqual(sigBuf, expBuf)
  ) {
    res.status(401).send("Invalid signature");
    return;
  }

  const event = (req.body ?? {}) as { event?: string; data?: Record<string, unknown> };
  try {
    if (event.event === "charge.success" && event.data) {
      const reference = String(event.data["reference"] ?? "");
      const amountKobo = Number(event.data["amount"] ?? 0);
      const currency = String(event.data["currency"] ?? "NGN").toUpperCase();
      if (currency !== "NGN") {
        console.warn(`paystackWebhook rejected non-NGN currency: ${currency}`);
        res.status(400).send("Unsupported currency");
        return;
      }
      if (reference && amountKobo > 0) {
        await settleIntent(reference, amountKobo);
      }
    } else if (
      (event.event === "refund.processed" ||
        event.event === "charge.dispute.create" ||
        event.event === "charge.dispute.resolve") &&
      event.data
    ) {
      const reference = String(
        event.data["transaction_reference"] ??
          (event.data["transaction"] as Record<string, unknown> | undefined)?.["reference"] ??
          event.data["reference"] ??
          ""
      ).trim();
      const amountKobo = Number(event.data["amount"] ?? 0);
      const isRefund = event.event === "refund.processed";
      const nextStatus = isRefund ? "REFUNDED" : "DISPUTED";

      if (reference) {
        const intentRef = db().collection("payment_intents").doc(reference);
        const now = admin.firestore.FieldValue.serverTimestamp();
        await db().runTransaction(async (tx) => {
          const snap = await tx.get(intentRef);
          const curStatus = String(snap.data()?.status ?? "");
          if (curStatus === nextStatus) return; // Idempotent
          tx.set(
            intentRef,
            {
              status: nextStatus,
              [`${nextStatus.toLowerCase()}At`]: now,
              [`${nextStatus.toLowerCase()}AmountKobo`]: amountKobo,
              lastWebhookEvent: event.event,
              updatedAt: now,
            },
            { merge: true }
          );
          tx.set(db().collection("financial_audit_logs").doc(), {
            action: isRefund ? "PAYSTACK_REFUND_PROCESSED" : "PAYSTACK_CHARGE_DISPUTE",
            event: event.event,
            reference,
            amountKobo,
            createdAt: now,
          });
          tx.set(db().collection("admin_alerts").doc(), {
            type: isRefund ? "payment_refund" : "payment_dispute",
            severity: "high",
            title: isRefund ? "Paystack Refund Processed" : "Paystack Dispute Opened",
            body: `Reference ${reference} marked ${nextStatus} (${Math.round(amountKobo / 100)} NGN).`,
            reference,
            read: false,
            createdAt: now,
          });
        });
      }
    }
    res.status(200).send("ok");
  } catch (e) {
    console.error(`paystackWebhook settlement failed: ${e}`);
    res.status(500).send("Internal settlement error");
  }
});

/**
 * HTTPS webhook: settlement driven by OPay Cashier events.
 * Validates the HMAC-SHA512 cryptographic signature before trusting the payload,
 * directly queries OPay status API to confirm authenticity and status,
 * and enforces strict idempotency via wallet_ledger so duplicate events never double-credit.
 */
export const opayWebhook = onRequest(async (req, res) => {
  if (req.method !== "POST") {
    res.status(405).send("Method not allowed");
    return;
  }
  let config: OPayConfig;
  try {
    config = await opayConfig();
  } catch (e) {
    console.error("opayWebhook config error:", e);
    res.status(500).send("Payments not configured");
    return;
  }

  const rawBody: Buffer =
    (req as unknown as { rawBody?: Buffer }).rawBody ??
    Buffer.from(JSON.stringify(req.body ?? {}));

  const headerSig = String(
    req.headers["sha512"] ??
    req.headers["x-opay-signature"] ??
    ""
  ).trim();
  const bodySig = String(req.body?.sha512 ?? "").trim();
  const providedSig = headerSig || bodySig;

  const payload = (req.body?.payload ?? req.body?.data ?? req.body ?? {}) as Record<string, unknown>;

  const safeCompareHex = (sigHex: string, expectedHex: string): boolean => {
    if (!sigHex || !expectedHex) return false;
    try {
      const a = Buffer.from(sigHex.toLowerCase(), "hex");
      const b = Buffer.from(expectedHex.toLowerCase(), "hex");
      return a.length > 0 && a.length === b.length && timingSafeEqual(a, b);
    } catch {
      return false;
    }
  };

  let signatureValid = false;
  if (providedSig) {
    // 1. OPay JSON body callback signature: HMAC-SHA3-512 over canonical payload fields
    if (bodySig && req.body?.payload && typeof req.body.payload === "object") {
      const p = req.body.payload as Record<string, unknown>;
      const canonical = `{Amount:"${String(p.amount ?? "")}",Currency:"${String(p.currency ?? "")}",Reference:"${String(p.reference ?? "")}",Refunded:${p.refunded ? "t" : "f"},Status:"${String(p.status ?? "")}",Timestamp:"${String(p.timestamp ?? "")}",Token:"${String(p.token ?? "")}",TransactionID:"${String(p.transactionId ?? "")}"}`;
      const sha3Expected = createHmac("sha3-512", config.secretKey).update(canonical).digest("hex");
      const sha2Expected = createHmac("sha512", config.secretKey).update(canonical).digest("hex");
      const rawPayloadExpected = createHmac("sha3-512", config.secretKey)
        .update(JSON.stringify(req.body.payload))
        .digest("hex");
      if (
        safeCompareHex(bodySig, sha3Expected) ||
        safeCompareHex(bodySig, sha2Expected) ||
        safeCompareHex(bodySig, rawPayloadExpected)
      ) {
        signatureValid = true;
      }
    }
    // 2. Header-based HMAC-SHA512 / HMAC-SHA3-512 over rawBody
    if (!signatureValid && headerSig) {
      const expectedSha512 = createHmac("sha512", config.secretKey).update(rawBody).digest("hex");
      const expectedSha3 = createHmac("sha3-512", config.secretKey).update(rawBody).digest("hex");
      if (safeCompareHex(headerSig, expectedSha512) || safeCompareHex(headerSig, expectedSha3)) {
        signatureValid = true;
      }
    }
  }

  if (!signatureValid) {
    console.error("opayWebhook invalid signature");
    res.status(401).send("Invalid signature");
    return;
  }

  const reference = String(payload.reference ?? "").trim();
  const orderNo = String(payload.orderNo ?? payload.transactionId ?? payload.token ?? "").trim();

  if (!reference) {
    res.status(400).send("Missing reference");
    return;
  }

  try {
    // Direct status confirmation with OPay status API to prevent replay/tampering
    const statusData = await opayGetStatus(reference, orderNo, config);
    if (statusData["status"] === "SUCCESS") {
      const { paidKobo, currency } = parseOpayAmountAndCurrency(statusData);
      if (currency !== "NGN") {
        console.warn(`opayWebhook rejected non-NGN currency: ${currency}`);
        res.status(400).send("Unsupported currency");
        return;
      }
      if (paidKobo > 0) {
        await settleIntent(reference, paidKobo);
      }
    }
    res.status(200).json({ code: "00000", message: "SUCCESSFUL" });
  } catch (e) {
    console.error(`opayWebhook settlement failed: ${e}`);
    res.status(500).send("Internal settlement error");
  }
});

export interface CardChargeRequest {
  uid: string;
  tripId: string;
  amountNaira: number;
}

export interface CardChargeResponse {
  success: boolean;
  reference?: string;
  failureReason?: string;
}

/**
 * Triggers an automated Paystack charge using a stored reusable card authorization code.
 * Used when a trip with card payment method transitions to IN_PROGRESS.
 */
export async function chargePaystackCardAuthorization(
  req: CardChargeRequest
): Promise<CardChargeResponse> {
  const { uid, tripId, amountNaira } = req;
  if (!uid || amountNaira <= 0) {
    return { success: false, failureReason: "INVALID_CHARGE_PARAMETERS" };
  }

  try {
    const userSnap = await db().collection("users").doc(uid).get();
    const walletSnap = await db().collection("wallets").doc(uid).get();

    const uData = userSnap.exists ? userSnap.data()! : {};
    const wData = walletSnap.exists ? walletSnap.data()! : {};

    const authCode = String(
      uData["paystackAuthorizationCode"] ??
        wData["paystackAuthorizationCode"] ??
        uData["paystackAuthCode"] ??
        ""
    ).trim();
    const email = String(
      uData["email"] ?? uData["emailAddress"] ?? `${uid}@sese.app`
    ).trim();

    if (!authCode) {
      return { success: false, failureReason: "NO_STORED_CARD" };
    }

    const secret = await paystackSecret();
    const reference = newReference(uid);
    const amountKobo = Math.round(amountNaira * 100);

    const data = await paystackPost(
      "/transaction/charge_authorization",
      {
        authorization_code: authCode,
        email,
        amount: amountKobo,
        reference,
        currency: "NGN",
        metadata: { tripId, purpose: "automated_trip_card_charge" },
      },
      secret
    );

    const status = String(data["status"] ?? "");
    if (status === "success") {
      return { success: true, reference };
    }
    return {
      success: false,
      failureReason: String(data["gateway_response"] ?? "CARD_CHARGE_FAILED"),
    };
  } catch (e: any) {
    console.warn(`chargePaystackCardAuthorization error for trip ${tripId}: ${e}`);
    return {
      success: false,
      failureReason: e?.message ?? String(e),
    };
  }
}

export function maskKeyPreview(value: string): string {
  const trimmed = value.trim();
  if (!trimmed) return "";
  if (trimmed.includes("•")) {
    if (trimmed === "••••••••••••") return trimmed;
    const firstBullet = trimmed.indexOf("•");
    const lastBullet = trimmed.lastIndexOf("•");
    const head = trimmed.slice(0, firstBullet);
    const tail = trimmed.slice(lastBullet + 1);
    if (head && tail) {
      return `${head.slice(0, 4)}••••••••${tail.slice(-4)}`;
    }
    return "••••••••••••";
  }
  if (trimmed.length > 8) {
    return `${trimmed.slice(0, 4)}••••••••${trimmed.slice(-4)}`;
  }
  if (trimmed.length > 4) {
    return `${trimmed.slice(0, 2)}••••••••${trimmed.slice(-2)}`;
  }
  return "••••••••";
}

function isUnmaskedCredential(v: unknown): v is string {
  return typeof v === "string" && v.trim().length > 0 && !v.includes("•");
}

/**
 * Hub-only callable returning sanitized Paystack and OPay configuration status
 * across Firestore (`system_config/remote_keys`, `system_config/paystack_secrets`,
 * `system_config/opay_secrets`, `system_configs/global_default`) AND backend
 * runtime environment variables (`.env` / Secrets Manager). Never returns raw
 * secret keys.
 */
export const getPaymentGatewayConfigStatus = hubAdminOnCall(async (request) => {
  await assertHubStaffOrAdmin(request.auth);

  const [
    remoteSnap,
    paystackSnap,
    opaySnap,
    globalSnap,
    resendSnap,
    exchangeSnap,
  ] = await Promise.all([
    db().collection("system_config").doc("remote_keys").get(),
    db().collection("system_config").doc("paystack_secrets").get(),
    db().collection("system_config").doc("opay_secrets").get(),
    db().collection("system_configs").doc("global_default").get(),
    db().doc("secure_secrets/resend_config").get(),
    db().collection("system_config").doc("exchange_rate_secrets").get(),
  ]);

  const remote = remoteSnap.exists ? remoteSnap.data() ?? {} : {};
  const paystackSecrets = paystackSnap.exists ? paystackSnap.data() ?? {} : {};
  const opaySecrets = opaySnap.exists ? opaySnap.data() ?? {} : {};
  const globalCfg = globalSnap.exists ? globalSnap.data() ?? {} : {};
  const resendSecrets = resendSnap.exists ? resendSnap.data() ?? {} : {};
  const exchangeSecrets = exchangeSnap.exists ? exchangeSnap.data() ?? {} : {};

  // Auto-migrate any legacy cleartext keys sitting in /system_config/remote_keys
  // into their locked write-only vaults and scrub cleartext fields from remote_keys.
  const remoteScrub: Record<string, unknown> = {};
  const migrationWrites: Promise<unknown>[] = [];

  const legacyPaystackPub = isUnmaskedCredential(remote.paystackPublicKey)
    ? remote.paystackPublicKey.trim()
    : isUnmaskedCredential(remote.paystack_public_key)
      ? remote.paystack_public_key.trim()
      : "";
  if (legacyPaystackPub) {
    if (!isUnmaskedCredential(paystackSecrets.publicKey)) {
      migrationWrites.push(
        db().collection("system_config").doc("paystack_secrets").set(
          {
            publicKey: legacyPaystackPub,
            publicMasked: maskKeyPreview(legacyPaystackPub),
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          },
          { merge: true }
        )
      );
    }
    remoteScrub.paystackPublicKey = admin.firestore.FieldValue.delete();
    remoteScrub.paystack_public_key = admin.firestore.FieldValue.delete();
    remoteScrub.paystackPublicKeyMasked = maskKeyPreview(legacyPaystackPub);
  }

  const legacyOpayPub = isUnmaskedCredential(remote.opayPublicKey)
    ? remote.opayPublicKey.trim()
    : isUnmaskedCredential(remote.opay_public_key)
      ? remote.opay_public_key.trim()
      : "";
  if (legacyOpayPub) {
    if (!isUnmaskedCredential(opaySecrets.publicKey)) {
      migrationWrites.push(
        db().collection("system_config").doc("opay_secrets").set(
          {
            publicKey: legacyOpayPub,
            publicMasked: maskKeyPreview(legacyOpayPub),
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          },
          { merge: true }
        )
      );
    }
    remoteScrub.opayPublicKey = admin.firestore.FieldValue.delete();
    remoteScrub.opay_public_key = admin.firestore.FieldValue.delete();
    remoteScrub.opayPublicKeyMasked = maskKeyPreview(legacyOpayPub);
  }

  const legacyResend = isUnmaskedCredential(remote.resendApiKey)
    ? remote.resendApiKey.trim()
    : isUnmaskedCredential(remote.resend_api_key)
      ? remote.resend_api_key.trim()
      : isUnmaskedCredential(remote.resendKey)
        ? remote.resendKey.trim()
        : "";
  if (legacyResend) {
    if (!isUnmaskedCredential(resendSecrets.resendApiKey)) {
      migrationWrites.push(
        db().doc("secure_secrets/resend_config").set(
          {
            resendApiKey: legacyResend,
            resendApiKeyMasked: maskKeyPreview(legacyResend),
            configured: true,
            migratedFromRemoteKeysAt: admin.firestore.FieldValue.serverTimestamp(),
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          },
          { merge: true }
        )
      );
    }
    remoteScrub.resendApiKey = admin.firestore.FieldValue.delete();
    remoteScrub.resend_api_key = admin.firestore.FieldValue.delete();
    remoteScrub.resendKey = admin.firestore.FieldValue.delete();
    remoteScrub.resendApiKeyConfigured = true;
    remoteScrub.resendApiKeyMasked = maskKeyPreview(legacyResend);
  }

  const legacyExchange = isUnmaskedCredential(remote.exchangeRateApiKey)
    ? remote.exchangeRateApiKey.trim()
    : isUnmaskedCredential(remote.exchange_rate_api_key)
      ? remote.exchange_rate_api_key.trim()
      : "";
  if (legacyExchange) {
    if (!isUnmaskedCredential(exchangeSecrets.apiKey)) {
      migrationWrites.push(
        db().collection("system_config").doc("exchange_rate_secrets").set(
          {
            apiKey: legacyExchange,
            exchangeRateApiKey: legacyExchange,
            apiKeyMasked: maskKeyPreview(legacyExchange),
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          },
          { merge: true }
        )
      );
    }
    remoteScrub.exchangeRateApiKey = admin.firestore.FieldValue.delete();
    remoteScrub.exchange_rate_api_key = admin.firestore.FieldValue.delete();
    remoteScrub.exchangeRateApiKeyConfigured = true;
    remoteScrub.exchangeRateApiKeyMasked = maskKeyPreview(legacyExchange);
  }

  if (Object.keys(remoteScrub).length > 0) {
    migrationWrites.push(
      db()
        .collection("system_config")
        .doc("remote_keys")
        .set(remoteScrub, { merge: true })
    );
  }
  if (migrationWrites.length > 0) {
    await Promise.allSettled(migrationWrites);
  }

  const paystackPublicKey = String(
    (isUnmaskedCredential(paystackSecrets.publicKey)
      ? paystackSecrets.publicKey
      : legacyPaystackPub ||
        (isUnmaskedCredential(globalCfg.paystackPublicKey)
          ? globalCfg.paystackPublicKey
          : process.env.PAYSTACK_PUBLIC_KEY)) ?? ""
  ).trim();

  const firestorePaystackSecret = isUnmaskedCredential(paystackSecrets.secretKey)
    ? paystackSecrets.secretKey.trim()
    : "";
  const envPaystackSecret = String(
    process.env.PAYSTACK_API_KEY ?? process.env.PAYSTACK_SECRET_KEY ?? ""
  ).trim();
  const effectivePaystackSecret = firestorePaystackSecret || envPaystackSecret;
  const paystackSecretSource = firestorePaystackSecret
    ? "firestore"
    : envPaystackSecret
      ? "env"
      : "none";

  let paystackMode: "live" | "test" | "unknown" = "unknown";
  const modeProbe = (effectivePaystackSecret || paystackPublicKey).toLowerCase();
  if (modeProbe.includes("_live_")) {
    paystackMode = "live";
  } else if (modeProbe.includes("_test_")) {
    paystackMode = "test";
  }

  const firestoreOpaySecret = String(
    (isUnmaskedCredential(opaySecrets.secretKey)
      ? opaySecrets.secretKey
      : isUnmaskedCredential(opaySecrets.secret_key)
        ? opaySecrets.secret_key
        : isUnmaskedCredential(opaySecrets.opaySecretKey)
          ? opaySecrets.opaySecretKey
          : isUnmaskedCredential(remote.opaySecretKey)
            ? remote.opaySecretKey
            : isUnmaskedCredential(globalCfg.opaySecretKey)
              ? globalCfg.opaySecretKey
              : "")
  ).trim();
  const envOpaySecret = String(
    process.env.OPAY_SECRET_KEY ?? process.env.OPAY_PRV_KEY ?? ""
  ).trim();
  const effectiveOpaySecret = firestoreOpaySecret || envOpaySecret;

  const opayPublicKey = String(
    (isUnmaskedCredential(opaySecrets.publicKey)
      ? opaySecrets.publicKey
      : isUnmaskedCredential(opaySecrets.public_key)
        ? opaySecrets.public_key
        : isUnmaskedCredential(opaySecrets.opayPublicKey)
          ? opaySecrets.opayPublicKey
          : legacyOpayPub ||
            (isUnmaskedCredential(globalCfg.opayPublicKey)
              ? globalCfg.opayPublicKey
              : process.env.OPAY_PUBLIC_KEY ?? process.env.OPAY_PUB_KEY)) ?? ""
  ).trim();

  const opayMerchantId = String(
    opaySecrets.merchantId ??
      opaySecrets.merchant_id ??
      opaySecrets.opayMerchantId ??
      remote.opayMerchantId ??
      globalCfg.opayMerchantId ??
      process.env.OPAY_MERCHANT_ID ??
      ""
  ).trim();

  const opayExplicitBase = String(
    process.env.OPAY_BASE_URL ?? opaySecrets.baseUrl ?? opaySecrets.opayBaseUrl ?? ""
  ).trim();
  const opayModeRaw = String(opaySecrets.mode ?? opaySecrets.environment ?? "").trim().toLowerCase();
  const opaySandboxMode =
    opayExplicitBase.includes("testapi") ||
    opayExplicitBase.includes("sandbox") ||
    opaySecrets.sandboxMode === true ||
    opayModeRaw === "sandbox" ||
    opayModeRaw === "test" ||
    (opaySecrets.sandboxMode === undefined && remote.opaySandboxMode === true);
  const opayBaseUrl =
    opayExplicitBase ||
    (opaySandboxMode ? DEFAULT_OPAY_SANDBOX_BASE : DEFAULT_OPAY_LIVE_BASE);

  const effectiveResendKey = String(
    (isUnmaskedCredential(resendSecrets.resendApiKey)
      ? resendSecrets.resendApiKey
      : isUnmaskedCredential(resendSecrets.apiKey)
        ? resendSecrets.apiKey
        : legacyResend || process.env.RESEND_API_KEY) ?? ""
  ).trim();

  const effectiveExchangeKey = String(
    (isUnmaskedCredential(exchangeSecrets.apiKey)
      ? exchangeSecrets.apiKey
      : isUnmaskedCredential(exchangeSecrets.exchangeRateApiKey)
        ? exchangeSecrets.exchangeRateApiKey
        : legacyExchange || process.env.EXCHANGE_RATE_API_KEY) ?? ""
  ).trim();

  // STRICT SECURITY: Never return raw public/secret API keys to any Hub client;
  // expose strictly First-4 / Last-4 masked previews (`abcd••••••••wxyz`).
  return {
    enablePaystack: remote.enablePaystack !== false,
    enableOpay: remote.enableOpay !== false,
    paystackPublicKeyConfigured: paystackPublicKey.length > 0,
    paystackPublicKeyPreview: maskKeyPreview(paystackPublicKey),
    paystackSecretConfigured: effectivePaystackSecret.length > 0,
    paystackSecretSource,
    paystackSecretPreview: maskKeyPreview(effectivePaystackSecret),
    paystackMode,
    opayMerchantId,
    opayMerchantIdConfigured: opayMerchantId.length > 0,
    opayPublicKeyConfigured: opayPublicKey.length > 0,
    opayPublicKeyPreview: maskKeyPreview(opayPublicKey),
    opaySecretConfigured: effectiveOpaySecret.length > 0,
    opaySecretSource: firestoreOpaySecret
      ? "firestore"
      : envOpaySecret
        ? "env"
        : "none",
    opaySecretPreview: maskKeyPreview(effectiveOpaySecret),
    opaySandboxMode,
    opayMode: opaySandboxMode ? "sandbox" : "live",
    opayBaseUrl,
    resendApiKeyConfigured: effectiveResendKey.length > 0,
    resendApiKeyPreview: maskKeyPreview(effectiveResendKey),
    exchangeRateApiKeyConfigured: effectiveExchangeKey.length > 0,
    exchangeRateApiKeyPreview: maskKeyPreview(effectiveExchangeKey),
  };
});
