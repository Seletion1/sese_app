import * as admin from "firebase-admin";
import { onDocumentUpdated } from "firebase-functions/v2/firestore";
import { onSchedule } from "firebase-functions/v2/scheduler";
import { HttpsError } from "firebase-functions/v2/https";
import { hubAdminOnCall } from "./accountGuard";
import {
  maskFirst4Last4,
  SendEmailAttachment,
  sendEmailViaResend,
} from "./email";
import { assertHubStaffOrAdmin } from "./verification";
import {
  DEFAULT_EMAIL_DOCUMENT_CONFIG,
  EmailDocumentTemplateConfig,
  DailyDriverStat,
  DailyCustomerStat,
  TripReceiptPdfData,
  DriverWeeklyPdfData,
  CustomerWeeklyPdfData,
  formatEmailMoney,
  formatPaymentMethod,
  formatServiceType,
  formatVehicleCategory,
  generateTripReceiptPdf,
  generateDriverWeeklyPdf,
  generateCustomerWeeklyPdf,
  resolvePositiveFare,
} from "./pdfDocuments";
import {
  getSeseInlineLogoAttachment,
  renderTripReceiptHtml,
  renderDriverWeeklyHtml,
  renderCustomerWeeklyHtml,
} from "./emailHtmlDocuments";

function buildEmailAttachments(
  pdfFilename: string,
  pdfBuffer: Buffer
): SendEmailAttachment[] {
  const inlineLogo = getSeseInlineLogoAttachment();
  return [
    ...(inlineLogo ? [inlineLogo] : []),
    { filename: pdfFilename, content: pdfBuffer, contentType: "application/pdf" },
  ];
}

const db = () => admin.firestore();

const DAY_NAMES = [
  "Monday",
  "Tuesday",
  "Wednesday",
  "Thursday",
  "Friday",
  "Saturday",
  "Sunday",
] as const;

const WEEKDAY_SHORT_TO_INDEX: Record<string, number> = {
  Mon: 0,
  Tue: 1,
  Wed: 2,
  Thu: 3,
  Fri: 4,
  Sat: 5,
  Sun: 6,
};

// ── Multi-Timezone & Template Helpers ────────────────────────────────────────

export function isValidIanaTimezone(tz: string): boolean {
  if (!tz || typeof tz !== "string") return false;
  try {
    Intl.DateTimeFormat("en-US", { timeZone: tz.trim() }).format(new Date());
    return true;
  } catch {
    return false;
  }
}

export function normalizeTimezone(tz?: string | null): string {
  const candidate = String(tz ?? "").trim();
  if (candidate && isValidIanaTimezone(candidate)) return candidate;
  return "Africa/Lagos";
}

export interface LocalClockParts {
  year: number;
  month: number;
  day: number;
  hour: number;
  weekdayIndex: number; // 0 = Monday .. 6 = Sunday
}

export function getLocalClockParts(
  date: Date,
  timeZone: string
): LocalClockParts {
  const tz = normalizeTimezone(timeZone);
  const parts = new Intl.DateTimeFormat("en-US", {
    timeZone: tz,
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
    hour: "2-digit",
    hour12: false,
    weekday: "short",
  }).formatToParts(date);

  const get = (type: string) =>
    parts.find((p) => p.type === type)?.value ?? "";
  const rawHour = parseInt(get("hour"), 10);
  return {
    year: parseInt(get("year"), 10),
    month: parseInt(get("month"), 10),
    day: parseInt(get("day"), 10),
    hour: rawHour === 24 ? 0 : rawHour,
    weekdayIndex: WEEKDAY_SHORT_TO_INDEX[get("weekday")] ?? 0,
  };
}

/**
 * Returns true when the user's local clock is in the Monday 00:00–00:59 window
 * (immediately after their local Sunday 23:59:59 cycle completed).
 */
export function isWeeklyDispatchWindow(nowUtc: Date, timeZone: string): boolean {
  const parts = getLocalClockParts(nowUtc, timeZone);
  return parts.weekdayIndex === 0 && parts.hour === 0;
}

/**
 * Resolves the UTC instant corresponding to a local calendar date at 00:00:00
 * in the given IANA timezone.
 */
function localMidnightToUtc(
  year: number,
  month: number,
  day: number,
  timeZone: string
): Date {
  // Start with UTC midnight of that calendar date and iteratively align to local 00:00
  let guessMs = Date.UTC(year, month - 1, day, 0, 0, 0);
  for (let i = 0; i < 3; i++) {
    const parts = new Intl.DateTimeFormat("en-US", {
      timeZone,
      year: "numeric",
      month: "2-digit",
      day: "2-digit",
      hour: "2-digit",
      minute: "2-digit",
      second: "2-digit",
      hour12: false,
    }).formatToParts(new Date(guessMs));
    const get = (t: string) => parseInt(parts.find((p) => p.type === t)?.value ?? "0", 10);
    const ly = get("year");
    const lm = get("month");
    const ld = get("day");
    const lh = get("hour") === 24 ? 0 : get("hour");
    const lmin = get("minute");
    const lsec = get("second");
    const renderedAsUtc = Date.UTC(ly, lm - 1, ld, lh, lmin, lsec);
    const targetAsUtc = Date.UTC(year, month - 1, day, 0, 0, 0);
    const diffMs = targetAsUtc - renderedAsUtc;
    if (diffMs === 0) break;
    guessMs += diffMs;
  }
  return new Date(guessMs);
}

export interface CompletedWeekWindow {
  startUtc: Date;
  endUtc: Date;
  weekKey: string; // e.g. 2026-11-30_to_2026-12-06
  weekRangeLabel: string; // e.g. Mon 30 Nov – Sun 06 Dec 2026
}

/**
 * Given `nowUtc` (typically Monday 00:xx local time, or any test date), returns
 * the exact UTC bounds of the most recently completed local Monday 00:00:00 ->
 * Sunday 23:59:59.999 window in `timeZone`.
 */
export function getCompletedWeekWindowUtc(
  nowUtc: Date,
  timeZone: string
): CompletedWeekWindow {
  const tz = normalizeTimezone(timeZone);
  const local = getLocalClockParts(nowUtc, tz);

  // Days back to the start of the COMPLETED Monday–Sunday week:
  // If today is Monday (weekdayIndex 0), completed week started 7 days ago.
  // If today is Tuesday (1), completed week started 8 days ago, etc.
  const daysBackToStartMonday = local.weekdayIndex + 7;
  const startCal = new Date(
    Date.UTC(local.year, local.month - 1, local.day - daysBackToStartMonday)
  );
  const endNextMonCal = new Date(
    Date.UTC(local.year, local.month - 1, local.day - local.weekdayIndex)
  );
  const endSunCal = new Date(
    Date.UTC(local.year, local.month - 1, local.day - local.weekdayIndex - 1)
  );

  const startUtc = localMidnightToUtc(
    startCal.getUTCFullYear(),
    startCal.getUTCMonth() + 1,
    startCal.getUTCDate(),
    tz
  );
  const nextMondayUtc = localMidnightToUtc(
    endNextMonCal.getUTCFullYear(),
    endNextMonCal.getUTCMonth() + 1,
    endNextMonCal.getUTCDate(),
    tz
  );
  const endUtc = new Date(nextMondayUtc.getTime() - 1);

  const pad = (n: number) => String(n).padStart(2, "0");
  const startIso = `${startCal.getUTCFullYear()}-${pad(startCal.getUTCMonth() + 1)}-${pad(startCal.getUTCDate())}`;
  const endIso = `${endSunCal.getUTCFullYear()}-${pad(endSunCal.getUTCMonth() + 1)}-${pad(endSunCal.getUTCDate())}`;

  const fmtLabel = (d: Date) =>
    new Intl.DateTimeFormat("en-GB", {
      timeZone: "UTC",
      weekday: "short",
      day: "2-digit",
      month: "short",
    }).format(d);

  return {
    startUtc,
    endUtc,
    weekKey: `${startIso}_to_${endIso}`,
    weekRangeLabel: `${fmtLabel(startCal)} – ${fmtLabel(endSunCal)} ${endSunCal.getUTCFullYear()}`,
  };
}

export function renderTemplateString(
  template: string,
  vars: Record<string, string | number>
): string {
  return String(template ?? "").replace(/\{\{(\w+)\}\}/g, (_, key) =>
    vars[key] !== undefined ? String(vars[key]) : ""
  );
}

function formatDateInTz(date: Date, timeZone: string): string {
  return new Intl.DateTimeFormat("en-GB", {
    timeZone: normalizeTimezone(timeZone),
    day: "2-digit",
    month: "short",
    year: "numeric",
    hour: "2-digit",
    minute: "2-digit",
    hour12: true,
  }).format(date);
}

function toDateSafe(v: unknown): Date | null {
  if (!v) return null;
  if (v instanceof Date) return v;
  if (typeof (v as { toDate?: () => Date }).toDate === "function") {
    return (v as { toDate: () => Date }).toDate();
  }
  if (typeof v === "string") {
    const parsed = new Date(v);
    return Number.isNaN(parsed.getTime()) ? null : parsed;
  }
  return null;
}

export async function getEmailDocumentConfig(): Promise<EmailDocumentTemplateConfig> {
  try {
    const snap = await db().doc("system_config/email_documents").get();
    if (snap.exists && snap.data()) {
      return {
        ...DEFAULT_EMAIL_DOCUMENT_CONFIG,
        ...(snap.data() as Partial<EmailDocumentTemplateConfig>),
      };
    }
  } catch (err) {
    console.warn("getEmailDocumentConfig fallback to defaults:", err);
  }
  return { ...DEFAULT_EMAIL_DOCUMENT_CONFIG };
}

// ── Weekly Aggregation Pure Helpers (for unit testing + production) ──────────

export interface RawWeeklyTrip {
  status: string;
  completedAt?: Date | null;
  createdAt?: Date | null;
  fare: number;
  commission: number;
  netEarnings: number;
  cancelledBy?: string;
}

export function aggregateDriverWeeklyTrips(
  trips: RawWeeklyTrip[],
  timeZone: string
): {
  totalAssignedTrips: number;
  completedTrips: number;
  cancelledByDriver: number;
  grossEarnings: number;
  totalCommission: number;
  netEarnings: number;
  dailyBreakdown: DailyDriverStat[];
} {
  const daily: DailyDriverStat[] = DAY_NAMES.map((dayLabel) => ({
    dayLabel,
    completedTrips: 0,
    cancelledTrips: 0,
    grossEarnings: 0,
    commission: 0,
    netEarnings: 0,
  }));

  let totalAssignedTrips = 0;
  let completedTrips = 0;
  let cancelledByDriver = 0;
  let grossEarnings = 0;
  let totalCommission = 0;
  let netEarnings = 0;

  for (const t of trips) {
    totalAssignedTrips += 1;
    const statusLower = String(t.status ?? "").toLowerCase();
    const refDate = t.completedAt ?? t.createdAt ?? new Date();
    const dayIdx = getLocalClockParts(refDate, timeZone).weekdayIndex;
    const bucket = daily[dayIdx] ?? daily[0];

    if (statusLower === "completed") {
      completedTrips += 1;
      grossEarnings += t.fare;
      totalCommission += t.commission;
      netEarnings += t.netEarnings;
      bucket.completedTrips += 1;
      bucket.grossEarnings += t.fare;
      bucket.commission += t.commission;
      bucket.netEarnings += t.netEarnings;
    } else if (
      statusLower === "cancelled_by_driver" ||
      (statusLower.includes("cancel") &&
        String(t.cancelledBy ?? "").toLowerCase() === "driver")
    ) {
      cancelledByDriver += 1;
      bucket.cancelledTrips += 1;
    }
  }

  return {
    totalAssignedTrips,
    completedTrips,
    cancelledByDriver,
    grossEarnings,
    totalCommission,
    netEarnings,
    dailyBreakdown: daily,
  };
}

export function aggregateCustomerWeeklyTrips(
  trips: RawWeeklyTrip[],
  timeZone: string
): {
  totalRequestedTrips: number;
  completedTrips: number;
  cancelledTrips: number;
  totalSpent: number;
  dailyBreakdown: DailyCustomerStat[];
} {
  const daily: DailyCustomerStat[] = DAY_NAMES.map((dayLabel) => ({
    dayLabel,
    completedTrips: 0,
    cancelledTrips: 0,
    totalSpent: 0,
  }));

  let totalRequestedTrips = 0;
  let completedTrips = 0;
  let cancelledTrips = 0;
  let totalSpent = 0;

  for (const t of trips) {
    totalRequestedTrips += 1;
    const statusLower = String(t.status ?? "").toLowerCase();
    const refDate = t.completedAt ?? t.createdAt ?? new Date();
    const dayIdx = getLocalClockParts(refDate, timeZone).weekdayIndex;
    const bucket = daily[dayIdx] ?? daily[0];

    if (statusLower === "completed") {
      completedTrips += 1;
      totalSpent += t.fare;
      bucket.completedTrips += 1;
      bucket.totalSpent += t.fare;
    } else if (statusLower.includes("cancel")) {
      cancelledTrips += 1;
      bucket.cancelledTrips += 1;
    }
  }

  return {
    totalRequestedTrips,
    completedTrips,
    cancelledTrips,
    totalSpent,
    dailyBreakdown: daily,
  };
}

interface ResolvedAccountIdentity {
  email: string;
  fullName: string;
  firstName: string;
  middleName: string;
  lastName: string;
  phoneNumber: string;
}

/**
 * Resolves canonical email, name, and phone for a user across Firestore
 * (`users/{uid}`, `drivers/{uid}`, nested `kycData`) AND Firebase Auth
 * (`admin.auth().getUser(uid)`).
 *
 * Fixes skipped receipts/weekly statements when an account authenticated via
 * Google/Email has its email on Firebase Auth (`admin.auth()`) rather than a
 * top-level `email` field in `users/{uid}` or `drivers/{uid}`.
 */
async function resolveAccountIdentityForEmail(
  uid: string,
  primaryDoc: FirebaseFirestore.DocumentData,
  secondaryDoc: FirebaseFirestore.DocumentData = {},
  explicitEmail?: unknown,
  explicitName?: unknown,
  explicitPhone?: unknown,
  primaryCollectionToBackfill?: "users" | "drivers"
): Promise<ResolvedAccountIdentity> {
  const kyc1 =
    primaryDoc.kycData && typeof primaryDoc.kycData === "object"
      ? (primaryDoc.kycData as Record<string, unknown>)
      : {};
  const kyc2 =
    secondaryDoc.kycData && typeof secondaryDoc.kycData === "object"
      ? (secondaryDoc.kycData as Record<string, unknown>)
      : {};

  const pickEmail = (...vals: unknown[]): string => {
    for (const v of vals) {
      const s = String(v ?? "").trim();
      if (s && s.includes("@") && !s.includes(" ")) return s;
    }
    return "";
  };

  let email = pickEmail(
    explicitEmail,
    primaryDoc.email,
    primaryDoc.normalizedEmail,
    kyc1.email,
    secondaryDoc.email,
    secondaryDoc.normalizedEmail,
    kyc2.email
  );

  let authDisplayName = "";
  let authPhone = "";

  if (uid) {
    const needsAuthLookup =
      !email ||
      (!primaryDoc.fullName &&
        !primaryDoc.firstName &&
        !primaryDoc.displayName &&
        !kyc1.fullName &&
        !secondaryDoc.fullName &&
        !secondaryDoc.firstName);

    if (needsAuthLookup) {
      try {
        const authUser = await admin.auth().getUser(uid);
        if (!email && authUser.email && authUser.email.includes("@")) {
          email = authUser.email.trim();
          // Heal missing email on Firestore doc so future reads resolve immediately
          if (primaryCollectionToBackfill) {
            await db()
              .collection(primaryCollectionToBackfill)
              .doc(uid)
              .set(
                {
                  email,
                  normalizedEmail: email.toLowerCase(),
                },
                { merge: true }
              )
              .catch(() => undefined);
          }
        }
        authDisplayName = String(authUser.displayName ?? "").trim();
        authPhone = String(authUser.phoneNumber ?? "").trim();
      } catch {
        // User may not exist in Auth (e.g. synthetic test UID)
      }
    }
  }

  const cleanName = (v: unknown): string => {
    const s = String(v ?? "").trim();
    if (!s || s.includes("@")) return "";
    const lower = s.toLowerCase();
    if (
      lower === "customer" ||
      lower === "sese customer" ||
      lower === "driver" ||
      lower === "sese driver" ||
      lower === "user"
    ) {
      return "";
    }
    return s;
  };

  const joinParts = (src: Record<string, unknown>): string =>
    [src.firstName, src.middleName, src.lastName]
      .map((p) => cleanName(p))
      .filter(Boolean)
      .join(" ");

  const fullName =
    cleanName(primaryDoc.fullName) ||
    joinParts(primaryDoc) ||
    cleanName(primaryDoc.displayName) ||
    cleanName(kyc1.fullName) ||
    joinParts(kyc1) ||
    cleanName(explicitName) ||
    cleanName(secondaryDoc.fullName) ||
    joinParts(secondaryDoc) ||
    cleanName(secondaryDoc.displayName) ||
    cleanName(kyc2.fullName) ||
    joinParts(kyc2) ||
    cleanName(authDisplayName);

  const tokens = fullName ? fullName.split(/\s+/).filter(Boolean) : [];
  const firstName =
    cleanName(primaryDoc.firstName) ||
    cleanName(kyc1.firstName) ||
    cleanName(secondaryDoc.firstName) ||
    tokens[0] ||
    "";
  const middleName =
    cleanName(primaryDoc.middleName) ||
    cleanName(kyc1.middleName) ||
    cleanName(secondaryDoc.middleName) ||
    (tokens.length >= 3 ? tokens.slice(1, -1).join(" ") : "");
  const lastName =
    cleanName(primaryDoc.lastName) ||
    cleanName(kyc1.lastName) ||
    cleanName(secondaryDoc.lastName) ||
    (tokens.length >= 2 ? tokens[tokens.length - 1] : "");

  const phoneNumber =
    String(
      primaryDoc.phoneNumber ??
        primaryDoc.phoneNumberE164 ??
        primaryDoc.phone ??
        kyc1.phoneNumber ??
        explicitPhone ??
        secondaryDoc.phoneNumber ??
        secondaryDoc.phoneNumberE164 ??
        authPhone ??
        ""
    ).trim() || "—";

  return {
    email,
    fullName,
    firstName,
    middleName,
    lastName,
    phoneNumber,
  };
}

// ── 1. Instant Customer Completed-Trip Receipt Trigger ───────────────────────

export const onTripCompletedSendReceipt = onDocumentUpdated(
  "trips/{tripId}",
  async (event) => {
    const before = event.data?.before.data();
    const after = event.data?.after.data();
    if (!before || !after) return;

    const beforeStatus = String(before.status ?? "").toLowerCase();
    const afterStatus = String(after.status ?? "").toLowerCase();

    // Strictly fire ONLY on transition to completed (never cancelled/expired, never repeated)
    if (beforeStatus === "completed" || afterStatus !== "completed") {
      return;
    }
    if (after.receiptEmailSent === true) {
      return;
    }

    const tpl = await getEmailDocumentConfig();
    if (!tpl.tripReceiptEnabled) {
      return;
    }

    const tripId = event.params.tripId;
    const tripRef = db().collection("trips").doc(tripId);

    // Atomic idempotency claim so concurrent updates never send duplicate receipts
    const claimed = await db().runTransaction(async (tx) => {
      const snap = await tx.get(tripRef);
      const d = snap.data();
      if (!d || String(d.status ?? "").toLowerCase() !== "completed") {
        return false;
      }
      if (d.receiptEmailSent === true || d.receiptEmailProcessing === true) {
        return false;
      }
      tx.update(tripRef, { receiptEmailProcessing: true });
      return true;
    });
    if (!claimed) return;

    try {
      const customerUid = String(after.customerId ?? "").trim();
      const driverUid = String(
        after.driverId ?? after.driver?.driverId ?? ""
      ).trim();

      const [customerSnap, customerProfileSnap, customerDriverSnap, driverSnap, driverUserSnap] = await Promise.all([
        customerUid ? db().collection("users").doc(customerUid).get() : null,
        customerUid ? db().collection("customers").doc(customerUid).get() : null,
        customerUid ? db().collection("drivers").doc(customerUid).get() : null,
        driverUid ? db().collection("drivers").doc(driverUid).get() : null,
        driverUid ? db().collection("users").doc(driverUid).get() : null,
      ]);

      const customerData = customerSnap?.data() ?? {};
      const customerProfileData = customerProfileSnap?.data() ?? {};
      const customerDriverData = customerDriverSnap?.data() ?? {};
      const driverData = driverSnap?.data() ?? {};
      const driverUserData = driverUserSnap?.data() ?? {};

      const mergedCustomerPrimary = { ...customerProfileData, ...customerData };

      const resolvedCustomer = await resolveAccountIdentityForEmail(
        customerUid,
        mergedCustomerPrimary,
        customerDriverData,
        after.customerEmail,
        after.customerName,
        after.customerPhone,
        customerSnap?.exists ? "users" : undefined
      );

      const customerEmail = resolvedCustomer.email;
      if (!customerEmail || !customerEmail.includes("@")) {
        await tripRef.update({
          receiptEmailProcessing: false,
          receiptEmailSkippedReason: "missing_customer_email",
        });
        return;
      }

      const customerTz = normalizeTimezone(
        after.customerTimezone ??
          customerData.timezone ??
          customerDriverData.timezone
      );
      const currencyCode = String(after.currencyCode ?? "NGN").toUpperCase();
      const currencySymbol = String(after.currencySymbol ?? "₦");
      const totalFare = resolvePositiveFare(after);
      const completedAtDate =
        toDateSafe(after.completedAt) ??
        toDateSafe(after.updatedAt) ??
        new Date();
      const shortRef = `SESE-${tripId.slice(0, 8).toUpperCase()}`;

      const cFirst = resolvedCustomer.firstName || "Customer";
      const cMiddle = resolvedCustomer.middleName;
      const cLast = resolvedCustomer.lastName;

      // STRICT DRIVER PRIVACY: First Name + Driver ID ONLY.
      // Prefer explicit `firstName` on drivers/{uid} or users/{uid} (or KYC) so
      // surname-first fullName strings never display the driver's surname.
      const driverKyc =
        driverData.kyc && typeof driverData.kyc === "object"
          ? (driverData.kyc as Record<string, unknown>)
          : {};
      const driverUserKyc =
        driverUserData.kyc && typeof driverUserData.kyc === "object"
          ? (driverUserData.kyc as Record<string, unknown>)
          : {};
      const explicitDriverFirst = String(
        driverData.firstName ??
          driverKyc.firstName ??
          driverUserData.firstName ??
          driverUserKyc.firstName ??
          ""
      ).trim();
      const driverFirstName = (
        explicitDriverFirst ||
        String(
          after.driver?.firstName ??
            after.driver?.fullName ??
            after.driverName ??
            driverData.fullName ??
            driverUserData.fullName ??
            "Driver"
        )
          .trim()
          .split(/\s+/)[0] ||
        "Driver"
      ).trim();
      const driverDisplayId = String(
        driverData.sequentialId ??
          driverUserData.driverSequentialId ??
          after.driverSequentialId ??
          driverUid.slice(0, 8).toUpperCase()
      ).trim();

      // Canonical SCxxxx Customer ID lookup (never leak raw Firestore UID when SCxxxx exists)
      const pickScId = (...vals: unknown[]): string => {
        for (const v of vals) {
          const s = String(v ?? "").trim();
          if (s.toUpperCase().startsWith("SC")) return s;
        }
        for (const v of vals) {
          const s = String(v ?? "").trim();
          if (s) return s;
        }
        return "";
      };
      const resolvedCustomerDisplayId =
        pickScId(
          customerData.customerSequentialId,
          customerData.sequentialId,
          customerProfileData.sequentialId,
          after.customerSequentialId,
          customerDriverData.customerSequentialId,
          customerDriverData.sequentialId
        ) || customerUid.slice(0, 8).toUpperCase();

      const startedAtDate =
        toDateSafe(after.startedAt) ??
        toDateSafe(after.pickupTime) ??
        toDateSafe(after.acceptedAt) ??
        toDateSafe(after.createdAt);

      const rawDurationMin =
        typeof after.durationMin === "number" && after.durationMin > 0
          ? after.durationMin
          : startedAtDate
            ? Math.round(
                (completedAtDate.getTime() - startedAtDate.getTime()) / 60000
              )
            : 0;
      const resolvedDurationMin = rawDurationMin > 0 ? rawDurationMin : undefined;

      const receiptData: TripReceiptPdfData = {
        tripId,
        tripRef: shortRef,
        completedAtLabel: formatDateInTz(completedAtDate, customerTz),
        startedAtLabel: startedAtDate
          ? formatDateInTz(startedAtDate, customerTz)
          : undefined,
        timezoneLabel: customerTz,
        currencyCode,
        currencySymbol,
        customerFirstName: cFirst,
        customerMiddleName: cMiddle,
        customerLastName: cLast,
        customerId: resolvedCustomerDisplayId,
        customerPhoneNumber: resolvedCustomer.phoneNumber,
        customerEmail,
        driverFirstName,
        driverId: driverDisplayId,
        serviceType: formatServiceType(after.serviceType),
        vehicleCategory: formatVehicleCategory(after.vehicleCategory),
        pickupAddress: String(after.pickup?.address ?? after.pickupAddress ?? "—"),
        dropoffAddress: String(
          after.dropoff?.address ?? after.dropoffAddress ?? "—"
        ),
        distanceKm:
          typeof after.distanceKm === "number" && after.distanceKm > 0
            ? after.distanceKm
            : undefined,
        durationMin: resolvedDurationMin,
        totalFare,
        paymentMethod: formatPaymentMethod(after.paymentMethod),
        buyerCurrencyCode:
          typeof after.buyerCurrencyCode === "string"
            ? after.buyerCurrencyCode.toUpperCase()
            : undefined,
        buyerCurrencySymbol:
          typeof after.buyerCurrencySymbol === "string"
            ? after.buyerCurrencySymbol
            : undefined,
        buyerChargedAmount:
          typeof after.buyerChargedAmount === "number"
            ? after.buyerChargedAmount
            : undefined,
        appliedFxRate:
          typeof after.appliedFxRate === "number"
            ? after.appliedFxRate
            : undefined,
      };

      const pdf = await generateTripReceiptPdf(receiptData, tpl);

      const subject = renderTemplateString(tpl.tripReceiptSubject, {
        tripRef: shortRef,
        totalFare: formatEmailMoney(totalFare, currencyCode, currencySymbol),
      });

      await sendEmailViaResend({
        from: `${tpl.senderName} <${tpl.senderEmail}>`,
        replyTo: tpl.replyToEmail,
        to: customerEmail,
        subject,
        html: renderTripReceiptHtml(receiptData, tpl),
        attachments: buildEmailAttachments(
          `SeSe_Trip_Receipt_${shortRef}.pdf`,
          pdf.buffer
        ),
      });

      await tripRef.update({
        receiptEmailSent: true,
        receiptEmailSentAt: admin.firestore.FieldValue.serverTimestamp(),
        receiptEmailProcessing: false,
        receiptEmailSkippedReason: admin.firestore.FieldValue.delete(),
      });
    } catch (err) {
      console.error(`onTripCompletedSendReceipt failed for trip ${tripId}:`, err);
      await tripRef
        .update({ receiptEmailProcessing: false })
        .catch(() => undefined);
    }
  }
);

// ── 2. Hourly Multi-Timezone Weekly Activity Statements Scheduler ────────────

export const sendWeeklyActivityStatements = onSchedule(
  {
    schedule: "0 * * * *", // Every hour at :00 UTC so every timezone fires at its own Monday 00:xx
    timeZone: "UTC",
    timeoutSeconds: 300,
    memory: "512MiB",
  },
  async () => {
    const tpl = await getEmailDocumentConfig();
    if (!tpl.driverWeeklyEnabled && !tpl.customerWeeklyEnabled) {
      return;
    }

    const nowUtc = new Date();
    // Look back 9 days max to cover any timezone's completed Monday–Sunday window
    const lookbackStart = new Date(nowUtc.getTime() - 9 * 24 * 60 * 60 * 1000);

    // Fetch recent trips once and group by driverId & customerId in memory
    const tripsSnap = await db()
      .collection("trips")
      .where(
        "updatedAt",
        ">=",
        admin.firestore.Timestamp.fromDate(lookbackStart)
      )
      .get();

    if (tripsSnap.empty) return;

    const driverTripsMap = new Map<string, FirebaseFirestore.DocumentData[]>();
    const customerTripsMap = new Map<string, FirebaseFirestore.DocumentData[]>();

    for (const doc of tripsSnap.docs) {
      const d = doc.data();
      const dUid = String(d.driverId ?? d.driver?.driverId ?? "").trim();
      const cUid = String(d.customerId ?? "").trim();
      if (dUid) {
        const list = driverTripsMap.get(dUid) ?? [];
        list.push(d);
        driverTripsMap.set(dUid, list);
      }
      if (cUid) {
        const list = customerTripsMap.get(cUid) ?? [];
        list.push(d);
        customerTripsMap.set(cUid, list);
      }
    }

    // ── Process Active Drivers ──
    if (tpl.driverWeeklyEnabled) {
      for (const [driverUid, allDocs] of driverTripsMap.entries()) {
        try {
          const driverSnap = await db().collection("drivers").doc(driverUid).get();
          const userSnap = await db().collection("users").doc(driverUid).get();
          const dData = driverSnap.data() ?? {};
          const uData = userSnap.data() ?? {};

          const tz = normalizeTimezone(dData.timezone ?? uData.timezone);
          if (!isWeeklyDispatchWindow(nowUtc, tz)) continue;

          const resolvedDriver = await resolveAccountIdentityForEmail(
            driverUid,
            dData,
            uData,
            undefined,
            undefined,
            undefined,
            driverSnap.exists ? "drivers" : undefined
          );
          const email = resolvedDriver.email;
          if (!email || !email.includes("@")) continue;

          const window = getCompletedWeekWindowUtc(nowUtc, tz);
          const logId = `${window.weekKey}_driver_${driverUid}`;
          const logRef = db().collection("weekly_statement_logs").doc(logId);
          if ((await logRef.get()).exists) continue;

          const windowTrips: RawWeeklyTrip[] = [];
          let currencyCode = "NGN";
          let currencySymbol = "₦";
          for (const t of allDocs) {
            const ts = toDateSafe(t.completedAt) ?? toDateSafe(t.updatedAt) ?? toDateSafe(t.createdAt);
            if (!ts || ts < window.startUtc || ts > window.endUtc) continue;
            if (t.currencyCode) currencyCode = String(t.currencyCode).toUpperCase();
            if (t.currencySymbol) currencySymbol = String(t.currencySymbol);
            const fare = resolvePositiveFare(t);
            const settlement =
              t.settlement && typeof t.settlement === "object"
                ? (t.settlement as Record<string, unknown>)
                : {};
            const commission = Number(
              t.platformCommission ??
                t.commissionAmount ??
                settlement.commissionAmount ??
                settlement.commission ??
                0
            );
            const net =
              typeof t.driverNetEarnings === "number" && t.driverNetEarnings > 0
                ? t.driverNetEarnings
                : typeof settlement.driverNetEarnings === "number" &&
                    Number(settlement.driverNetEarnings) > 0
                  ? Number(settlement.driverNetEarnings)
                  : Math.max(0, fare - commission);
            windowTrips.push({
              status: String(t.status ?? ""),
              completedAt: toDateSafe(t.completedAt),
              createdAt: toDateSafe(t.createdAt),
              fare,
              commission,
              netEarnings: net,
              cancelledBy: String(t.cancelledBy ?? ""),
            });
          }

          const agg = aggregateDriverWeeklyTrips(windowTrips, tz);
          // ZERO-ACTIVITY SKIP RULE
          if (agg.completedTrips < 1) continue;

          const rating = Number(dData.averageRating ?? dData.rating ?? 5.0);
          const prevRating = Number(dData.previousWeekRating ?? rating);
          const ratingDelta = rating - prevRating;
          const ratingTrendNote =
            ratingDelta > 0.02
              ? `Improved (+${ratingDelta.toFixed(2)} this week)`
              : ratingDelta < -0.02
                ? `Slightly down (${ratingDelta.toFixed(2)} this week)`
                : "Steady performance this week";

          const statementRef = `SESE-DRV-${window.weekKey.slice(0, 10)}-${driverUid.slice(0, 6).toUpperCase()}`;
          const driverWeeklyData: DriverWeeklyPdfData = {
            statementRef,
            generatedDateLabel: formatDateInTz(nowUtc, tz),
            weekRangeLabel: window.weekRangeLabel,
            timezoneLabel: tz,
            currencyCode,
            currencySymbol,
            driverFullName: resolvedDriver.fullName || "SeSe Driver",
            driverId: String(dData.sequentialId ?? driverUid.slice(0, 8).toUpperCase()),
            vehicleType: String(dData.activeVehicleCategory ?? dData.vehicleType ?? "Vehicle"),
            plateNumber: String(dData.activeVehiclePlateNumber ?? dData.plateNumber ?? "—"),
            currentRating: rating,
            ratingTrendNote,
            ...agg,
          };
          const pdf = await generateDriverWeeklyPdf(driverWeeklyData, tpl);

          const netLabel = formatEmailMoney(agg.netEarnings, currencyCode, currencySymbol);
          await sendEmailViaResend({
            from: `${tpl.senderName} <${tpl.senderEmail}>`,
            replyTo: tpl.replyToEmail,
            to: email,
            subject: renderTemplateString(tpl.driverWeeklySubject, {
              weekRange: window.weekRangeLabel,
              netEarnings: netLabel,
              completedTrips: agg.completedTrips,
            }),
            html: renderDriverWeeklyHtml(driverWeeklyData, tpl),
            attachments: buildEmailAttachments(
              `SeSe_Driver_Weekly_${window.weekKey}.pdf`,
              pdf.buffer
            ),
          });

          await logRef.set({
            role: "driver",
            uid: driverUid,
            weekKey: window.weekKey,
            timezone: tz,
            completedTrips: agg.completedTrips,
            sentAt: admin.firestore.FieldValue.serverTimestamp(),
          });
        } catch (err) {
          console.error(`Driver weekly statement error (${driverUid}):`, err);
        }
      }
    }

    // ── Process Active Customers ──
    if (tpl.customerWeeklyEnabled) {
      for (const [customerUid, allDocs] of customerTripsMap.entries()) {
        try {
          const [userSnap, customerProfileSnap, driverFallbackSnap] = await Promise.all([
            db().collection("users").doc(customerUid).get(),
            db().collection("customers").doc(customerUid).get(),
            db().collection("drivers").doc(customerUid).get(),
          ]);
          const uData = userSnap.data() ?? {};
          const cProfileData = customerProfileSnap.data() ?? {};
          const dFallbackData = driverFallbackSnap.data() ?? {};

          const tz = normalizeTimezone(uData.timezone ?? dFallbackData.timezone);
          if (!isWeeklyDispatchWindow(nowUtc, tz)) continue;

          const resolvedCustomer = await resolveAccountIdentityForEmail(
            customerUid,
            { ...cProfileData, ...uData },
            dFallbackData,
            undefined,
            undefined,
            undefined,
            userSnap.exists ? "users" : undefined
          );
          const email = resolvedCustomer.email;
          if (!email || !email.includes("@")) continue;

          const window = getCompletedWeekWindowUtc(nowUtc, tz);
          const logId = `${window.weekKey}_customer_${customerUid}`;
          const logRef = db().collection("weekly_statement_logs").doc(logId);
          if ((await logRef.get()).exists) continue;

          const windowTrips: RawWeeklyTrip[] = [];
          let currencyCode = "NGN";
          let currencySymbol = "₦";
          for (const t of allDocs) {
            const ts = toDateSafe(t.completedAt) ?? toDateSafe(t.updatedAt) ?? toDateSafe(t.createdAt);
            if (!ts || ts < window.startUtc || ts > window.endUtc) continue;
            if (t.currencyCode) currencyCode = String(t.currencyCode).toUpperCase();
            if (t.currencySymbol) currencySymbol = String(t.currencySymbol);
            const fare = resolvePositiveFare(t);
            windowTrips.push({
              status: String(t.status ?? ""),
              completedAt: toDateSafe(t.completedAt),
              createdAt: toDateSafe(t.createdAt),
              fare,
              commission: 0,
              netEarnings: 0,
            });
          }

          const agg = aggregateCustomerWeeklyTrips(windowTrips, tz);
          // ZERO-ACTIVITY SKIP RULE
          if (agg.completedTrips < 1) continue;

          const statementRef = `SESE-CUS-${window.weekKey.slice(0, 10)}-${customerUid.slice(0, 6).toUpperCase()}`;
          const customerWeeklyData: CustomerWeeklyPdfData = {
            statementRef,
            generatedDateLabel: formatDateInTz(nowUtc, tz),
            weekRangeLabel: window.weekRangeLabel,
            timezoneLabel: tz,
            currencyCode,
            currencySymbol,
            customerFullName: resolvedCustomer.fullName || "SeSe Customer",
            customerId: String(
              (String(uData.customerSequentialId ?? "").trim().toUpperCase().startsWith("SC")
                ? uData.customerSequentialId
                : null) ??
                (String(uData.sequentialId ?? "").trim().toUpperCase().startsWith("SC")
                  ? uData.sequentialId
                  : null) ??
                cProfileData.sequentialId ??
                uData.customerSequentialId ??
                uData.sequentialId ??
                dFallbackData.customerSequentialId ??
                dFallbackData.sequentialId ??
                customerUid.slice(0, 8).toUpperCase()
            ),
            customerEmail: email,
            ...agg,
          };
          const pdf = await generateCustomerWeeklyPdf(customerWeeklyData, tpl);

          const spendLabel = formatEmailMoney(agg.totalSpent, currencyCode, currencySymbol);
          await sendEmailViaResend({
            from: `${tpl.senderName} <${tpl.senderEmail}>`,
            replyTo: tpl.replyToEmail,
            to: email,
            subject: renderTemplateString(tpl.customerWeeklySubject, {
              weekRange: window.weekRangeLabel,
              completedTrips: agg.completedTrips,
              totalSpent: spendLabel,
            }),
            html: renderCustomerWeeklyHtml(customerWeeklyData, tpl),
            attachments: buildEmailAttachments(
              `SeSe_Customer_Weekly_${window.weekKey}.pdf`,
              pdf.buffer
            ),
          });

          await logRef.set({
            role: "customer",
            uid: customerUid,
            weekKey: window.weekKey,
            timezone: tz,
            completedTrips: agg.completedTrips,
            sentAt: admin.firestore.FieldValue.serverTimestamp(),
          });
        } catch (err) {
          console.error(`Customer weekly statement error (${customerUid}):`, err);
        }
      }
    }
  }
);

// ── 3. Admin Callables: Secure Resend Key & Live PDF Template Testing ────────

export const saveResendSecretConfig = hubAdminOnCall<{ apiKey?: string }>(
  async (request) => {
    await assertHubStaffOrAdmin(request.auth);
    const apiKey = String(request.data?.apiKey ?? "").trim();
    if (!apiKey || apiKey.length < 10 || apiKey.includes("•")) {
      throw new HttpsError(
        "invalid-argument",
        "Please enter a valid new Resend API key (e.g. re_...)."
      );
    }

    const maskedPreview = maskFirst4Last4(apiKey);

    // Store strictly in server-only document; NEVER log to admin_audit_logs
    await Promise.all([
      db()
        .doc("secure_secrets/resend_config")
        .set(
          {
            resendApiKey: apiKey,
            resendApiKeyMasked: maskedPreview,
            configured: true,
            updatedByUid: request.auth?.uid ?? "",
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          },
          { merge: true }
        ),
      db()
        .doc("system_config/remote_keys")
        .set(
          {
            resendApiKey: admin.firestore.FieldValue.delete(),
            resend_api_key: admin.firestore.FieldValue.delete(),
            resendKey: admin.firestore.FieldValue.delete(),
            resendApiKeyConfigured: true,
            resendApiKeyMasked: maskedPreview,
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          },
          { merge: true }
        ),
    ]);

    return {
      success: true,
      configured: true,
      maskedPreview,
    };
  }
);

export const getResendSecretStatus = hubAdminOnCall<Record<string, never>>(
  async (request) => {
    await assertHubStaffOrAdmin(request.auth);
    const [snap, remoteSnap] = await Promise.all([
      db().doc("secure_secrets/resend_config").get(),
      db().doc("system_config/remote_keys").get(),
    ]);
    const data = snap.data();
    const secretKey =
      snap.exists &&
      typeof data?.resendApiKey === "string" &&
      !data.resendApiKey.includes("•")
        ? data.resendApiKey.trim()
        : "";

    const rData = remoteSnap.data() ?? {};
    const rawRemote = String(
      rData.resendApiKey ?? rData.resend_api_key ?? rData.resendKey ?? ""
    ).trim();
    const remoteKey = !rawRemote.includes("•") ? rawRemote : "";

    // Auto-migrate legacy remote_keys Resend credential into secure_secrets/resend_config
    if (!secretKey && remoteKey.length >= 10) {
      const migratedMask = maskFirst4Last4(remoteKey);
      await Promise.allSettled([
        db().doc("secure_secrets/resend_config").set(
          {
            resendApiKey: remoteKey,
            resendApiKeyMasked: migratedMask,
            configured: true,
            migratedFrom: "system_config/remote_keys",
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          },
          { merge: true }
        ),
        db().doc("system_config/remote_keys").set(
          {
            resendApiKey: admin.firestore.FieldValue.delete(),
            resend_api_key: admin.firestore.FieldValue.delete(),
            resendKey: admin.firestore.FieldValue.delete(),
            resendApiKeyConfigured: true,
            resendApiKeyMasked: migratedMask,
          },
          { merge: true }
        ),
      ]);
    }

    const envKey = String(process.env.RESEND_API_KEY ?? "").trim();
    const effectiveKey = secretKey || remoteKey || envKey;
    const source = secretKey || remoteKey
      ? "secure_secrets"
      : envKey
        ? "environment"
        : "none";

    return {
      configured: effectiveKey.length > 0,
      source,
      maskedPreview: maskFirst4Last4(effectiveKey),
    };
  }
);

export const sendTestEmailDocument = hubAdminOnCall<{
  type?: "trip_receipt" | "driver_weekly" | "customer_weekly";
  recipientEmail?: string;
  timezone?: string;
}>(async (request) => {
  await assertHubStaffOrAdmin(request.auth);
  const type = request.data?.type ?? "trip_receipt";
  const recipientEmail = String(
    request.data?.recipientEmail ?? request.auth?.token.email ?? ""
  ).trim();
  if (!recipientEmail || !recipientEmail.includes("@")) {
    throw new HttpsError("invalid-argument", "A valid recipient email is required.");
  }

  const tz = normalizeTimezone(request.data?.timezone ?? "Africa/Lagos");
  const tpl = await getEmailDocumentConfig();
  const now = new Date();
  const window = getCompletedWeekWindowUtc(now, tz);

  if (type === "trip_receipt") {
    const testReceiptData: TripReceiptPdfData = {
      tripId: "TESTTRIP1234",
      tripRef: "SESE-TEST1234",
      completedAtLabel: formatDateInTz(now, tz),
      startedAtLabel: formatDateInTz(new Date(now.getTime() - 42 * 60 * 1000), tz),
      timezoneLabel: tz,
      currencyCode: "NGN",
      currencySymbol: "₦",
      customerFirstName: "Micheal",
      customerMiddleName: "Yemalen",
      customerLastName: "Bamiduro",
      customerId: "SC0001",
      customerPhoneNumber: "+2348161561595",
      customerEmail: recipientEmail,
      driverFirstName: "John",
      driverId: "SD0001",
      serviceType: "Ride",
      vehicleCategory: "Comfort Car",
      pickupAddress: "Ikorodu Roundabout, Lagos",
      dropoffAddress: "Victoria Island, Lagos",
      distanceKm: 24.5,
      durationMin: 42,
      totalFare: 6500,
      paymentMethod: "Wallet",
    };
    const pdf = await generateTripReceiptPdf(testReceiptData, tpl);
    await sendEmailViaResend({
      from: `${tpl.senderName} <${tpl.senderEmail}>`,
      replyTo: tpl.replyToEmail,
      to: recipientEmail,
      subject: `[TEST] ${renderTemplateString(tpl.tripReceiptSubject, { tripRef: "SESE-TEST1234" })}`,
      html: renderTripReceiptHtml(testReceiptData, tpl),
      attachments: buildEmailAttachments(
        "SeSe_Test_Trip_Receipt.pdf",
        pdf.buffer
      ),
    });
    return { success: true, type, pageCount: pdf.pageCount, to: recipientEmail };
  }

  if (type === "driver_weekly") {
    const testDriverData: DriverWeeklyPdfData = {
      statementRef: `SESE-DRV-TEST-${window.weekKey.slice(0, 10)}`,
      generatedDateLabel: formatDateInTz(now, tz),
      weekRangeLabel: window.weekRangeLabel,
      timezoneLabel: tz,
      currencyCode: "NGN",
      currencySymbol: "₦",
      driverFullName: "John Adeyemi",
      driverId: "SD0001",
      vehicleType: "Comfort Car",
      plateNumber: "LAG-482-KY",
      currentRating: 4.95,
      ratingTrendNote: "Improved (+0.04 this week)",
      totalAssignedTrips: 26,
      completedTrips: 24,
      cancelledByDriver: 2,
      grossEarnings: 145000,
      totalCommission: 21750,
      netEarnings: 123250,
      dailyBreakdown: [
        { dayLabel: "Monday", completedTrips: 4, cancelledTrips: 0, grossEarnings: 24000, commission: 3600, netEarnings: 20400 },
        { dayLabel: "Tuesday", completedTrips: 3, cancelledTrips: 1, grossEarnings: 18500, commission: 2775, netEarnings: 15725 },
        { dayLabel: "Wednesday", completedTrips: 4, cancelledTrips: 0, grossEarnings: 25000, commission: 3750, netEarnings: 21250 },
        { dayLabel: "Thursday", completedTrips: 3, cancelledTrips: 0, grossEarnings: 19500, commission: 2925, netEarnings: 16575 },
        { dayLabel: "Friday", completedTrips: 5, cancelledTrips: 1, grossEarnings: 29000, commission: 4350, netEarnings: 24650 },
        { dayLabel: "Saturday", completedTrips: 3, cancelledTrips: 0, grossEarnings: 17000, commission: 2550, netEarnings: 14450 },
        { dayLabel: "Sunday", completedTrips: 2, cancelledTrips: 0, grossEarnings: 12000, commission: 1800, netEarnings: 10200 },
      ],
    };
    const pdf = await generateDriverWeeklyPdf(testDriverData, tpl);
    await sendEmailViaResend({
      from: `${tpl.senderName} <${tpl.senderEmail}>`,
      replyTo: tpl.replyToEmail,
      to: recipientEmail,
      subject: `[TEST] ${renderTemplateString(tpl.driverWeeklySubject, { weekRange: window.weekRangeLabel, netEarnings: "₦123,250.00" })}`,
      html: renderDriverWeeklyHtml(testDriverData, tpl),
      attachments: buildEmailAttachments(
        "SeSe_Test_Driver_Weekly_Statement.pdf",
        pdf.buffer
      ),
    });
    return { success: true, type, pageCount: pdf.pageCount, to: recipientEmail };
  }

  // customer_weekly
  const testCustomerData: CustomerWeeklyPdfData = {
    statementRef: `SESE-CUS-TEST-${window.weekKey.slice(0, 10)}`,
    generatedDateLabel: formatDateInTz(now, tz),
    weekRangeLabel: window.weekRangeLabel,
    timezoneLabel: tz,
    currencyCode: "NGN",
    currencySymbol: "₦",
    customerFullName: "Micheal Yemalen Bamiduro",
    customerId: "SC0001",
    customerEmail: recipientEmail,
    totalRequestedTrips: 7,
    completedTrips: 6,
    cancelledTrips: 1,
    totalSpent: 28500,
    dailyBreakdown: [
      { dayLabel: "Monday", completedTrips: 1, cancelledTrips: 0, totalSpent: 4500 },
      { dayLabel: "Tuesday", completedTrips: 1, cancelledTrips: 0, totalSpent: 5200 },
      { dayLabel: "Wednesday", completedTrips: 0, cancelledTrips: 1, totalSpent: 0 },
      { dayLabel: "Thursday", completedTrips: 1, cancelledTrips: 0, totalSpent: 4800 },
      { dayLabel: "Friday", completedTrips: 2, cancelledTrips: 0, totalSpent: 9500 },
      { dayLabel: "Saturday", completedTrips: 1, cancelledTrips: 0, totalSpent: 4500 },
      { dayLabel: "Sunday", completedTrips: 0, cancelledTrips: 0, totalSpent: 0 },
    ],
  };
  const pdf = await generateCustomerWeeklyPdf(testCustomerData, tpl);
  await sendEmailViaResend({
    from: `${tpl.senderName} <${tpl.senderEmail}>`,
    replyTo: tpl.replyToEmail,
    to: recipientEmail,
    subject: `[TEST] ${renderTemplateString(tpl.customerWeeklySubject, { weekRange: window.weekRangeLabel, completedTrips: 6 })}`,
    html: renderCustomerWeeklyHtml(testCustomerData, tpl),
    attachments: buildEmailAttachments(
      "SeSe_Test_Customer_Weekly_Summary.pdf",
      pdf.buffer
    ),
  });
  return { success: true, type, pageCount: pdf.pageCount, to: recipientEmail };
});
