import * as admin from "firebase-admin";
import { onSchedule } from "firebase-functions/v2/scheduler";
import { hubAdminOnCall } from "./accountGuard";
import { writeOperationalAuditLog } from "./auditLogs";
import { maskFirst4Last4 } from "./email";
import { assertHubStaffOrAdmin } from "./verification";

const db = () => admin.firestore();

// =============================================================================
// GLOBAL COUNTRY / CURRENCY CATALOG & COORDINATE RESOLVER
// =============================================================================

export interface CountryCurrencyMeta {
  countryCode: string;
  countryName: string;
  currencyCode: string;
  currencySymbol: string;
  timezone: string;
  zeroDecimal?: boolean;
}

export const PRIORITY_CURRENCIES: string[] = [
  "NGN",
  "USD",
  "GBP",
  "EUR",
  "CAD",
  "XOF",
  "XAF",
  "GHS",
  "KES",
  "ZAR",
  "UGX",
  "TZS",
  "RWF",
  "EGP",
  "MAD",
  "AED",
  "SAR",
  "INR",
  "CNY",
  "AUD",
  "BRL",
  "JPY",
];

export const ZERO_DECIMAL_CURRENCIES = new Set<string>([
  "NGN",
  "XOF",
  "XAF",
  "UGX",
  "TZS",
  "RWF",
  "JPY",
  "KRW",
]);

export const COUNTRY_CURRENCY_CATALOG: Record<string, CountryCurrencyMeta> = {
  NG: { countryCode: "NG", countryName: "Nigeria", currencyCode: "NGN", currencySymbol: "₦", timezone: "Africa/Lagos", zeroDecimal: true },
  BJ: { countryCode: "BJ", countryName: "Benin", currencyCode: "XOF", currencySymbol: "CFA", timezone: "Africa/Porto-Novo", zeroDecimal: true },
  GH: { countryCode: "GH", countryName: "Ghana", currencyCode: "GHS", currencySymbol: "GH₵", timezone: "Africa/Accra" },
  TG: { countryCode: "TG", countryName: "Togo", currencyCode: "XOF", currencySymbol: "CFA", timezone: "Africa/Lome", zeroDecimal: true },
  CI: { countryCode: "CI", countryName: "Côte d'Ivoire", currencyCode: "XOF", currencySymbol: "CFA", timezone: "Africa/Abidjan", zeroDecimal: true },
  SN: { countryCode: "SN", countryName: "Senegal", currencyCode: "XOF", currencySymbol: "CFA", timezone: "Africa/Dakar", zeroDecimal: true },
  CM: { countryCode: "CM", countryName: "Cameroon", currencyCode: "XAF", currencySymbol: "FCFA", timezone: "Africa/Douala", zeroDecimal: true },
  KE: { countryCode: "KE", countryName: "Kenya", currencyCode: "KES", currencySymbol: "KSh", timezone: "Africa/Nairobi" },
  ZA: { countryCode: "ZA", countryName: "South Africa", currencyCode: "ZAR", currencySymbol: "R", timezone: "Africa/Johannesburg" },
  UG: { countryCode: "UG", countryName: "Uganda", currencyCode: "UGX", currencySymbol: "USh", timezone: "Africa/Kampala", zeroDecimal: true },
  TZ: { countryCode: "TZ", countryName: "Tanzania", currencyCode: "TZS", currencySymbol: "TSh", timezone: "Africa/Dar_es_Salaam", zeroDecimal: true },
  RW: { countryCode: "RW", countryName: "Rwanda", currencyCode: "RWF", currencySymbol: "FRw", timezone: "Africa/Kigali", zeroDecimal: true },
  EG: { countryCode: "EG", countryName: "Egypt", currencyCode: "EGP", currencySymbol: "E£", timezone: "Africa/Cairo" },
  MA: { countryCode: "MA", countryName: "Morocco", currencyCode: "MAD", currencySymbol: "MAD", timezone: "Africa/Casablanca" },
  AE: { countryCode: "AE", countryName: "United Arab Emirates", currencyCode: "AED", currencySymbol: "AED", timezone: "Asia/Dubai" },
  SA: { countryCode: "SA", countryName: "Saudi Arabia", currencyCode: "SAR", currencySymbol: "SAR", timezone: "Asia/Riyadh" },
  US: { countryCode: "US", countryName: "United States", currencyCode: "USD", currencySymbol: "$", timezone: "America/New_York" },
  GB: { countryCode: "GB", countryName: "United Kingdom", currencyCode: "GBP", currencySymbol: "£", timezone: "Europe/London" },
  CA: { countryCode: "CA", countryName: "Canada", currencyCode: "CAD", currencySymbol: "C$", timezone: "America/Toronto" },
  DE: { countryCode: "DE", countryName: "Germany", currencyCode: "EUR", currencySymbol: "€", timezone: "Europe/Berlin" },
  FR: { countryCode: "FR", countryName: "France", currencyCode: "EUR", currencySymbol: "€", timezone: "Europe/Paris" },
  ES: { countryCode: "ES", countryName: "Spain", currencyCode: "EUR", currencySymbol: "€", timezone: "Europe/Madrid" },
  IT: { countryCode: "IT", countryName: "Italy", currencyCode: "EUR", currencySymbol: "€", timezone: "Europe/Rome" },
  NL: { countryCode: "NL", countryName: "Netherlands", currencyCode: "EUR", currencySymbol: "€", timezone: "Europe/Amsterdam" },
  IN: { countryCode: "IN", countryName: "India", currencyCode: "INR", currencySymbol: "₹", timezone: "Asia/Kolkata" },
  CN: { countryCode: "CN", countryName: "China", currencyCode: "CNY", currencySymbol: "¥", timezone: "Asia/Shanghai" },
  AU: { countryCode: "AU", countryName: "Australia", currencyCode: "AUD", currencySymbol: "A$", timezone: "Australia/Sydney" },
  BR: { countryCode: "BR", countryName: "Brazil", currencyCode: "BRL", currencySymbol: "R$", timezone: "America/Sao_Paulo" },
  JP: { countryCode: "JP", countryName: "Japan", currencyCode: "JPY", currencySymbol: "¥", timezone: "Asia/Tokyo", zeroDecimal: true },
};

export function getCountryMeta(countryCode?: string): CountryCurrencyMeta {
  const code = String(countryCode ?? "").trim().toUpperCase();
  if (code && COUNTRY_CURRENCY_CATALOG[code]) {
    return COUNTRY_CURRENCY_CATALOG[code];
  }
  return COUNTRY_CURRENCY_CATALOG.US;
}

export function getCurrencySymbol(currencyCode: string): string {
  const code = String(currencyCode ?? "").trim().toUpperCase();
  for (const meta of Object.values(COUNTRY_CURRENCY_CATALOG)) {
    if (meta.currencyCode === code) return meta.currencySymbol;
  }
  return code || "$";
}

/**
 * Resolves ISO-3166-1 alpha-2 country code from pickup latitude/longitude.
 */
export function resolveCountryFromCoordinates(
  lat: number,
  lng: number
): string | null {
  if (!Number.isFinite(lat) || !Number.isFinite(lng)) return null;
  // Benin (check narrow strip before Nigeria overlap around lng 2.5..3.9)
  if (lat >= 6.2 && lat <= 12.5 && lng >= 0.7 && lng < 2.75) return "BJ";
  // Nigeria
  if (lat >= 4.0 && lat <= 14.2 && lng >= 2.75 && lng <= 14.8) return "NG";
  // Ghana
  if (lat >= 4.7 && lat <= 11.2 && lng >= -3.3 && lng <= 1.2) return "GH";
  // Togo
  if (lat >= 6.1 && lat <= 11.2 && lng >= -0.1 && lng < 1.8) return "TG";
  // Cameroon
  if (lat >= 1.6 && lat <= 13.1 && lng >= 8.4 && lng <= 16.2) return "CM";
  // Kenya
  if (lat >= -4.7 && lat <= 5.5 && lng >= 33.9 && lng <= 41.9) return "KE";
  // South Africa
  if (lat >= -35.0 && lat <= -22.0 && lng >= 16.0 && lng <= 33.0) return "ZA";
  // UAE
  if (lat >= 22.5 && lat <= 26.2 && lng >= 51.5 && lng <= 56.5) return "AE";
  // United Kingdom
  if (lat >= 49.8 && lat <= 60.9 && lng >= -8.6 && lng <= 1.8) return "GB";
  // United States (contiguous)
  if (lat >= 24.5 && lat <= 49.4 && lng >= -125.0 && lng <= -66.9) return "US";
  // Canada
  if (lat >= 41.6 && lat <= 83.1 && lng >= -141.0 && lng <= -52.6) return "CA";
  return null;
}

// =============================================================================
// PURE CURRENCY CONVERSION & WEEKLY COUNTRY PRICING CALIBRATION
// =============================================================================

export interface FxConversionResult {
  fromCurrency: string;
  toCurrency: string;
  originalAmount: number;
  convertedAmount: number;
  appliedFxRate: number;
}

export function convertCurrencyAmount(
  amount: number,
  fromCurrency: string,
  toCurrency: string,
  usdBaseRates: Record<string, number>
): FxConversionResult {
  const from = String(fromCurrency || "USD").trim().toUpperCase();
  const to = String(toCurrency || from).trim().toUpperCase();
  const safeAmt = Number.isFinite(amount) && amount >= 0 ? amount : 0;

  if (from === to || safeAmt === 0) {
    return {
      fromCurrency: from,
      toCurrency: to,
      originalAmount: safeAmt,
      convertedAmount: safeAmt,
      appliedFxRate: 1,
    };
  }

  const fromRate = from === "USD" ? 1 : Number(usdBaseRates[from] ?? 0);
  const toRate = to === "USD" ? 1 : Number(usdBaseRates[to] ?? 0);
  if (!Number.isFinite(fromRate) || fromRate <= 0 || !Number.isFinite(toRate) || toRate <= 0) {
    throw new Error(`Missing FX rate for pair ${from}->${to}`);
  }

  const appliedFxRate = Number((toRate / fromRate).toFixed(6));
  const rawConverted = (safeAmt / fromRate) * toRate;
  const convertedAmount = ZERO_DECIMAL_CURRENCIES.has(to)
    ? Math.round(rawConverted)
    : Number(rawConverted.toFixed(2));

  return {
    fromCurrency: from,
    toCurrency: to,
    originalAmount: safeAmt,
    convertedAmount,
    appliedFxRate,
  };
}

export interface CountryPricingEntry {
  countryCode: string;
  countryName: string;
  currencyCode: string;
  currencySymbol: string;
  baseFare: number;
  perKmRate: number;
  perMinuteRate: number;
  minimumRideFare: number;
  minimumCourierFare: number;
  minimumTopUp: number;
  minimumReferralWithdrawal: number;
  autoCalibrateWeekly: boolean;
}

const DEFAULT_USD_PRICING_BASELINE = {
  baseFare: 1.5,
  perKmRate: 0.45,
  perMinuteRate: 0.08,
  minimumRideFare: 2.5,
  minimumCourierFare: 2.0,
  minimumTopUp: 3.0,
  minimumReferralWithdrawal: 5.0,
};

const CALIBRATED_COUNTRY_CODES = [
  "NG",
  "BJ",
  "GH",
  "US",
  "GB",
  "CA",
  "KE",
  "ZA",
  "AE",
  "DE",
];

function roundLocalizedAmount(amount: number, currencyCode: string): number {
  if (ZERO_DECIMAL_CURRENCIES.has(currencyCode)) {
    if (amount >= 500) return Math.round(amount / 50) * 50;
    if (amount >= 100) return Math.round(amount / 10) * 10;
    return Math.max(1, Math.round(amount));
  }
  return Number(Math.max(0.1, amount).toFixed(2));
}

export function buildCalibratedCountryPricingMap(
  usdBaseRates: Record<string, number>,
  existingCountries: Record<string, Partial<CountryPricingEntry>> = {}
): Record<string, CountryPricingEntry> {
  const result: Record<string, CountryPricingEntry> = {};

  for (const cc of CALIBRATED_COUNTRY_CODES) {
    const existing = existingCountries[cc];
    const meta = getCountryMeta(cc);
    // Preserve admin-locked country entries (`autoCalibrateWeekly === false`)
    if (existing && existing.autoCalibrateWeekly === false) {
      result[cc] = {
        countryCode: cc,
        countryName: existing.countryName || meta.countryName,
        currencyCode: existing.currencyCode || meta.currencyCode,
        currencySymbol: existing.currencySymbol || meta.currencySymbol,
        baseFare: Number(existing.baseFare ?? 0),
        perKmRate: Number(existing.perKmRate ?? 0),
        perMinuteRate: Number(existing.perMinuteRate ?? 0),
        minimumRideFare: Number(existing.minimumRideFare ?? 0),
        minimumCourierFare: Number(existing.minimumCourierFare ?? 0),
        minimumTopUp: Number(existing.minimumTopUp ?? 0),
        minimumReferralWithdrawal: Number(existing.minimumReferralWithdrawal ?? 0),
        autoCalibrateWeekly: false,
      };
      continue;
    }

    const rate = meta.currencyCode === "USD"
      ? 1
      : Number(usdBaseRates[meta.currencyCode] ?? 0);
    if (!Number.isFinite(rate) || rate <= 0) continue;

    result[cc] = {
      countryCode: cc,
      countryName: meta.countryName,
      currencyCode: meta.currencyCode,
      currencySymbol: meta.currencySymbol,
      baseFare: roundLocalizedAmount(
        DEFAULT_USD_PRICING_BASELINE.baseFare * rate,
        meta.currencyCode
      ),
      perKmRate: roundLocalizedAmount(
        DEFAULT_USD_PRICING_BASELINE.perKmRate * rate,
        meta.currencyCode
      ),
      perMinuteRate: roundLocalizedAmount(
        DEFAULT_USD_PRICING_BASELINE.perMinuteRate * rate,
        meta.currencyCode
      ),
      minimumRideFare: roundLocalizedAmount(
        DEFAULT_USD_PRICING_BASELINE.minimumRideFare * rate,
        meta.currencyCode
      ),
      minimumCourierFare: roundLocalizedAmount(
        DEFAULT_USD_PRICING_BASELINE.minimumCourierFare * rate,
        meta.currencyCode
      ),
      minimumTopUp: roundLocalizedAmount(
        DEFAULT_USD_PRICING_BASELINE.minimumTopUp * rate,
        meta.currencyCode
      ),
      minimumReferralWithdrawal: roundLocalizedAmount(
        DEFAULT_USD_PRICING_BASELINE.minimumReferralWithdrawal * rate,
        meta.currencyCode
      ),
      autoCalibrateWeekly: true,
    };
  }

  result.DEFAULT = {
    countryCode: "DEFAULT",
    countryName: "Global Default (USD Baseline)",
    currencyCode: "USD",
    currencySymbol: "$",
    ...DEFAULT_USD_PRICING_BASELINE,
    autoCalibrateWeekly: true,
  };

  return result;
}

// =============================================================================
// SECRET KEY RESOLUTION & EXTERNAL FETCH
// =============================================================================

function isValidRawKey(v: unknown): v is string {
  return typeof v === "string" && v.trim().length >= 8 && !v.includes("•");
}

export async function getExchangeRateApiKey(): Promise<string> {
  const paths = [
    "secure_secrets/exchange_rate_config",
    "system_config/exchange_rate_secrets",
    "system_config/remote_keys",
  ];
  for (const p of paths) {
    try {
      const snap = await db().doc(p).get();
      if (!snap.exists) continue;
      const d = snap.data() ?? {};
      const raw = d.exchangeRateApiKey ?? d.apiKey;
      if (isValidRawKey(raw)) return raw.trim();
    } catch {
      // ignore and continue fallback chain
    }
  }
  const envKey = process.env.EXCHANGE_RATE_API_KEY ?? "";
  return isValidRawKey(envKey) ? envKey.trim() : "";
}

function nextUtcMidnightIso(from = new Date()): string {
  const d = new Date(
    Date.UTC(from.getUTCFullYear(), from.getUTCMonth(), from.getUTCDate() + 1, 0, 0, 0)
  );
  return d.toISOString();
}

export async function fetchAndCacheExchangeRates(params?: {
  triggeredBy?: string;
}): Promise<{
  success: boolean;
  source: string;
  currencyCount: number;
  rates: Record<string, number>;
  error?: string;
}> {
  const apiKey = await getExchangeRateApiKey();
  const docRef = db().doc("system_config/exchange_rates");
  const existingSnap = await docRef.get().catch(() => null);
  const existingRates =
    existingSnap?.exists && existingSnap.data()?.rates
      ? (existingSnap.data()!.rates as Record<string, number>)
      : {};

  const endpoints: Array<{ url: string; source: string }> = [];
  if (apiKey) {
    endpoints.push({
      url: `https://v6.exchangerate-api.com/v6/${encodeURIComponent(apiKey)}/latest/USD`,
      source: "exchangerate-api-v6",
    });
  }
  endpoints.push({
    url: "https://open.er-api.com/v6/latest/USD",
    source: "open-er-api",
  });

  let fetchedRates: Record<string, number> | null = null;
  let usedSource = "";
  let lastError = "";

  for (const ep of endpoints) {
    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(), 12000);
    try {
      const res = await fetch(ep.url, { signal: controller.signal });
      if (!res.ok) {
        lastError = `HTTP ${res.status} from ${ep.source}`;
        continue;
      }
      const json = (await res.json()) as {
        result?: string;
        conversion_rates?: Record<string, number>;
        rates?: Record<string, number>;
      };
      const rawRates = json.conversion_rates ?? json.rates;
      if (rawRates && typeof rawRates === "object" && Number(rawRates.USD) > 0) {
        const cleaned: Record<string, number> = {};
        for (const [k, v] of Object.entries(rawRates)) {
          const code = k.trim().toUpperCase();
          const num = Number(v);
          if (code.length === 3 && Number.isFinite(num) && num > 0) {
            cleaned[code] = num;
          }
        }
        cleaned.USD = 1;
        fetchedRates = cleaned;
        usedSource = ep.source;
        break;
      }
      lastError = `Unexpected payload from ${ep.source}`;
    } catch (err) {
      lastError = err instanceof Error ? err.message : String(err);
    } finally {
      clearTimeout(timeout);
    }
  }

  const now = admin.firestore.FieldValue.serverTimestamp();
  const nextSyncAt = nextUtcMidnightIso();

  if (fetchedRates) {
    await docRef.set(
      {
        baseCurrency: "USD",
        rates: fetchedRates,
        lastSuccessfulRates: fetchedRates,
        priorityCurrencies: PRIORITY_CURRENCIES,
        lastSyncedAt: now,
        updatedAt: now,
        nextSyncAt,
        syncStatus: "ok",
        source: usedSource,
        lastTriggeredBy: params?.triggeredBy ?? "schedule_daily_00_00",
        lastError: "",
      },
      { merge: true }
    );
    return {
      success: true,
      source: usedSource,
      currencyCount: Object.keys(fetchedRates).length,
      rates: fetchedRates,
    };
  }

  // Retain previous valid rates untouched if external fetch fails
  await docRef.set(
    {
      syncStatus: "degraded",
      lastError,
      nextSyncAt,
      updatedAt: now,
    },
    { merge: true }
  );

  return {
    success: false,
    source: "cached_fallback",
    currencyCount: Object.keys(existingRates).length,
    rates: existingRates,
    error: lastError,
  };
}

export async function getCachedExchangeRates(): Promise<Record<string, number>> {
  try {
    const snap = await db().doc("system_config/exchange_rates").get();
    if (snap.exists) {
      const d = snap.data() ?? {};
      const rates = (d.rates ?? d.lastSuccessfulRates) as
        | Record<string, number>
        | undefined;
      if (rates && typeof rates === "object" && Object.keys(rates).length > 0) {
        return rates;
      }
    }
  } catch (err) {
    console.warn("getCachedExchangeRates read failed:", err);
  }
  return { USD: 1 };
}

export async function runWeeklyCountryPricingCalibration(triggeredBy = "schedule_weekly_monday"): Promise<{
  calibratedCountries: string[];
}> {
  const rates = await getCachedExchangeRates();
  const pricingRef = db().doc("system_config/country_pricing");
  const existingSnap = await pricingRef.get().catch(() => null);
  const existingCountries =
    existingSnap?.exists && existingSnap.data()?.countries
      ? (existingSnap.data()!.countries as Record<string, Partial<CountryPricingEntry>>)
      : {};

  const calibrated = buildCalibratedCountryPricingMap(rates, existingCountries);
  await pricingRef.set(
    {
      baseCurrency: "USD",
      countries: calibrated,
      lastCalibratedAt: admin.firestore.FieldValue.serverTimestamp(),
      calibratedBy: triggeredBy,
    },
    { merge: true }
  );

  return { calibratedCountries: Object.keys(calibrated) };
}

// =============================================================================
// SCHEDULED & CALLABLE CLOUD FUNCTIONS
// =============================================================================

/** Daily 00:00 UTC exchange rate sync (~30 API calls/month). */
export const syncDailyExchangeRates = onSchedule(
  {
    schedule: "0 0 * * *",
    timeZone: "UTC",
    region: "us-central1",
    memory: "256MiB",
  },
  async () => {
    const result = await fetchAndCacheExchangeRates({
      triggeredBy: "schedule_daily_00_00",
    });
    console.log(
      `[syncDailyExchangeRates] success=${result.success} source=${result.source} currencies=${result.currencyCount}`
    );
  }
);

/** Weekly Monday 00:00 UTC country price-list calibration. */
export const calibrateWeeklyCountryPricing = onSchedule(
  {
    schedule: "0 0 * * 1",
    timeZone: "UTC",
    region: "us-central1",
    memory: "256MiB",
  },
  async () => {
    await fetchAndCacheExchangeRates({
      triggeredBy: "schedule_weekly_monday",
    });
    const res = await runWeeklyCountryPricingCalibration(
      "schedule_weekly_monday"
    );
    console.log(
      `[calibrateWeeklyCountryPricing] calibrated=${res.calibratedCountries.join(",")}`
    );
  }
);

/** Hub Admin callable: trigger immediate exchange rate sync (+ optional weekly pricing calibration). */
export const syncExchangeRatesNow = hubAdminOnCall<{
  recalibratePricing?: boolean;
}>(async (request) => {
  await assertHubStaffOrAdmin(request.auth);
  const actorUid = request.auth?.uid ?? "";
  const actorEmail = String(request.auth?.token.email ?? "").trim();

  const fxResult = await fetchAndCacheExchangeRates({
    triggeredBy: actorEmail || actorUid || "hub_admin",
  });

  let calibratedCountries: string[] = [];
  if (request.data?.recalibratePricing !== false && fxResult.currencyCount > 1) {
    const cal = await runWeeklyCountryPricingCalibration(
      actorEmail || actorUid || "hub_admin"
    );
    calibratedCountries = cal.calibratedCountries;
  }

  await writeOperationalAuditLog({
    actorUid,
    actorEmail,
    action: "exchange_rates_synced",
    targetCollection: "system_config",
    targetDocId: "exchange_rates",
    reason: `source=${fxResult.source}, currencies=${fxResult.currencyCount}, calibrated=${calibratedCountries.length}`,
  });

  const prioritySnapshot: Record<string, number> = {};
  for (const code of PRIORITY_CURRENCIES) {
    if (fxResult.rates[code] !== undefined) {
      prioritySnapshot[code] = fxResult.rates[code];
    }
  }

  return {
    success: fxResult.success,
    source: fxResult.source,
    currencyCount: fxResult.currencyCount,
    priorityRates: prioritySnapshot,
    calibratedCountries,
    ...(fxResult.error ? { error: fxResult.error } : {}),
  };
});

/** Hub Admin callable: save Exchange Rate API Key to locked `secure_secrets/exchange_rate_config` & auto-sync. */
export const saveExchangeRateApiKey = hubAdminOnCall<{ apiKey: string }>(
  async (request) => {
    await assertHubStaffOrAdmin(request.auth);
    const actorUid = request.auth?.uid ?? "";
    const actorEmail = String(request.auth?.token.email ?? "").trim();
    const rawKey = String(request.data?.apiKey ?? "").trim();

    if (!isValidRawKey(rawKey)) {
      return { success: false, error: "Invalid Exchange Rate API key." };
    }

    const masked = maskFirst4Last4(rawKey);
    const now = admin.firestore.FieldValue.serverTimestamp();

    await Promise.all([
      db()
        .doc("secure_secrets/exchange_rate_config")
        .set(
          {
            exchangeRateApiKey: rawKey,
            exchangeRateApiKeyMasked: masked,
            configured: true,
            updatedAt: now,
            updatedBy: actorEmail || actorUid,
          },
          { merge: true }
        ),
      db()
        .doc("system_config/remote_keys")
        .set(
          {
            exchangeRateApiKeyConfigured: true,
            exchangeRateApiKeyMasked: masked,
            updatedAt: now,
          },
          { merge: true }
        ),
    ]);

    const syncResult = await fetchAndCacheExchangeRates({
      triggeredBy: `key_saved:${actorEmail || actorUid}`,
    });

    return {
      success: true,
      maskedPreview: masked,
      synced: syncResult.success,
      currencyCount: syncResult.currencyCount,
    };
  }
);
