import * as admin from "firebase-admin";
import { HttpsError, onCall } from "firebase-functions/v2/https";
import {
  onDocumentCreated,
  FirestoreEvent,
  QueryDocumentSnapshot,
} from "firebase-functions/v2/firestore";
import { onSchedule } from "firebase-functions/v2/scheduler";
import { verifyFareToken } from "./fareToken";
import {
  handleTripCompletion,
  handleTripCancellationSettlement,
  nairaToKobo,
  logFinancialMutation,
  logTripTransition,
  persistFinancialAuditLogInTx,
  persistTripChangeLogInTx,
} from "./tripSettlement";
import { roundToNearest100 } from "./pricing";
import { requireAccountActive, guardedOnCall, hubAdminOnCall } from "./accountGuard";
import { chargePaystackCardAuthorization } from "./payments";
import { assertHubStaffOrAdmin } from "./verification";
import { evaluateDriverDocumentCompliance } from "./documentCompliance";
import {
  buildFirstOrderGracePatch,
  evaluateDriverOrderAcceptanceEligibility,
  parseServerTimestampMs,
  PROFILE_INCOMPLETE_ACCEPT_BLOCKED,
} from "./driverOnboardingGrace";
import {
  getDriverReadinessConfig,
  isDriverBlockedByReadiness,
} from "./driverReadiness";

/**
 * Live dispatch state machine (server-authoritative).
 *
 * Client flow: `createTrip` callable mints `trips/{tripId}` in
 * SEARCHING_DRIVER. From there the backend owns every transition —
 * matchmaking, ping timeouts, re-broadcasts — so the customer may close
 * the app and restore live tracking later from Trips.
 *
 *   SEARCHING_DRIVER ──ping──> WAITING_FOR_ACCEPTANCE ──accept──> DRIVER_ACCEPTED
 *          ^                           │ decline / timeout
 *          └───────────────────────────┘ (declineCount + 1)
 *
 * Driver app drives the rest via acceptTrip / declineTrip /
 * updateDriverLocation / advanceTripStatus; customers via cancelTrip.
 */

// NOTE: ping/reping/tier timeouts, radii, and recycle bounds live in
// getDispatchTuning() below (system_settings/dispatch, console-tunable).
// There are intentionally no module-level timing constants here.

// ── Streamlined Sequential Dispatch Engine (1 -> 2 -> 3 -> Public Pool) ──────
// Step 1: 1st nearest online driver within Hub-configured radius (0-3 km default).
// Step 2: 2nd nearest online driver within Hub-configured radius on timeout/rejection.
// Step 3: 3rd nearest online driver within Hub-configured radius on timeout/rejection.
// Step 4: Drop into Public Order Pool (MARKETPLACE_OPEN) up to extended pool radius (15 km default).
//
// All numeric tunables below are DEFAULTS. The Super Admin Dispatch Console
// (sese_hub → Dynamic Config → Dispatch) overrides them at runtime via
// `system_settings/dispatch`; see getDispatchTuning(). Clamp bounds keep
// the console from bricking live dispatch.
export const MAX_SEQUENTIAL_DISPATCH_DRIVERS = 3;
const DEFAULT_PING_TIMEOUT_MS = 15 * 1000;
const DEFAULT_REPING_INTERVAL_MS = 30 * 1000;
const DEFAULT_TIER1_TIMEOUT_MS = 15 * 1000;
const DEFAULT_DISPATCH_RADIUS_KM = 15;
const DEFAULT_TIER1_RADIUS_KM = 3;
const DEFAULT_TIER3_RADIUS_KM = 15;
const DEFAULT_DISPATCH_CANDIDATE_LIMIT = 25;
const DEFAULT_PUBLIC_POOL_DURATION_MIN = 60;

interface DispatchTuning {
  dispatchRadiusKm: number;
  tier1RadiusKm: number;
  tier3RadiusKm: number;
  tier1TimeoutMs: number;
  pingTimeoutMs: number;
  repingIntervalMs: number;
  candidateLimit: number;
  publicPoolDurationMin: number;
  publicPoolDurationMs: number;
  maxOfferBoostPct: number;
  bidCountdownMs: number;
  bidCountdownSec: number;
  allowStackedOrders: boolean;
  allowBidding: boolean;
  maxDistanceToDropoffKm: number;
  maxRemainingTimeMinutes: number;
  maxSequentialDrivers: number;
  enableCancellationLock: boolean;
  enableWaitingTimeBilling: boolean;
  freeWaitingMinutes: number;
  waitingRatePerMinute: number;
}

const DEFAULT_TUNING: DispatchTuning = {
  dispatchRadiusKm: DEFAULT_DISPATCH_RADIUS_KM,
  tier1RadiusKm: DEFAULT_TIER1_RADIUS_KM,
  tier3RadiusKm: DEFAULT_TIER3_RADIUS_KM,
  tier1TimeoutMs: DEFAULT_TIER1_TIMEOUT_MS,
  pingTimeoutMs: DEFAULT_PING_TIMEOUT_MS,
  repingIntervalMs: DEFAULT_REPING_INTERVAL_MS,
  candidateLimit: DEFAULT_DISPATCH_CANDIDATE_LIMIT,
  publicPoolDurationMin: DEFAULT_PUBLIC_POOL_DURATION_MIN,
  publicPoolDurationMs: DEFAULT_PUBLIC_POOL_DURATION_MIN * 60 * 1000,
  maxOfferBoostPct: 100,
  bidCountdownMs: 60 * 1000,
  bidCountdownSec: 60,
  allowStackedOrders: true,
  allowBidding: true,
  maxDistanceToDropoffKm: 2.0,
  maxRemainingTimeMinutes: 10,
  maxSequentialDrivers: 1,
  enableCancellationLock: true,
  enableWaitingTimeBilling: true,
  freeWaitingMinutes: 10,
  waitingRatePerMinute: 20,
};

let tuningCache: { at: number; value: DispatchTuning } | null = null;

/**
 * Live dispatch tunables from `system_settings/dispatch` (60s cache).
 * Every value is clamped into a safe band; missing doc / read failure
 * falls back to the compiled defaults, so dispatch never stalls.
 */
export async function getDispatchTuning(): Promise<DispatchTuning> {
  try {
    if (tuningCache && Date.now() - tuningCache.at < 60 * 1000) {
      return tuningCache.value;
    }
    const [snap, globalSnap] = await Promise.all([
      db().collection("system_settings").doc("dispatch").get(),
      db().collection("system_configs").doc("global_default").get().catch(() => null),
    ]);
    const d = snap.exists ? snap.data()! : {};
    const dailyStreak = (globalSnap?.exists
      ? (globalSnap.data()?.dailyStreakConfig as Record<string, unknown> | undefined)
      : undefined) ?? {};
    const num = (v: unknown, fb: number, min: number, max: number) =>
      typeof v === "number" && Number.isFinite(v)
        ? Math.min(max, Math.max(min, v))
        : fb;
    const tier3Radius = num(
      d.tier3RadiusKm ?? d.dispatchRadiusKm,
      DEFAULT_DISPATCH_RADIUS_KM,
      1,
      50
    );
    const bidCountdownSec = Math.round(
      num(d.bidCountdownSec ?? d.bidCountdownSeconds, 60, 5, 180)
    );
    const tier1Radius = Math.min(
      num(d.tier1RadiusKm ?? d.searchRadiusKm, DEFAULT_TIER1_RADIUS_KM, 0.5, 50),
      tier3Radius
    );
    const tier1TimeoutSec = Math.round(
      num(d.tier1TimeoutSec ?? d.sequentialTimeoutSec, 15, 5, 120)
    );
    const publicPoolDurationMin = Math.round(
      num(d.publicPoolDurationMin ?? d.poolDurationMin ?? d.publicPoolDurationMinutes, 60, 5, 1440)
    );
    const allowStackedOrders = typeof d.allowStackedOrders === "boolean" ? d.allowStackedOrders : true;
    const allowBidding = typeof d.allowBidding === "boolean" ? d.allowBidding : (typeof d.enableBidding === "boolean" ? d.enableBidding : true);
    const maxDistanceToDropoffKm = num(d.maxDistanceToDropoffKm, 2.0, 0.1, 10.0);
    const maxRemainingTimeMinutes = Math.round(num(d.maxRemainingTimeMinutes, 10, 1, 60));
    const maxSequentialDrivers = Math.round(num(d.maxSequentialDrivers ?? d.sequentialAttemptsBeforePool, 1, 1, 10));
    const enableCancellationLock =
      typeof d.enableCancellationLock === "boolean"
        ? d.enableCancellationLock
        : typeof dailyStreak["enableCancellationLock"] === "boolean"
          ? (dailyStreak["enableCancellationLock"] as boolean)
          : true;
    const enableWaitingTimeBilling =
      typeof d.enableWaitingTimeBilling === "boolean"
        ? d.enableWaitingTimeBilling
        : typeof dailyStreak["enableWaitingTimeBilling"] === "boolean"
          ? (dailyStreak["enableWaitingTimeBilling"] as boolean)
          : true;
    const freeWaitingMinutes = Math.round(
      num(d.freeWaitingMinutes ?? dailyStreak["freeWaitingMinutes"], 10, 0, 60)
    );
    const waitingRatePerMinute = num(
      d.waitingRatePerMinute ?? dailyStreak["waitingRatePerMinute"],
      20,
      0,
      500
    );

    const value: DispatchTuning = {
      dispatchRadiusKm: tier3Radius,
      tier1RadiusKm: tier1Radius,
      tier3RadiusKm: tier3Radius,
      tier1TimeoutMs: tier1TimeoutSec * 1000,
      pingTimeoutMs: tier1TimeoutSec * 1000,
      repingIntervalMs: num(d.repingIntervalSec, 30, 10, 600) * 1000,
      candidateLimit: Math.round(num(d.candidateLimit, 25, 5, 100)),
      publicPoolDurationMin,
      publicPoolDurationMs: publicPoolDurationMin * 60 * 1000,
      maxOfferBoostPct: num(d.maxOfferBoostPct, 100, 10, 500),
      bidCountdownMs: bidCountdownSec * 1000,
      bidCountdownSec: bidCountdownSec,
      allowStackedOrders,
      allowBidding,
      maxDistanceToDropoffKm,
      maxRemainingTimeMinutes,
      maxSequentialDrivers,
      enableCancellationLock,
      enableWaitingTimeBilling,
      freeWaitingMinutes,
      waitingRatePerMinute,
    };
    tuningCache = { at: Date.now(), value };
    return value;
  } catch {
    return tuningCache?.value ?? DEFAULT_TUNING;
  }
}

type TripStatusWire =
  | "SEARCHING_DRIVER"
  | "WAITING_FOR_ACCEPTANCE"
  | "MARKETPLACE_OPEN"
  | "MARKETPLACE_LIST"
  | "DRIVER_ACCEPTED"
  | "DRIVER_ARRIVING"
  | "DRIVER_ARRIVED"
  | "IN_PROGRESS"
  | "pending_customer_approval"
  | "COMPLETED"
  | "CANCELLED"
  | "returned_to_customer"
  | "expired"
  | "needs_customer_action";

const LIVE_STATUSES: TripStatusWire[] = [
  "SEARCHING_DRIVER",
  "WAITING_FOR_ACCEPTANCE",
  "MARKETPLACE_OPEN",
  "MARKETPLACE_LIST",
  "DRIVER_ACCEPTED",
  "DRIVER_ARRIVING",
  "DRIVER_ARRIVED",
  "IN_PROGRESS",
  "pending_customer_approval",
];

/**
 * INBOX ALLOW-LIST — only these notification types are written to the
 * persistent `users/{uid}/notifications` inbox.  All other types fire an
 * FCM push only (phone buzz / banner) and are intentionally excluded from
 * the inbox so transient trip-status noise (e.g. "Driver arrived") does not
 * clutter the bell icon for both customers AND drivers.
 *
 * Allowed types (sensitive / official communications only):
 *   - delivery_pin_issued        — 4-digit PIN the customer must share
 *   - cash_settlement_requested  — financial action required from driver
 *   - trip_needs_customer_action — all drivers busy, customer must decide
 *   - driver_counter_bid         — driver offered a custom fare in marketplace
 *   - trip_chat_message          — in-trip chat message (peer or support)
 *   - broadcast                  — Hub-wide or targeted broadcast from admin
 *   - support_escalated          — live support agent joined the chat
 *   - support_reply              — agent replied to support ticket
 */
const INBOX_TYPES = new Set([
  "broadcast",
  "split_payment_request",
  "trip_needs_customer_action",
  "verification_status",
  "account_security",
  "document_expiry",
]);

/**
 * Best-effort user alert: optionally writes an in-app
 * `users/{uid}/notifications` inbox row (only for [INBOX_TYPES]) PLUS
 * always fires a rich high-priority FCM push on the user's topic.
 *
 * Separating inbox-write from FCM-push means transient status events
 * (e.g. "Driver arrived") can still buzz the phone without permanently
 * cluttering the notification bell for customers or drivers.
 *
 * Push shape: Android high priority + `sese_alert_chime` custom sound
 * (res/raw in both apps) so alerts are audible; iOS default sound (the
 * custom wav is not in the iOS bundle).
 */
async function notifyCustomer(
  customerId: string,
  tripId: string,
  title: string,
  body: string,
  type: string,
  extra: Record<string, string> = {},
  topicOverride?: string
): Promise<void> {
  if (!customerId) return;
  // Only persist to the inbox for high-value, non-transient event types.
  if (INBOX_TYPES.has(type)) {
    try {
      await db()
        .collection("users")
        .doc(customerId)
        .collection("notifications")
        .add({
          title,
          body,
          tripId,
          type,
          ...extra,
          createdAt: admin.firestore.FieldValue.serverTimestamp(),
        });
    } catch (e) {
      console.warn(`notifyCustomer: in-app write failed for ${customerId}: ${e}`);
    }
  }
  try {
    const isOrderPing =
      type.startsWith("order") ||
      type === "new_trip_offer" ||
      type === "trip_offer" ||
      type === "direct_ping" ||
      type === "tier_ping" ||
      type === "marketplace_broadcast" ||
      type.includes("dropoff") ||
      type.includes("drop_off") ||
      extra.fullScreen === "true";

    const channelId = isOrderPing
      ? "sese_driver_offers"
      : type === "broadcast"
      ? "sese_high_priority_alerts"
      : type.includes("chat") || type.includes("reply") || type.includes("escalated")
      ? "sese_chat"
      : "sese_system";

    const fcmMessage: admin.messaging.Message = {
      topic: topicOverride ?? `user_${customerId}`,
      data: {
        title,
        body,
        type,
        tripId,
        orderId: tripId,
        sentAtMs: String(Date.now()),
        click_action: "FLUTTER_NOTIFICATION_CLICK",
        fullScreen: isOrderPing ? "true" : (extra.fullScreen ?? "false"),
        ...extra,
      },
      android: {
        priority: "high",
        // For order pings on Android, omit top-level notification.
        // Google Play Services intercepts messages with `notification` and bypasses
        // `FirebaseMessaging.onBackgroundMessage` (driverBackgroundHandler) in the background.
        // A high-priority data message wakes the app background handler directly,
        // which triggers the native fullScreenIntent incoming call notification.
        ...(isOrderPing
          ? {}
          : {
              notification: {
                sound: "sese_alert_chime",
                channelId,
                clickAction: "FLUTTER_NOTIFICATION_CLICK",
              },
            }),
      },
      apns: {
        headers: {
          "apns-priority": "10",
        },
        payload: {
          aps: {
            alert: { title, body },
            sound: isOrderPing ? "sese_alert_chime.caf" : "default",
            ...(isOrderPing ? { category: "sese_driver_offers" } : {}),
            contentAvailable: true,
          },
        },
      },
      ...(isOrderPing ? {} : { notification: { title, body } }),
    };

    await admin.messaging().send(fcmMessage);
  } catch (e) {
    console.warn(`notifyCustomer: FCM send failed for ${customerId}: ${e}`);
  }
}

async function notifyDriver(
  driverId: string,
  tripId: string,
  title: string,
  body: string,
  type: string,
  extra: Record<string, string> = {}
): Promise<void> {
  if (!driverId) return;
  try {
    await db()
      .collection("drivers")
      .doc(driverId)
      .collection("notifications")
      .add({
        title,
        body,
        tripId,
        type,
        ...extra,
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
      });
  } catch (_) {}

  try {
    const isOrderPing =
      type.startsWith("order") ||
      type === "new_trip_offer" ||
      type === "trip_offer" ||
      type === "direct_ping" ||
      type === "tier_ping" ||
      type === "marketplace_broadcast";

    const fcmMessage: admin.messaging.Message = {
      topic: `driver_${driverId}`,
      data: {
        title,
        body,
        tripId,
        orderId: tripId,
        targetDriverId: driverId,
        sentAtMs: String(Date.now()),
        type,
        click_action: "FLUTTER_NOTIFICATION_CLICK",
        fullScreen: isOrderPing ? "true" : "false",
        ...extra,
      },
      android: {
        priority: "high",
        ...(isOrderPing
          ? {}
          : {
              notification: {
                title,
                body,
                sound: "sese_alert_chime",
                channelId: "sese_orders",
                clickAction: "FLUTTER_NOTIFICATION_CLICK",
              },
            }),
      },
      apns: {
        headers: {
          "apns-priority": "10",
        },
        payload: {
          aps: {
            alert: { title, body },
            sound: isOrderPing ? "sese_alert_chime.caf" : "default",
            ...(isOrderPing ? { category: "sese_driver_offers" } : {}),
            contentAvailable: true,
          },
        },
      },
      ...(isOrderPing ? {} : { notification: { title, body } }),
    };

    await admin.messaging().send(fcmMessage);
  } catch (e) {
    console.warn(`notifyDriver: FCM send failed for ${driverId}: ${e}`);
  }
}

/**
 * Trigger: tri-party trip chat message → push the OTHER party.
 *
 * `trips/{tripId}/messages/{messageId}` onCreate: resolves the trip,
 * skips the sender, and fires a high-priority audible FCM + in-app row
 * to the customer (driver sent) or the assigned driver (customer sent).
 * Agent/support reads stay in-app (console streams them live).
 */
export const onTripChatMessage = onDocumentCreated(
  "trips/{tripId}/messages/{messageId}",
  async (event) => {
    const msg = event.data?.data();
    if (!msg) return;
    const tripId = event.params.tripId;
    const senderId = String(msg.senderId ?? "");
    if (!senderId) return;
    let trip: admin.firestore.DocumentData | undefined;
    try {
      trip = (await db().collection("trips").doc(tripId).get()).data();
    } catch {
      return;
    }
    if (!trip) return;
    const driverId = String(trip.driver?.driverId ?? trip.driverId ?? "").trim();
    const customerId = String(trip.customerId ?? "").trim();
    const senderRole = String(msg.senderRole ?? "").trim();
    const senderIsDriver = driverId.length > 0 && senderId === driverId;
    const channel = String(msg.channel ?? "pickup").trim();
    const text = String(msg.text ?? "").trim();
    const isPhoto = String(msg.type ?? "") === "image";
    const preview =
      text.length > 90 ? `${text.slice(0, 90)}…` : text;
    const senderName = senderRole === "support"
      ? "SeSe Support"
      : senderIsDriver
        ? String(trip.driver?.fullName ?? trip.driverName ?? "Your driver")
        : String(msg.senderName ?? trip.customerName ?? "Trip participant");

    const linkedParticipants = Array.isArray(trip.participantUids)
      ? (trip.participantUids as unknown[])
          .map((v) => String(v).trim())
          .filter((id) => id.length > 0)
      : [];

    const targetSet = new Set<string>();
    if (senderRole === "support") {
      if (customerId) targetSet.add(customerId);
      if (driverId) targetSet.add(driverId);
      for (const pUid of linkedParticipants) targetSet.add(pUid);
    } else if (senderIsDriver) {
      if (customerId) targetSet.add(customerId);
      for (const pUid of linkedParticipants) targetSet.add(pUid);
    } else {
      if (driverId) targetSet.add(driverId);
      if (customerId && customerId !== senderId) targetSet.add(customerId);
      for (const pUid of linkedParticipants) {
        if (pUid !== senderId) targetSet.add(pUid);
      }
    }
    targetSet.delete(senderId);
    const targets = Array.from(targetSet);
    if (targets.length === 0) return;

    await Promise.allSettled(
      targets.map((targetUid) =>
        notifyCustomer(
          targetUid,
          tripId,
          `New trip message from ${senderName}`,
          isPhoto ? "📷 Sent a photo" : preview || "Sent a message",
          "trip_chat_message",
          {
            senderId,
            senderRole,
            senderName,
            peerName: senderName,
            channel,
          },
          `user_${targetUid}`
        )
      )
    );
  }
);

/** Great-circle distance in km between two coordinates. */
export function haversineKm(
  lat1: number, lng1: number, lat2: number, lng2: number
): number {
  const toRad = (d: number) => (d * Math.PI) / 180;
  const dLat = toRad(lat2 - lat1);
  const dLng = toRad(lng2 - lng1);
  const a =
    Math.sin(dLat / 2) * Math.sin(dLat / 2) +
    Math.cos(toRad(lat1)) *
      Math.cos(toRad(lat2)) *
      Math.sin(dLng / 2) *
      Math.sin(dLng / 2);
  return 6371 * 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a));
}

/**
 * Reads Hub-configured maximum drop-off completion radius in meters.
 * Defaults to 500 meters if unconfigured or invalid.
 */
export async function getDropoffRadiusMeters(): Promise<number> {
  try {
    const snap = await db().collection("system_config").doc("remote_keys").get();
    if (snap.exists) {
      const val = snap.data()?.dropoffCompletionRadiusMeters ?? snap.data()?.dropoff_completion_radius_meters;
      if (typeof val === "number" && val > 0) return val;
    }
  } catch (_) {}
  try {
    const snap = await db().collection("system_configs").doc("global_default").get();
    if (snap.exists) {
      const val = snap.data()?.dropoffCompletionRadiusMeters ?? snap.data()?.dropoff_completion_radius_meters;
      if (typeof val === "number" && val > 0) return val;
    }
  } catch (_) {}
  return 500;
}

/**
 * Known dial codes mapped to disambiguate country prefixes.
 * Ordered longest to shortest so multi-digit codes match first.
 */
const KNOWN_DIAL_CODES = [
  "234", // Nigeria
  "229", // Benin
  "233", // Ghana
  "254", // Kenya
  "256", // Uganda
  "250", // Rwanda
  "255", // Tanzania
  "237", // Cameroon
  "225", // Côte d'Ivoire
  "221", // Senegal
  "228", // Togo
  "27",  // South Africa
  "20",  // Egypt
  "44",  // UK
  "33",  // France
  "49",  // Germany
  "91",  // India
  "86",  // China
  "971", // UAE
  "966", // Saudi Arabia
  "1",   // US / Canada
];

/**
 * Normalizes any raw phone number into canonical E.164 format.
 * - Strips all formatting characters (spaces, dashes, parentheses, dots).
 * - Removes duplicate dial codes (e.g. +234+234... or +234234...).
 * - Strips leading zero after country code (e.g. +2340816... -> +234816...).
 * - Strips leading zero on local numbers and prepends active dial code (e.g. 0816... -> +234816...).
 * - Supports Benin (+229), Ghana (+233), Kenya (+254), US/CA (+1), UK (+44), etc.
 */
export function normalizePhone(raw: unknown, defaultDialCode = "+234"): string {
  const str = String(raw ?? "").trim();
  if (!str) return "";

  let cleaned = str.replace(/[\s\(\)\-\.]/g, "");
  if (!cleaned) return "";

  const defaultPrefix = defaultDialCode.startsWith("+")
    ? defaultDialCode.slice(1)
    : defaultDialCode;

  // 1. If starts with '+'
  if (cleaned.startsWith("+")) {
    let digits = cleaned.slice(1);
    for (const code of KNOWN_DIAL_CODES) {
      if (digits.startsWith(code)) {
        let rest = digits.slice(code.length);
        while (rest.startsWith(code)) {
          rest = rest.slice(code.length);
        }
        if (code === "234") {
          while (rest.startsWith("0")) {
            rest = rest.slice(1);
          }
        } else if (code !== "229") {
          rest = rest.replace(/^0+/, "");
        }
        return `+${code}${rest}`;
      }
    }
    return `+${digits.replace(/^0+/, "")}`;
  }

  // 2. If starts with dial code digits without '+' (e.g. 2348161561592)
  for (const code of KNOWN_DIAL_CODES) {
    if (cleaned.startsWith(code) && cleaned.length >= code.length + 7) {
      let rest = cleaned.slice(code.length);
      while (rest.startsWith(code)) {
        rest = rest.slice(code.length);
      }
      if (code === "234") {
        while (rest.startsWith("0")) {
          rest = rest.slice(1);
        }
      } else if (code !== "229") {
        rest = rest.replace(/^0+/, "");
      }
      return `+${code}${rest}`;
    }
  }

  // 3. Plain local national number (e.g. 08161561592 or 8161561592)
  let national = cleaned;
  if (national.startsWith("0")) {
    national = national.slice(1);
  }
  return `+${defaultPrefix}${national}`;
}

export const normPhone = normalizePhone;

/**
 * Validates that a normalized phone number is either empty (optional)
 * or conforms to ITU-T E.164 international standard (+ followed by 8 to 15 digits).
 */
const phoneOk = (p: string) => {
  if (p === "") return true;
  return /^\+[1-9]\d{7,14}$/.test(p);
};

/**
 * Allow-listed cancellation reason codes (mirrors `CancelTripDialog` in
 * `sese_ride/lib/features/trips/presentation/cancel_trip_dialog.dart`).
 * Unknown codes collapse to `other` at the gate, so keep this set in step
 * with the client lists when reasons are added or renamed.
 */
const CANCEL_REASONS = new Set([
  "driver_taking_too_long",
  "changed_my_mind",
  "wrong_pickup",
  "wrong_dropoff",
  "fare_too_high",
  "booked_by_mistake",
  "driver_asked_to_cancel",
  "customer_no_show",
  "customer_asked_to_cancel",
  "pickup_too_far",
  "vehicle_issue",
  "emergency",
  "wrong_trip_match",
  "fare_too_low",
  "other",
]);

const isCoord = (lat: unknown, lng: unknown) =>
  typeof lat === "number" &&
  typeof lng === "number" &&
  Number.isFinite(lat) &&
  Number.isFinite(lng) &&
  lat >= -90 && lat <= 90 &&
  lng >= -180 && lng <= 180;

const db = () => admin.firestore();
const nowMs = () => Date.now();

/** Server-resolved customer verification: `users/{uid}` holds
 * `customerVerificationStatus: 'verified'` after sese_hub approval. */
async function isVerifiedCustomer(customerId: string): Promise<boolean> {
  try {
    const doc = await db().collection("users").doc(customerId).get();
    const data = doc.data() ?? {};
    return (
      data.customerVerificationStatus === "verified" ||
      data.isVerifiedCustomer === true
    );
  } catch {
    return false;
  }
}

/**
 * Owner-side phone-privacy flag: `users/{uid}.settings.hidePhoneNumber`.
 *
 * When true, the server withholds that user's raw number from trip documents
 * at write time (masked placeholder instead), so counterparties coordinate
 * through the in-app trip chat. Client-side masking alone was never a real
 * boundary — any client could read the raw field — so the flag is enforced
 * here, where the documents are minted. Mirrors `PrivacyMasking.maskPhone`
 * in sese_core; keep the two in step.
 */
export async function hidePhonesEnabled(uid: string): Promise<boolean> {
  if (!uid) return false;
  try {
    const doc = await db().collection("users").doc(uid).get();
    const settings = doc.data()?.settings;
    if (
      typeof settings === "object" &&
      settings !== null &&
      (settings as Record<string, unknown>).hidePhoneNumber === true
    ) {
      return true;
    }
    return false;
  } catch {
    // Fail closed to visible: a read error must not silently strip numbers
    // the parties need for coordination.
    return false;
  }
}

/** `08012345678` → `080****5678`. Short/empty input → fixed placeholder. */
export function maskPhone(raw: string): string {
  const digits = raw.replace(/\D/g, "");
  if (digits.length < 7) return "••••••";
  return `${digits.slice(0, 3)}****${digits.slice(-4)}`;
}

/**
 * Phone fields for a minted trip, masked when the customer opted into
 * number privacy. Returns the pickup/dropoff maps plus the top-level
 * coordination numbers — every copy the doc carries, so no raw value
 * survives anywhere on the document.
 */
async function maskedPhones(
  customerId: string,
  pickupPhone: string,
  dropoffPhone: string,
  d: CreateTripData
): Promise<Record<string, unknown>> {
  const pickupName = String(d.pickup?.name ?? d.pickupName ?? "").trim();
  const dropoffName = String(d.dropoff?.name ?? d.dropoffName ?? "").trim();
  if (!(await hidePhonesEnabled(customerId))) {
    return {
      phoneMasked: false,
      pickup: {
        lat: d.pickup.lat,
        lng: d.pickup.lng,
        address: String(d.pickup.address ?? ""),
        ...(pickupName ? { name: pickupName } : {}),
        phone: pickupPhone,
      },
      dropoff: {
        lat: d.dropoff.lat,
        lng: d.dropoff.lng,
        address: String(d.dropoff.address ?? ""),
        ...(dropoffName ? { name: dropoffName } : {}),
        phone: dropoffPhone,
      },
      pickupPhone,
      dropoffPhone,
      ...(pickupName ? { pickupName } : {}),
      ...(dropoffName ? { dropoffName } : {}),
    };
  }
  // Empty stays empty: masking an absent number into a placeholder would
  // fabricate a contact that was never given.
  const maskedPickup = pickupPhone === "" ? "" : maskPhone(pickupPhone);
  const maskedDropoff = dropoffPhone === "" ? "" : maskPhone(dropoffPhone);
  return {
    phoneMasked: true,
    pickup: {
      lat: d.pickup.lat,
      lng: d.pickup.lng,
      address: String(d.pickup.address ?? ""),
      ...(pickupName ? { name: pickupName } : {}),
      phone: maskedPickup,
    },
    dropoff: {
      lat: d.dropoff.lat,
      lng: d.dropoff.lng,
      address: String(d.dropoff.address ?? ""),
      ...(dropoffName ? { name: dropoffName } : {}),
      phone: maskedDropoff,
    },
    pickupPhone: maskedPickup,
    dropoffPhone: maskedDropoff,
    ...(pickupName ? { pickupName } : {}),
    ...(dropoffName ? { dropoffName } : {}),
  };
}

/**
 * Resolves a registered SeSe user's UID from a normalized E.164 phone number
 * (e.g. `+2348012345678`) for 3-way sender/recipient/driver trip visibility.
 */
async function resolveRegisteredUidByPhone(e164: string): Promise<string | null> {
  const clean = e164.trim();
  if (!clean) return null;
  try {
    const byE164 = await db()
      .collection("users")
      .where("phoneNumberE164", "==", clean)
      .limit(1)
      .get();
    if (!byE164.empty) return byE164.docs[0].id;

    const candidates = [clean];
    const noPlus = clean.startsWith("+") ? clean.slice(1) : clean;
    if (noPlus && noPlus !== clean) candidates.push(noPlus);
    if (clean.startsWith("+234") && clean.length === 14) {
      candidates.push(`0${clean.slice(4)}`);
    }
    const byPhone = await db()
      .collection("users")
      .where("phoneNumber", "in", candidates.slice(0, 10))
      .limit(1)
      .get();
    if (!byPhone.empty) return byPhone.docs[0].id;
  } catch (e) {
    console.warn(`resolveRegisteredUidByPhone(${clean}) failed: ${e}`);
  }
  return null;
}

// ── createTrip ─────────────────────────────────────────────────────────────

interface CreateTripData {
  pickup: { lat: number; lng: number; address?: string; phone?: string; name?: string };
  dropoff: { lat: number; lng: number; address?: string; phone?: string; name?: string };
  pickupPhone?: string;
  dropoffPhone?: string;
  pickupName?: string;
  dropoffName?: string;
  serviceType?: string;
  vehicleCategory?: string;
  category?: string;
  selectedTiers?: string[];
  fareToken?: string;
  distanceKm?: number;
  durationMins?: number;
}

/**
 * Callable: validates the booking, verifies the signed fareToken, and mints
 * the live trip document. Returns `{ tripId }`.
 */
function normalizeVehicleFareKey(raw: unknown): string {
  const s = String(raw ?? "").trim().toLowerCase();
  if (s === "keke") return "tricycle";
  if (s === "sedan") return "car";
  if (s === "bike" || s === "motorbike") return "motorcycle";
  return s;
}

function lookupVehicleFareFromMap(
  fareMap: Record<string, unknown> | undefined | null,
  candidateKeys: string[]
): number | null {
  if (!fareMap || typeof fareMap !== "object") return null;
  for (const rawKey of candidateKeys) {
    if (!rawKey) continue;
    const direct = fareMap[rawKey];
    if (typeof direct === "number" && Number.isFinite(direct) && direct > 0) {
      return direct;
    }
    const norm = normalizeVehicleFareKey(rawKey);
    for (const [k, v] of Object.entries(fareMap)) {
      if (
        normalizeVehicleFareKey(k) === norm &&
        typeof v === "number" &&
        Number.isFinite(v) &&
        v > 0
      ) {
        return v;
      }
    }
  }
  return null;
}

export const createTrip = guardedOnCall<CreateTripData>(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "You must sign in to book.");
  }
  const customerId = request.auth.uid;

  // ── Security gates (run before all booking logic) ─────────────────────────
  // App Check: reject calls from scripts / re-signed APKs lacking a valid
  // attestation token so that the callable cannot be used as an open booking API.
  // Suspension gate: banned customers cannot create trips even when SDK-cached
  // Firestore rules have not yet propagated.
  await requireAccountActive(customerId, "customer");
  const custSnap = await db().collection("users").doc(customerId).get();
  if (custSnap.exists && custSnap.data()?.complianceBlocked === true) {
    const reason = String(
      custSnap.data()?.complianceBlockedReason ??
        custSnap.data()?.rejectionReason ??
        "Update your profile to resolve the compliance notice."
    ).trim();
    throw new HttpsError(
      "failed-precondition",
      `Account verification revoked — booking is paused until resolved: ${reason}`
    );
  }
  const d = request.data ?? {};

  const pickupPhone = normalizePhone(d.pickupPhone ?? d.pickup?.phone);
  const dropoffPhone = normalizePhone(d.dropoffPhone ?? d.dropoff?.phone);
  // Secondary contact numbers are OPTIONAL: empty means the customer offers
  // no extra contact ("call me when you get there"). Only a malformed
  // non-empty entry is rejected. The booker's own account number is minted
  // onto the trip below and stays reachable regardless.
  if (!phoneOk(pickupPhone) || !phoneOk(dropoffPhone)) {
    throw new HttpsError(
      "invalid-argument",
      "Phone numbers are optional, but when provided they must be valid."
    );
  }
  if (!d.pickup || !d.dropoff || !isCoord(d.pickup.lat, d.pickup.lng) ||
      !isCoord(d.dropoff.lat, d.dropoff.lng)) {
    throw new HttpsError(
      "invalid-argument",
      "Both pickup and dropoff coordinates ({lat, lng}) are required."
    );
  }
  const serviceType = d.serviceType === "ride" ? "ride" : "send_item";
  if (!Array.isArray(d.selectedTiers) || d.selectedTiers.length === 0 ||
      d.selectedTiers.some((t) => typeof t !== "string" || !t.trim())) {
    throw new HttpsError(
      "invalid-argument",
      "At least one vehicle tier must be selected."
    );
  }

  // Heavy-duty mutual exclusion, enforced server-side so a hostile client
  // cannot page small-vehicle riders on a heavy-cargo broadcast by crafting
  // the payload directly. (Spec names this function `createRideDispatch`;
  // the real entry point is `createTrip` — enforced here.)
  if (serviceType !== "ride") {
    const rawTiers: unknown = d.selectedTiers;
    const tiers: string[] = Array.isArray(rawTiers) ? rawTiers.map(String) : [];
    const hasHeavy = tiers.some((t) => t === "van" || t === "truck");
    const hasSmall = tiers.some(
      (t) => t === "bicycle" || t === "tricycle" || t === "motorcycle"
    );
    if (hasHeavy && hasSmall) {
      throw new HttpsError(
        "invalid-argument",
        "Van/Truck cannot be combined with Bicycle, Tricycle, or Motorcycle " +
        "in one request. Split heavy cargo into its own booking."
      );
    }
  }

  // Zero-trust: the fare must come from calculateFare untampered and match route + serviceType.
  const verified = verifyFareToken(String(d.fareToken ?? ""));
  if (!verified || verified.uid !== customerId) {
    throw new HttpsError(
      "invalid-argument",
      "Fare verification failed. Please re-check the fare and try again."
    );
  }
  const tokenServiceType = String((verified as any).serviceType ?? "").trim().toLowerCase();
  const reqServiceType = String(d.serviceType ?? "ride").trim().toLowerCase();
  if (tokenServiceType && reqServiceType && tokenServiceType !== reqServiceType) {
    throw new HttpsError(
      "invalid-argument",
      "Fare token service type mismatch. Please recalculate your fare."
    );
  }
  const vPickup = (verified as any).pickup;
  const vDropoff = (verified as any).dropoff;
  if (
    vPickup && vDropoff &&
    Number.isFinite(Number(vPickup.lat)) && Number.isFinite(Number(vPickup.lng)) &&
    Number.isFinite(Number(vDropoff.lat)) && Number.isFinite(Number(vDropoff.lng)) &&
    d.pickup && d.dropoff
  ) {
    const pickDriftKm = haversineKm(Number(vPickup.lat), Number(vPickup.lng), Number(d.pickup.lat), Number(d.pickup.lng));
    const dropDriftKm = haversineKm(Number(vDropoff.lat), Number(vDropoff.lng), Number(d.dropoff.lat), Number(d.dropoff.lng));
    if (pickDriftKm > 0.35 || dropDriftKm > 0.35) {
      throw new HttpsError(
        "invalid-argument",
        "Route coordinates changed after fare calculation. Please recalculate your fare."
      );
    }
  }

  // Primary selected tier and its baseline fare
  const primaryTier = Array.isArray(d.selectedTiers) && d.selectedTiers.length > 0
    ? String(d.selectedTiers[0])
    : "";
  const primaryTierObj = verified.tiers.find((t) => t.tierId === primaryTier);
  const primaryBaselineFare = primaryTierObj?.fareAmount ?? verified.tiers[0]?.fareAmount ?? 0;
  const baselineFare = primaryBaselineFare;

  const customTierFares =
    (d as any).customTierFares && typeof (d as any).customTierFares === "object"
      ? (d as any).customTierFares
      : {};

  // Resolve custom fare for the primary tier if provided
  const customPrimaryFare = primaryTier && typeof customTierFares[primaryTier] === "number"
    ? Number(customTierFares[primaryTier])
    : 0;

  const rawProposedFare = typeof (d as any).proposedFare === "number" ? Number((d as any).proposedFare) : 0;
  // Maximum custom fare cap: 10x baseline fare or 500,000 max to prevent absurd/hostile inputs.
  const maxFareCap = Math.max(primaryBaselineFare * 10, 500_000);
  const boundedProposedFare = Math.min(Math.max(rawProposedFare, 0), maxFareCap);
  const proposedFare = Math.max(boundedProposedFare, customPrimaryFare, primaryBaselineFare);

  // Update tier entries in fareTiers to reflect custom/proposed fares (never below baseline)
  const updatedFareTiers = verified.tiers.map((t) => {
    const customForTier = typeof customTierFares[t.tierId] === "number" ? Number(customTierFares[t.tierId]) : 0;
    const boundedCustom = Math.min(Math.max(customForTier, 0), maxFareCap);
    let tierFare = t.fareAmount;
    if (boundedCustom > tierFare) {
      tierFare = boundedCustom;
    }
    if (t.tierId === primaryTier && proposedFare > tierFare) {
      tierFare = proposedFare;
    }
    return { ...t, fareAmount: tierFare };
  });

  // Payment rail & Payment Mode resolution
  const rawPaymentMode = String((d as any).paymentMode ?? "sender_pays").toLowerCase();
  const paymentMode = ["sender_pays", "receiver_pays", "split"].includes(rawPaymentMode)
    ? rawPaymentMode
    : "sender_pays";

  const rawPayment = String((d as any).paymentMethod ?? "cash").toLowerCase();
  let paymentMethod = ["card", "paystack", "online"].includes(rawPayment)
    ? "online"
    : "cash";

  // Receiver Pays: Automatically enforce Cash Only
  if (paymentMode === "receiver_pays") {
    paymentMethod = "cash";
  }

  // Check system-wide force PIN setting
  let forceDeliveryPinSystemWide = false;
  try {
    const remoteKeysSnap = await db().collection("system_config").doc("remote_keys").get();
    if (remoteKeysSnap.exists && remoteKeysSnap.data()?.forceDeliveryPinSystemWide === true) {
      forceDeliveryPinSystemWide = true;
    }
  } catch (_) {}

  // Rides never take a drop-off PIN: there is no recipient handoff, and
  // the driver completion path never asks for one on rides. Deliveries
  // require PIN only if system-wide forced or customer explicitly toggled on.
  const isPinRequired = serviceType !== "ride" &&
    (forceDeliveryPinSystemWide || (d as any).requireDeliveryPin === true);
  const pinCode = isPinRequired ? String(Math.floor(1000 + Math.random() * 9000)) : null;

  // Split payment validation if split selected
  let splitPaymentData: Record<string, unknown> | null = null;
  if (paymentMethod === "split" || (d as any).paymentMode === "split") {
    const recPhone = normPhone((d as any).receiverPhone ?? dropoffPhone);
    if (recPhone === "") {
      throw new HttpsError(
        "invalid-argument",
        "Split payment needs the receiver's phone number so their share " +
        "can be settled. Add it, or use Sender/Receiver Pays."
      );
    }
    const byE164 = await db()
      .collection("users")
      .where("phoneNumberE164", "==", recPhone.startsWith("234") ? `+${recPhone}` : recPhone)
      .limit(1)
      .get();
    let recSnap = byE164.empty ? null : byE164.docs[0];
    if (!recSnap) {
      const byLocal = await db()
        .collection("users")
        .where("phoneNumber", "==", recPhone)
        .limit(1)
        .get();
      recSnap = byLocal.empty ? null : byLocal.docs[0];
    }
    if (!recSnap) {
      throw new HttpsError(
        "invalid-argument",
        "Split payment requires both parties to be registered users. Ask the receiver to sign up, or select 'Sender Pays' / 'Receiver Pays'."
      );
    }
    // Server-authoritative split share validation: ensure senderShare + receiverShare equals proposedFare.
    let senderShare = Number((d as any).senderShareAmount ?? 0);
    let receiverShare = Number((d as any).receiverShareAmount ?? 0);
    if (
      !Number.isFinite(senderShare) ||
      !Number.isFinite(receiverShare) ||
      senderShare <= 0 ||
      receiverShare <= 0 ||
      Math.abs((senderShare + receiverShare) - proposedFare) > 0.01
    ) {
      senderShare = Math.round((proposedFare / 2) * 100) / 100;
      receiverShare = Math.round((proposedFare - senderShare) * 100) / 100;
    }

    splitPaymentData = {
      status: "pending_receiver_consent",
      senderShare,
      receiverShare,
      senderPaymentMethod: String((d as any).senderPaymentMethod ?? "cash"),
      receiverPaymentMethod: String((d as any).receiverPaymentMethod ?? "cash"),
      senderPhone: pickupPhone,
      receiverPhone: recPhone,
      receiverUid: recSnap.id,
      receiverConsentStatus: "pending",
      createdAt: admin.firestore.FieldValue.serverTimestamp(),
    };
  }

  // ── 3-Way Sender / Recipient App Linking ────────────────────────────────
  // When sender (pickupPhone) and/or recipient (dropoffPhone) phone numbers are
  // provided and belong to registered SeSe users, attach their UIDs so both
  // parties can track the trip live in-app alongside the driver.
  const splitRecUid =
    splitPaymentData && typeof splitPaymentData.receiverUid === "string"
      ? splitPaymentData.receiverUid
      : null;
  const [resolvedPickupUid, resolvedDropoffUid] = await Promise.all([
    pickupPhone ? resolveRegisteredUidByPhone(pickupPhone) : Promise.resolve(null),
    splitRecUid
      ? Promise.resolve(splitRecUid)
      : (dropoffPhone ? resolveRegisteredUidByPhone(dropoffPhone) : Promise.resolve(null)),
  ]);
  const senderUid = resolvedPickupUid ?? customerId;
  const recipientUid = resolvedDropoffUid && resolvedDropoffUid !== customerId
    ? resolvedDropoffUid
    : null;
  const participantSet = new Set<string>([customerId]);
  if (senderUid) participantSet.add(senderUid);
  if (recipientUid) participantSet.add(recipientUid);
  const participantUids = Array.from(participantSet);

  let customerName = "Customer";
  let customerPhone = "";
  let userNegativeBalance = 0;
  try {
    const custSnap = await db().collection("users").doc(customerId).get();
    if (custSnap.exists) {
      const cData = custSnap.data()!;
      customerName = String(cData.fullName ?? cData.name ?? "Customer");
      customerPhone = normPhone(
        cData.phoneNumberE164 ?? cData.phoneNumber ?? ""
      );
      userNegativeBalance = Math.max(0, Number(cData.outstandingNegativeBalance ?? 0));
    }
  } catch (_) {}

  // ── Wallet Escrow & Cash Collection Breakdown Engine ───────────────────
  let availableWalletBalance = 0;
  let walletNegativeBalance = 0;
  const custWalletRef = db().collection("wallets").doc(customerId);
  try {
    const custWalletSnap = await custWalletRef.get();
    if (custWalletSnap.exists) {
      const wData = custWalletSnap.data()!;
      const creditBal = typeof wData.seseCredits === "number" ? wData.seseCredits : 0;
      const escrowBal = typeof wData.escrowBalance === "number" ? wData.escrowBalance : 0;
      if (creditBal < 0) {
        walletNegativeBalance = Math.abs(creditBal);
      }
      availableWalletBalance = Math.max(0, creditBal - escrowBal);
    }
  } catch (e) {
    console.warn(`createTrip: wallet lookup warning: ${e}`);
  }

  const clientRecoveredDebt = Number((d as any).recoveredDebt ?? 0);
  const recoveredDebt = Math.max(userNegativeBalance, walletNegativeBalance, clientRecoveredDebt);
  const baseFare = proposedFare;
  const totalFare = baseFare + recoveredDebt;

  // Do NOT clear users/{customerId}.outstandingNegativeBalance here!
  // Clearing happens ONLY when the trip completes & settles in tripSettlement.ts,
  // preventing a customer from wiping debt by booking and immediately cancelling.

  let walletCoverageAmount = 0;
  let cashToCollect = totalFare;
  let collectAt: "pickup" | "dropoff" | "both" = "pickup";
  let payerRole: "sender" | "receiver" | "split" = "sender";
  let escrowLocked = false;
  let senderCashToCollect = 0;
  let receiverCashToCollect = 0;

  if (paymentMode === "receiver_pays") {
    // Receiver Pays: Cash Only, driver collects full fare from receiver at drop-off
    walletCoverageAmount = 0;
    cashToCollect = totalFare;
    receiverCashToCollect = totalFare;
    collectAt = "dropoff";
    payerRole = "receiver";
    escrowLocked = false;
  } else if (paymentMode === "split") {
    payerRole = "split";
    const senderShare = Number((d as any).senderShareAmount ?? totalFare / 2);
    const receiverShare = Number((d as any).receiverShareAmount ?? (totalFare - senderShare));
    receiverCashToCollect = receiverShare;

    if (paymentMethod === "cash") {
      walletCoverageAmount = 0;
      senderCashToCollect = senderShare;
      escrowLocked = false;
    } else {
      // Auto (smart default) or Wallet / Card
      walletCoverageAmount = roundToNearest100(Math.min(senderShare, availableWalletBalance));
      if (walletCoverageAmount > senderShare) {
        walletCoverageAmount = senderShare;
      }
      senderCashToCollect = Math.max(0, senderShare - walletCoverageAmount);
      escrowLocked = walletCoverageAmount > 0;
    }
    cashToCollect = senderCashToCollect + receiverCashToCollect;
    collectAt = senderCashToCollect > 0 ? "both" : "dropoff";
  } else {
    // "sender_pays"
    payerRole = "sender";
    collectAt = "pickup";
    walletCoverageAmount = 0;
    escrowLocked = false;
    if (paymentMethod === "online") {
      cashToCollect = 0;
      senderCashToCollect = 0;
    } else {
      cashToCollect = totalFare;
      senderCashToCollect = totalFare;
    }
  }

  // Lookup available Referral / Bonus Balance (unified referral commissions
  // and welcome/instant bonuses) for automatic checkout discount.
  let availableSeseCredits = 0;
  try {
    const custWalletSnap = await custWalletRef.get();
    if (custWalletSnap.exists) {
      const wData = custWalletSnap.data()!;
      if (typeof wData.referralBalance === "number" && wData.referralBalance > 0) {
        availableSeseCredits = wData.referralBalance;
      }
    }
  } catch (e) {
    console.warn(`createTrip: referralBalance lookup warning: ${e}`);
  }

  const applySeseCredits =
    (d as any).useSeseCredits !== false &&
    (d as any).applySeseCredits !== false &&
    (d as any).applyCredits !== false;
  let seseCreditsDiscount = 0;
  if (applySeseCredits && availableSeseCredits > 0 && paymentMode !== "receiver_pays") {
    seseCreditsDiscount = Number(Math.min(availableSeseCredits, totalFare).toFixed(2));
  }
  const fareAfterDiscount = Number(Math.max(0, totalFare - seseCreditsDiscount).toFixed(2));

  if (seseCreditsDiscount > 0) {
    if (cashToCollect > 0) {
      cashToCollect = Math.max(0, Number((cashToCollect - seseCreditsDiscount).toFixed(2)));
    }
    if (senderCashToCollect > 0) {
      senderCashToCollect = Math.max(0, Number((senderCashToCollect - seseCreditsDiscount).toFixed(2)));
    }
  }

  const ref = db().collection("trips").doc();
  const tripId = ref.id;

  const isOnlinePrepayment = paymentMethod === "online" && paymentMode !== "receiver_pays";
  const initialTripStatus = isOnlinePrepayment ? "pending_payment" : "SEARCHING_DRIVER";
  const initialBroadcastReady = !isOnlinePrepayment;

  const initialStatusHistory = [
    {
      from: "none",
      to: initialTripStatus,
      actor: customerId,
      role: "customer",
      timestamp: nowMs(),
    },
  ];

  const isVerifiedCust = await isVerifiedCustomer(customerId);
  const custUserSnap = await db().collection("users").doc(customerId).get();
  const custUserData = custUserSnap.data() ?? {};
  const rawUserSeq = String(custUserData.customerSequentialId ?? custUserData.sequentialId ?? "").trim();
  const customerPhotoUrl = await resolveAndSyncUserPhotoUrl(
    customerId,
    custUserData,
    customerName
  );
  let custSequentialId = rawUserSeq.startsWith("SC") ? rawUserSeq : "";
  if (!custSequentialId) {
    try {
      const custDocSnap = await db().collection("customers").doc(customerId).get();
      const cSeq = String(custDocSnap.data()?.sequentialId ?? "").trim();
      if (cSeq) custSequentialId = cSeq;
    } catch (_) {}
  }
  if (!custSequentialId) custSequentialId = rawUserSeq;

  const resolvedPickupAddress = String(d.pickup?.address ?? d.pickup?.name ?? (d as any).pickupAddress ?? "").trim();
  const resolvedDropoffAddress = String(d.dropoff?.address ?? d.dropoff?.name ?? (d as any).dropoffAddress ?? "").trim();
  const maskedPhoneMap = await maskedPhones(customerId, pickupPhone, dropoffPhone, d);
  const isHideCustomerPhone = maskedPhoneMap.phoneMasked === true;
  const safeCustomerPhone = isHideCustomerPhone && customerPhone ? maskPhone(customerPhone) : customerPhone;
  const isReceiveService =
    String(serviceType) === "receive_item" ||
    String((d as any).deliveryDirection ?? "").toLowerCase() === "receive" ||
    String((d as any).orderDirection ?? "").toLowerCase() === "receive";
  const counterpartyUserId = isReceiveService
    ? (senderUid && senderUid !== customerId ? senderUid : null)
    : (recipientUid && recipientUid !== customerId ? recipientUid : null);
  const counterpartyPhoneRaw = isReceiveService
    ? String(maskedPhoneMap.pickupPhone ?? pickupPhone ?? "")
    : String(maskedPhoneMap.dropoffPhone ?? dropoffPhone ?? "");
  const counterpartyPhone = isHideCustomerPhone && counterpartyPhoneRaw
    ? maskPhone(counterpartyPhoneRaw)
    : counterpartyPhoneRaw;
  const rawPickupName = String(maskedPhoneMap.pickupName ?? d.pickup?.name ?? "").trim();
  const rawDropoffName = String(maskedPhoneMap.dropoffName ?? d.dropoff?.name ?? "").trim();
  const [pickupContact, dropoffContact] = await Promise.all([
    isReceiveService
      ? buildTripContact({
          uid: senderUid && senderUid !== customerId ? senderUid : null,
          fallbackName: rawPickupName || "Pickup Contact",
          fallbackPhone: pickupPhone,
          hidePhone: isHideCustomerPhone,
          preferFallbackName: Boolean(rawPickupName),
        })
      : buildTripContact({
          uid: customerId,
          fallbackName: rawPickupName || customerName,
          fallbackPhone: pickupPhone || customerPhone,
          fallbackPhotoUrl: customerPhotoUrl,
          hidePhone: isHideCustomerPhone,
        }),
    isReceiveService
      ? buildTripContact({
          uid: customerId,
          fallbackName: rawDropoffName || customerName,
          fallbackPhone: dropoffPhone || customerPhone,
          fallbackPhotoUrl: customerPhotoUrl,
          hidePhone: isHideCustomerPhone,
        })
      : buildTripContact({
          uid: recipientUid,
          fallbackName: rawDropoffName || "Drop-off Contact",
          fallbackPhone: dropoffPhone,
          hidePhone: isHideCustomerPhone,
          preferFallbackName: Boolean(rawDropoffName),
        }),
  ]);
  const tuning = await getDispatchTuning();

  const normalizedSelectedVehicleTypes: string[] = [];
  const rawSelectedList = Array.isArray(d.selectedTiers) && d.selectedTiers.length > 0
    ? d.selectedTiers
    : [String(d.vehicleCategory ?? d.category ?? "car")];
  for (const rawItem of rawSelectedList) {
    const key = String(rawItem ?? "").trim().toLowerCase();
    if (key && !normalizedSelectedVehicleTypes.includes(key)) {
      normalizedSelectedVehicleTypes.push(key);
    }
  }

  const vehicleBaseFares: Record<string, number> = {};
  const vehicleTotalFares: Record<string, number> = {};
  for (const vKey of normalizedSelectedVehicleTypes) {
    const normKey = normalizeVehicleFareKey(vKey);
    const matchedTier = updatedFareTiers.find(
      (t) =>
        String(t.tierId ?? "").toLowerCase() === vKey ||
        normalizeVehicleFareKey(t.tierId) === normKey
    );
    const customForKey = lookupVehicleFareFromMap(customTierFares, [vKey, normKey]);
    const tierBase = Math.max(
      Number(matchedTier?.fareAmount ?? 0),
      customForKey ?? 0
    );
    const resolvedBase = tierBase > 0 ? tierBase : baseFare;
    vehicleBaseFares[vKey] = resolvedBase;
    vehicleTotalFares[vKey] = resolvedBase + recoveredDebt;
  }

  const tripDocPayload: Record<string, any> = {
    customerId,
    senderUid,
    ...(recipientUid ? { recipientUid } : {}),
    ...(counterpartyUserId ? { counterpartyUserId } : {}),
    ...(counterpartyPhone ? { counterpartyPhone } : {}),
    participantUids,
    pickupContact,
    dropoffContact,
    ...(custSequentialId ? { customerSequentialId: custSequentialId } : {}),
    customerName,
    ...(customerPhotoUrl ? { customerPhotoUrl } : {}),
    customerPhone: safeCustomerPhone,
    pickupAddress: resolvedPickupAddress,
    dropoffAddress: resolvedDropoffAddress,
    pickupLat: d.pickup.lat,
    pickupLng: d.pickup.lng,
    dropoffLat: d.dropoff.lat,
    dropoffLng: d.dropoff.lng,
    ...(Array.isArray((d as any).stops) && (d as any).stops.length > 0 ? { stops: (d as any).stops } : {}),
    statusHistory: initialStatusHistory,
    tripBooker: {
      uid: customerId,
      customerId,
      ...(custSequentialId ? { sequentialId: custSequentialId } : {}),
      name: customerName,
      fullName: customerName,
      phone: safeCustomerPhone,
      phoneNumber: safeCustomerPhone,
    },
    createdBy: {
      uid: customerId,
      name: customerName,
      fullName: customerName,
      phone: safeCustomerPhone,
    },
    serviceType,
    status: initialTripStatus,
    broadcastReady: initialBroadcastReady,
    paymentStatus: isOnlinePrepayment ? "pending_payment" : (paymentMethod === "online" ? "paid" : "cash"),
    chargeStatus: isOnlinePrepayment ? "pending" : (paymentMethod === "online" ? "captured" : "cash"),
    isVerifiedCustomer: isVerifiedCust,
    allowBidding: tuning.allowBidding !== false && (d as any).allowBidding !== false && (d as any).allow_bidding !== false,
    allow_bidding: tuning.allowBidding !== false && (d as any).allowBidding !== false && (d as any).allow_bidding !== false,
    ...maskedPhoneMap,
    deliveryPinRequired: isPinRequired,
    deliveryPinVerified: !isPinRequired,
    order: {
      requireDeliveryPin: isPinRequired,
    },
    ...(splitPaymentData ? { splitPaymentStatus: "pending_receiver_consent", splitPayment: splitPaymentData } : {}),
    selectedTiers: d.selectedTiers,
    selectedVehicleTypes: normalizedSelectedVehicleTypes,
    vehicleBaseFares,
    negativeWalletDebt: recoveredDebt,
    outstandingBalance: recoveredDebt,
    vehicleTotalFares,
    vehicleCategory: String(d.vehicleCategory ?? d.category ?? (Array.isArray(d.selectedTiers) && d.selectedTiers.length > 0 ? d.selectedTiers[0] : "car")).toLowerCase(),
    fareToken: d.fareToken,
    fareTiers: updatedFareTiers,
    base_trip_fare: baseFare,
    baseTripFare: baseFare,
    baseFare,
    outstanding_debt: recoveredDebt,
    outstandingDebt: recoveredDebt,
    recoveredDebt,
    total_collectible_fare: totalFare,
    totalCollectibleFare: totalFare,
    totalFare,
    broadcast_fare: baseFare,
    broadcastFare: baseFare,
    baselineFare,
    proposedFare: baseFare,
    fareAmount: baseFare,
    broadcastFareFormatted: `₦${baseFare.toLocaleString()}`,
    fareFormatted: `₦${baseFare.toLocaleString()}`,
    totalCollectibleFareFormatted: `₦${totalFare.toLocaleString()}`,
    outstandingBalanceIncluded: recoveredDebt,
    driverAcceptedFinancialsReleased: false,
    fareBoosted: false,
    boostPercent: 0,
    paymentMethod,
    paymentMode,
    walletCoverageAmount,
    originalFare: totalFare,
    creditDiscountApplied: seseCreditsDiscount,
    fareAfterDiscount,
    seseCreditsDiscount,
    referralDiscount: seseCreditsDiscount,
    cashToCollect,
    collectAt,
    payerRole,
    escrowLocked,
    senderCashToCollect,
    receiverCashToCollect,
    paymentBreakdown: {
      base_trip_fare: baseFare,
      baseTripFare: baseFare,
      baseFare,
      outstanding_debt: recoveredDebt,
      outstandingDebt: recoveredDebt,
      recoveredDebt,
      total_collectible_fare: totalFare,
      totalCollectibleFare: totalFare,
      totalFare,
      broadcast_fare: baseFare,
      broadcastFare: baseFare,
      walletCoverageAmount,
      seseCreditsDiscount,
      referralDiscount: seseCreditsDiscount,
      cashToCollect,
      senderCashToCollect,
      receiverCashToCollect,
      collectAt,
      payerRole,
      escrowLocked,
      driverAcceptedFinancialsReleased: false,
    },
    senderShareAmount: (d as any).senderShareAmount != null
      ? Number((d as any).senderShareAmount)
      : (splitPaymentData ? Number(splitPaymentData.senderShare) : null),
    receiverShareAmount: (d as any).receiverShareAmount != null
      ? Number((d as any).receiverShareAmount)
      : (splitPaymentData ? Number(splitPaymentData.receiverShare) : null),
    customTierFares,
    distanceKm: verified.distanceKm,
    durationMins: verified.durationMins,
    declineCount: 0,
    reassignmentCount: 0,
    reassignmentHistory: [],
    idlePromptSent: false,
    attemptedDriverIds: [],
    pingDriverId: null,
    pingExpiresAt: null,
    driver: null,
    driverLocation: null,
    createdAt: admin.firestore.FieldValue.serverTimestamp(),
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
  };

  // Atomic transaction: allocates sequential RTID/DTID order code, locks wallet escrow, AND mints the trip doc
  const normalizedServiceType = String(serviceType || "").toLowerCase();
  const isDeliveryOrder =
    normalizedServiceType === "delivery" ||
    normalizedServiceType === "send_item" ||
    normalizedServiceType === "receive_item" ||
    normalizedServiceType === "parcel" ||
    normalizedServiceType === "package";
  const orderCounterRef = db().collection("counters").doc("order_ids");
  let allocatedOrderCode = "";

  await db().runTransaction(async (tx) => {
    const orderCounterSnap = await tx.get(orderCounterRef);
    const counterData = orderCounterSnap.exists ? (orderCounterSnap.data() ?? {}) : {};
    const prevSeq = Number(isDeliveryOrder ? (counterData.deliverySeq ?? 0) : (counterData.rideSeq ?? 0));
    const nextSeq = (Number.isFinite(prevSeq) && prevSeq >= 0 ? prevSeq : 0) + 1;
    allocatedOrderCode = `${isDeliveryOrder ? "DTID" : "RTID"}${String(nextSeq).padStart(4, "0")}`;

    let actualCoverage = 0;
    let actualCoverageKobo = 0;
    let escrowWalletSnap: admin.firestore.DocumentSnapshot | null = null;
    let txCustSeqId: string | null = custSequentialId || null;

    if (escrowLocked && walletCoverageAmount > 0) {
      escrowWalletSnap = await tx.get(custWalletRef);
      if (!txCustSeqId) {
        const uSnap = await tx.get(db().collection("users").doc(customerId));
        txCustSeqId = (uSnap.data()?.sequentialId as string | undefined) || null;
      }
    }

    // All reads complete — perform writes below
    tx.set(
      orderCounterRef,
      {
        [isDeliveryOrder ? "deliverySeq" : "rideSeq"]: nextSeq,
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      },
      { merge: true }
    );

    if (escrowLocked && walletCoverageAmount > 0 && escrowWalletSnap) {
      const wData = escrowWalletSnap.exists ? escrowWalletSnap.data()! : {};
      const creditBal = typeof wData.seseCredits === "number" ? wData.seseCredits : 0;
      const currentEscrow = typeof wData.escrowBalance === "number" ? wData.escrowBalance : 0;
      const realAvailable = Math.max(0, creditBal - currentEscrow);

      actualCoverage = Math.min(walletCoverageAmount, realAvailable);
      actualCoverageKobo = nairaToKobo(actualCoverage);

      if (actualCoverage > 0) {
        tx.set(
          custWalletRef,
          {
            userId: customerId,
            seseCredits: admin.firestore.FieldValue.increment(-actualCoverage),
            escrowBalance: admin.firestore.FieldValue.increment(actualCoverage),
            currency: "NGN",
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          },
          { merge: true }
        );

        tx.set(
          custWalletRef.collection("transactions").doc(`${tripId}_escrow_hold`),
          {
            type: "trip_escrow_hold",
            role: "customer",
            sequentialId: txCustSeqId,
            userId: txCustSeqId || customerId,
            uid: customerId,
            amountNaira: -actualCoverage,
            amountKobo: -actualCoverageKobo,
            amount: -actualCoverageKobo,
            tripId,
            orderCode: allocatedOrderCode,
            displayOrderId: allocatedOrderCode,
            currency: "NGN",
            note: `Locked in escrow for active trip ${allocatedOrderCode}`,
            createdAt: admin.firestore.FieldValue.serverTimestamp(),
          }
        );

        persistFinancialAuditLogInTx(tx, {
          tripId,
          type: "escrow_lock",
          accountId: customerId,
          amountNaira: -actualCoverage,
          amountKobo: -actualCoverageKobo,
          currency: "NGN",
          note: `Locked in escrow for active trip ${allocatedOrderCode}`,
          timestamp: Date.now(),
          stage: "creation",
          invariantsChecked: true,
        });
      }
    }

    if (seseCreditsDiscount > 0) {
      const discountKobo = nairaToKobo(seseCreditsDiscount);
      tx.set(
        custWalletRef,
        {
          userId: customerId,
          referralBalance: admin.firestore.FieldValue.increment(-seseCreditsDiscount),
          currency: "NGN",
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );

      const txRef = custWalletRef.collection("transactions").doc(`${tripId}_sese_credits_discount`);
      tx.set(txRef, {
        type: "sese_credits_trip_discount",
        role: "customer",
        amount: -discountKobo,
        amountKobo: -discountKobo,
        amountNaira: -seseCreditsDiscount,
        tripId,
        orderCode: allocatedOrderCode,
        displayOrderId: allocatedOrderCode,
        currency: "NGN",
        note: `Referral / Bonus Balance applied as Trip Discount on trip ${allocatedOrderCode}`,
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
      });

      const custUserRef = db().collection("users").doc(customerId);
      tx.set(
        custUserRef,
        {
          referralBalance: admin.firestore.FieldValue.increment(-seseCreditsDiscount),
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );
    }

    tx.set(ref, {
      ...tripDocPayload,
      orderCode: allocatedOrderCode,
      displayOrderId: allocatedOrderCode,
      sequentialId: allocatedOrderCode,
    });

    persistTripChangeLogInTx(tx, {
      tripId,
      from: "none",
      to: initialTripStatus,
      actor: customerId,
      role: "customer",
      timestamp: Date.now(),
    });
  });

  // Save PIN doc for secure driver verification
  if (isPinRequired && pinCode != null) {
    try {
      await db().collection("delivery_pins").doc(ref.id).set({
        tripId: ref.id,
        customerId,
        ...(recipientUid ? { recipientUid } : {}),
        ...(senderUid && senderUid !== customerId ? { senderUid } : {}),
        pin: pinCode,
        verified: false,
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
      });
      await notifyCustomer(
        customerId,
        ref.id,
        "Delivery PIN",
        `Your delivery verification code is ${pinCode}. Share it with your recipient — the driver will ask for it at drop-off.`,
        "delivery_pin_issued"
      );
      if (recipientUid && recipientUid !== customerId) {
        await notifyCustomer(
          recipientUid,
          ref.id,
          "Delivery Verification PIN",
          `Your delivery PIN from ${customerName} is ${pinCode}. Share this code with the driver at drop-off.`,
          "delivery_pin_issued",
          {},
          `user_${recipientUid}`
        );
      }
    } catch (e) {
      console.warn(`createTrip: PIN issue failed: ${e}`);
    }
  }

  // Notify linked 3-way sender / recipient app users so the live trip appears
  // in their SeSe app immediately alongside the driver.
  const externalParticipants = participantUids.filter((id) => id !== customerId);
  if (externalParticipants.length > 0) {
    await Promise.allSettled(
      externalParticipants.map((linkedUid) => {
        const isRec = linkedUid === recipientUid;
        const roleWord = isRec ? "recipient" : "sender";
        return notifyCustomer(
          linkedUid,
          ref.id,
          serviceType === "ride" ? "Shared Trip Live" : "Live Delivery Linked",
          `${customerName} booked a trip with you as the ${roleWord}. Open SeSe to track it live with the driver.`,
          "shared_trip_linked",
          { role: roleWord },
          `user_${linkedUid}`
        );
      })
    );
  }

  return { tripId: ref.id };
});

// ── Cascading matchmaking ──────────────────────────────────────────────────

interface NearbyDriver {
  id: string;
  distanceKm: number;
  isStackedOrder?: boolean;
  priorTripId?: string;
}

function pickupOf(data: admin.firestore.DocumentData): { lat: number; lng: number } | null {
  const pickup = data.pickup as { lat?: unknown; lng?: unknown } | undefined;
  if (
    pickup &&
    typeof pickup.lat === "number" &&
    typeof pickup.lng === "number"
  ) {
    return { lat: pickup.lat, lng: pickup.lng };
  }
  return null;
}

/**
 * Nearest online drivers to the pickup, excluding already-attempted ones.
 * Distances come from each driver doc's `lastLocation` (refreshed on the
 * goOnline handshake and every GPS heartbeat). Drivers without a fix sort
 * last. Results are capped to the coverage radius, nearest first.
 */
async function getMinWalletBalanceToOnline(): Promise<number> {
  try {
    const snap = await db().collection("system_configs").doc("financials").get();
    const raw = snap.data()?.minCreditUnitsToOnline ?? snap.data()?.minWalletBalanceToOnline;
    if (typeof raw === "number" && Number.isFinite(raw)) return raw;
  } catch (_) {}
  return 0.00;
}

async function findNearestDrivers(
  attempted: string[],
  serviceType: string,
  pickup: { lat: number; lng: number },
  count: number,
  tuning: DispatchTuning,
  radiusKm?: number,
  vehicleCategory?: string,
  customerId?: string,
  selectedTiers?: string[]
): Promise<NearbyDriver[]> {
  const snap = await db()
    .collection("drivers")
    .where("isOnline", "==", true)
    .orderBy("lastSeen", "desc")
    .limit(tuning.candidateLimit)
    .get();

  const readinessConfig = await getDriverReadinessConfig();
  const ranked: NearbyDriver[] = [];
  for (const doc of snap.docs) {
    if (attempted.includes(doc.id)) continue;

    // Self-dispatch protection: never ping or match the customer as the driver
    if (customerId && doc.id === customerId) continue;

    const data = doc.data();

    // Driver Readiness Check gate: skip newly approved drivers until they pass
    // the 1-order practice ride (unblocked immediately if admin disables feature
    // or for legacy drivers without readinessCompleted === false).
    if (isDriverBlockedByReadiness(data as Record<string, unknown>, readinessConfig)) {
      continue;
    }

    // Document expiry dispatch pause: check driver profile + vehicles (with Hub admin override)
    if (data.compliancePaused === true) {
      continue;
    }
    try {
      const [driverSnap, fleetSnap] = await Promise.all([
        db().collection("drivers").doc(doc.id).get(),
        db().collection("drivers").doc(doc.id).collection("vehicles").limit(20).get(),
      ]);
      const dData = (driverSnap.data() ?? {}) as Record<string, unknown>;
      const vehicles = fleetSnap.docs.map((v) => ({
        id: v.id,
        data: (v.data() ?? {}) as Record<string, unknown>,
      }));
      const compliance = evaluateDriverDocumentCompliance(dData, vehicles);
      if (compliance.isOrderPaused) {
        continue;
      }
      // Do not direct-ping accept-blocked drivers (avoids ignored-ping acceptance-rate penalties;
      // locked drivers remain online and can still browse marketplace orders).
      const acceptEligibility = evaluateDriverOrderAcceptanceEligibility(
        dData,
        nowMs()
      );
      if (!acceptEligibility.allowed) {
        continue;
      }
    } catch (_) {}

    // Strict Vehicle Category & Tier Isolation Guard:
    // Drivers MUST have a valid active vehicle category set when online.
    const activeCat = String(data.activeVehicleCategory ?? data.vehicleCategory ?? "").toLowerCase();
    if (!activeCat) {
      continue;
    }

    const allowedCats = new Set<string>();
    if (vehicleCategory && vehicleCategory.trim()) {
      allowedCats.add(vehicleCategory.trim().toLowerCase());
    }
    if (Array.isArray(selectedTiers)) {
      for (const t of selectedTiers) {
        if (typeof t === "string" && t.trim()) {
          allowedCats.add(t.trim().toLowerCase());
        }
      }
    }

    if (allowedCats.size > 0 && !allowedCats.has(activeCat)) {
      continue;
    }

    const tiers: string[] = Array.isArray(data.serviceTiers)
      ? data.serviceTiers.map(String)
      : [];
    // No tier allow-list on the driver doc = eligible for everything.
    if (tiers.length > 0 && serviceType === "ride" && !tiers.includes("ride")) {
      continue;
    }

    const loc = data.lastLocation as { lat?: unknown; lng?: unknown } | undefined;

    // Active Trip Blocking Rule & Stacked Order Proximity Criteria:
    let isStackedOrder = false;
    let priorTripId: string | undefined = undefined;

    try {
      const activeTripSnap = await db()
        .collection("trips")
        .where("driverId", "==", doc.id)
        .where("status", "in", [
          "DRIVER_ACCEPTED",
          "DRIVER_ARRIVING",
          "DRIVER_ARRIVED",
          "IN_PROGRESS",
          "pending_customer_approval",
        ])
        .limit(1)
        .get();

      if (!activeTripSnap.empty) {
        const activeTripDoc = activeTripSnap.docs[0];
        const activeTripData = activeTripDoc.data();
        const activeStatus = String(activeTripData.status ?? "");

        // 1. By default, stacked orders must be enabled globally in dispatch config
        if (!tuning.allowStackedOrders) {
          continue;
        }

        // 2. Driver MUST be in the final stage: IN_PROGRESS (en route to drop-off)
        if (activeStatus !== "IN_PROGRESS") {
          continue;
        }

        // 3. Driver MUST have reported location and active trip MUST have valid drop-off coordinates
        const dropoffLat = Number(
          activeTripData.dropoff?.lat ?? activeTripData.dropoffLocation?.latitude ?? activeTripData.dropoffLat ?? 0
        );
        const dropoffLng = Number(
          activeTripData.dropoff?.lng ?? activeTripData.dropoffLocation?.longitude ?? activeTripData.dropoffLng ?? 0
        );

        if (!loc || typeof loc.lat !== "number" || typeof loc.lng !== "number" || !dropoffLat || !dropoffLng) {
          continue;
        }

        // 4. Distance to active drop-off MUST be <= maxDistanceToDropoffKm (default 2.0 km)
        const distToDropoffKm = haversineKm(loc.lat, loc.lng, dropoffLat, dropoffLng);
        if (distToDropoffKm > tuning.maxDistanceToDropoffKm) {
          continue;
        }

        // 5. Estimated time to drop-off MUST be <= maxRemainingTimeMinutes (default 10 min)
        const driverSpeedKmh = typeof data.speedKmh === "number" && data.speedKmh > 5 ? data.speedKmh : 25;
        const estTimeMinutes = (distToDropoffKm / driverSpeedKmh) * 60;
        if (estTimeMinutes > tuning.maxRemainingTimeMinutes) {
          continue;
        }

        // Passed all stacked order proximity criteria!
        isStackedOrder = true;
        priorTripId = activeTripDoc.id;
      }
    } catch (e) {
      console.warn(`findNearestDrivers: stacked order evaluation warning for driver ${doc.id}: ${e}`);
    }

    const distanceKm =
      loc && typeof loc.lat === "number" && typeof loc.lng === "number"
        ? haversineKm(pickup.lat, pickup.lng, loc.lat, loc.lng)
        : Number.POSITIVE_INFINITY;
    // Stage radius defaults to the outer cap when the caller passes none.
    const capKm = radiusKm ?? tuning.dispatchRadiusKm;
    if (distanceKm <= capKm) {
      ranked.push({ id: doc.id, distanceKm, isStackedOrder, priorTripId });
    }
  }
  ranked.sort((a, b) => a.distanceKm - b.distanceKm);
  return ranked.slice(0, count);
}

function attemptedIdsOf(data: admin.firestore.DocumentData): string[] {
  return Array.isArray(data.attemptedDriverIds)
    ? data.attemptedDriverIds.map(String)
    : [];
}

/**
 * Step 4 Fallback: drop the order into the Public Order Pool (MARKETPLACE_OPEN).
 * Every online driver within the extended pool radius (up to 15 km or Hub-configured
 * pool radius) will see it available to claim from the pool.
 */
async function dropToPublicPool(
  tripRef: admin.firestore.DocumentReference
): Promise<void> {
  const tuning = await getDispatchTuning();
  const poolExpiresAt = nowMs() + tuning.publicPoolDurationMs;
  await tripRef.update({
    status: "MARKETPLACE_OPEN",
    isPoolOrder: true,
    dispatchTier: 3,
    dispatchStep: 4,
    pingDriverId: null,
    pingDriverIds: [],
    pingExpiresAt: null,
    tierExpiresAt: null,
    poolExpiresAt,
    declineCount: admin.firestore.FieldValue.increment(1),
    droppedToPoolAt: admin.firestore.FieldValue.serverTimestamp(),
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    statusHistory: admin.firestore.FieldValue.arrayUnion({
      from: "WAITING_FOR_ACCEPTANCE",
      to: "MARKETPLACE_OPEN",
      actor: "system_dispatch",
      role: "system",
      reason: "sequential_dispatch_fallback_to_public_pool",
      timestamp: nowMs(),
    }),
  });
}

/**
 * Sequential 1 -> 2 -> 3 -> Public Pool Dispatch Router
 *
 * Implements strict, sequential single-driver matching:
 * - Step 1: 1st nearest online driver within Hub-configured radius (0-3 km default).
 * - Step 2: 2nd nearest online driver within Hub-configured radius on timeout/rejection.
 * - Step 3: 3rd nearest online driver within Hub-configured radius on timeout/rejection.
 * - Step 4: Drop to Public Order Pool (MARKETPLACE_OPEN) if all three reject or time out.
 */
export async function advanceSequentialDispatch(
  tripRef: admin.firestore.DocumentReference,
  data: admin.firestore.DocumentData,
  tuning: DispatchTuning
): Promise<boolean> {
  // Gate: online card bookings must NOT broadcast to drivers until payment is verified
  if (
    data.broadcastReady === false ||
    data.status === "pending_payment" ||
    data.status === "PENDING_PAYMENT" ||
    data.status === "PAYMENT_FAILED"
  ) {
    return false;
  }

  const pickup = pickupOf(data);
  const attempted = attemptedIdsOf(data);
  const currentStep =
    typeof data.dispatchStep === "number" ? data.dispatchStep : attempted.length;

  // If already at or beyond maxSequentialDrivers attempted (default 1), automatically drop into Public Order Pool
  const maxSeqLimit = tuning.maxSequentialDrivers ?? 1;
  if (
    currentStep >= maxSeqLimit ||
    attempted.length >= maxSeqLimit
  ) {
    await dropToPublicPool(tripRef);
    return false;
  }

  const nextStep = currentStep + 1;
  const serviceType = String(data.serviceType ?? "ride");
  const vehicleCategory = String(
    data.vehicleCategory ??
      (Array.isArray(data.selectedTiers) && data.selectedTiers.length > 0
        ? data.selectedTiers[0]
        : "")
  ).toLowerCase();
  const customerId = String(
    data.customerId ??
      data.userId ??
      (data.customer && typeof data.customer === "object" ? data.customer.uid : "") ??
      ""
  );

  const selectedTiers = Array.isArray(data.selectedTiers)
    ? data.selectedTiers.map((t: unknown) => String(t).toLowerCase())
    : [];

  const nearest =
    pickup == null
      ? []
      : await findNearestDrivers(
          attempted,
          serviceType,
          pickup,
          1,
          tuning,
          tuning.tier1RadiusKm,
          vehicleCategory,
          customerId,
          selectedTiers
        );

  if (nearest.length === 0) {
    // No more eligible drivers within configured radius (0-3 km) -> drop directly to Public Order Pool
    await dropToPublicPool(tripRef);
    return false;
  }

  const targetDriver = nearest[0];
  const stepExpiresAt = nowMs() + tuning.tier1TimeoutMs;

  const tripUpdates: Record<string, any> = {
    status: "WAITING_FOR_ACCEPTANCE",
    dispatchTier: 1,
    dispatchStep: nextStep,
    tier1DriverId: targetDriver.id,
    pingDriverId: targetDriver.id,
    pingDriverIds: [targetDriver.id],
    pingExpiresAt: stepExpiresAt,
    tierExpiresAt: stepExpiresAt,
    attemptedDriverIds: admin.firestore.FieldValue.arrayUnion(targetDriver.id),
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    statusHistory: admin.firestore.FieldValue.arrayUnion({
      from: String(data.status ?? ""),
      to: "WAITING_FOR_ACCEPTANCE",
      actor: "system_dispatch",
      role: "system",
      reason: `sequential_dispatch_step_${nextStep}`,
      driverId: targetDriver.id,
      distanceKm: targetDriver.distanceKm,
      isStackedOrder: targetDriver.isStackedOrder === true,
      priorTripId: targetDriver.priorTripId ?? null,
      timestamp: nowMs(),
    }),
  };

  if (targetDriver.isStackedOrder) {
    tripUpdates.isStackedOrder = true;
    tripUpdates.priorTripId = targetDriver.priorTripId ?? null;
  }

  await tripRef.update(tripUpdates);

  // Pre-acceptance scoping: push targeted notification carrying exclusively broadcast_fare
  const broadcastFareAmount = Number(
    data.broadcast_fare ??
    data.broadcastFare ??
    data.base_trip_fare ??
    data.baseTripFare ??
    data.baseFare ??
    data.fareAmount ??
    0
  );
  const currency = String(data.currencySymbol ?? "₦");
  const offerExtras: Record<string, string> = {
    tripId: tripRef.id,
    dispatchStep: String(nextStep),
    pickupAddress: String(data.pickupAddress ?? data.pickup?.address ?? ""),
    dropoffAddress: String(data.dropoffAddress ?? data.dropoff?.address ?? ""),
    pickup: String(data.pickupAddress ?? data.pickup?.address ?? ""),
    dropoff: String(data.dropoffAddress ?? data.dropoff?.address ?? ""),
    fare: String(broadcastFareAmount),
    currency,
    expiresAtMs: String(stepExpiresAt),
    broadcast_fare: String(broadcastFareAmount),
    fareFormatted: `${currency}${broadcastFareAmount.toLocaleString()}`,
    fareAmount: String(broadcastFareAmount),
    distanceKm: String(data.distanceKm ?? targetDriver.distanceKm ?? 0),
    pickupLat: String(data.pickupLat ?? data.pickup?.lat ?? 0),
    pickupLng: String(data.pickupLng ?? data.pickup?.lng ?? 0),
    dropoffLat: String(data.dropoffLat ?? data.dropoff?.lat ?? 0),
    dropoffLng: String(data.dropoffLng ?? data.dropoff?.lng ?? 0),
    category: String(data.category ?? data.serviceType ?? "ride"),
    serviceType: String(data.serviceType ?? data.category ?? "ride"),
  };

  const offerTitle = `New Order • ${currency}${broadcastFareAmount.toLocaleString()}`;
  const offerBody = `Pickup: ${offerExtras.pickupAddress}\nDrop-off: ${offerExtras.dropoffAddress}`;

  await Promise.allSettled([
    notifyDriver(
      targetDriver.id,
      tripRef.id,
      offerTitle,
      offerBody,
      "new_trip_offer",
      offerExtras
    ),
  ]);

  return true;
}

/** Sequential Dispatch entry point on order creation. */
export const onTripCreated = onDocumentCreated(
  "trips/{tripId}",
  async (
    event: FirestoreEvent<QueryDocumentSnapshot | undefined, { tripId: string }>
  ) => {
    const snap = event.data;
    if (!snap) return;
    const data = snap.data();
    if (data.status !== "SEARCHING_DRIVER" || data.broadcastReady === false) return;
    const tuning = await getDispatchTuning();
    await advanceSequentialDispatch(snap.ref, data, tuning);
  }
);

/**
 * Triggers sequential dispatch for a verified/ready trip.
 * Safe to call after payment settlement or cash switch.
 */
export async function dispatchTrip(tripId: string): Promise<boolean> {
  const tripRef = db().collection("trips").doc(tripId);
  const snap = await tripRef.get();
  if (!snap.exists) return false;
  const data = snap.data()!;
  if (data.status !== "SEARCHING_DRIVER" || data.broadcastReady === false) return false;
  const tuning = await getDispatchTuning();
  return advanceSequentialDispatch(tripRef, data, tuning);
}

/**
 * Scheduled sweep (every minute): advances timed-out sequential offers (Step 1 -> 2 -> 3 -> Public Pool),
 * expires ignored pings ("skipped_by_driver"), and restarts dispatch for long-waiting searches.
 */
export const sweepTripPings = onSchedule("* * * * *", async () => {
  const cutoff = nowMs();
  const tuning = await getDispatchTuning();

  // 1. Advance sequential offers whose deadline passed.
  const tier1Due = await db()
    .collection("trips")
    .where("status", "==", "WAITING_FOR_ACCEPTANCE")
    .where("dispatchTier", "==", 1)
    .where("tierExpiresAt", "<", cutoff)
    .limit(25)
    .get();
  for (const doc of tier1Due.docs) {
    const data = doc.data();
    // Never hijack Hub-assigned exclusive trips back into auto-dispatch/marketplace.
    if (data.isHubReassignedPool === true) continue;
    const ignored: string | undefined = data.pingDriverId;
    if (ignored) {
      // Do NOT penalize a locked/unverified driver's acceptance rate or mark orders as
      // ignored/rejected if they are blocked at Accept.
      let driverAcceptBlocked = false;
      try {
        const drvDoc = await db().collection("drivers").doc(ignored).get();
        if (drvDoc.exists) {
          driverAcceptBlocked = !evaluateDriverOrderAcceptanceEligibility(
            (drvDoc.data() ?? {}) as Record<string, unknown>,
            cutoff
          ).allowed;
        }
      } catch (_) {}
      if (!driverAcceptBlocked) {
        await doc.ref.update({
          cancellationSource: "skipped_by_driver",
          rejections: admin.firestore.FieldValue.arrayUnion({
            driverId: ignored,
            action: "skipped",
            timestamp: cutoff,
          }),
        });
      }
    }
    const fresh = (await doc.ref.get()).data();
    if (!fresh || fresh["status"] !== "WAITING_FOR_ACCEPTANCE") continue;
    await advanceSequentialDispatch(doc.ref, fresh, tuning);
  }

  // 2. Legacy pings without tier fields (pre-cascade docs): expire them.
  const stale = await db()
    .collection("trips")
    .where("status", "==", "WAITING_FOR_ACCEPTANCE")
    .where("pingExpiresAt", "<", cutoff)
    .limit(25)
    .get();
  for (const doc of stale.docs) {
    const data = doc.data();
    if (typeof data.dispatchTier === "number") continue; // handled above
    // Never leak Hub-assigned exclusive trips into SEARCHING_DRIVER / public pool.
    if (data.isHubReassignedPool === true) continue;
    const ignoredDriverId: string | undefined = data.pingDriverId;
    let legacyDriverAcceptBlocked = false;
    if (ignoredDriverId) {
      try {
        const drvDoc = await db().collection("drivers").doc(ignoredDriverId).get();
        if (drvDoc.exists) {
          legacyDriverAcceptBlocked = !evaluateDriverOrderAcceptanceEligibility(
            (drvDoc.data() ?? {}) as Record<string, unknown>,
            cutoff
          ).allowed;
        }
      } catch (_) {}
    }
    await doc.ref.update({
      status: "SEARCHING_DRIVER",
      pingDriverId: null,
      pingExpiresAt: null,
      ...(legacyDriverAcceptBlocked
        ? {}
        : {
            cancellationSource: "skipped_by_driver",
            declineCount: admin.firestore.FieldValue.increment(1),
          }),
      ...(ignoredDriverId
        ? {
            attemptedDriverIds: admin.firestore.FieldValue.arrayUnion(ignoredDriverId),
            ...(legacyDriverAcceptBlocked
              ? {}
              : {
                  rejections: admin.firestore.FieldValue.arrayUnion({
                    driverId: ignoredDriverId,
                    action: "skipped",
                    timestamp: cutoff,
                  }),
                }),
          }
        : {}),
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    });
  }

  // 4. Re-dispatch long-waiting searches (nobody online at creation).
  const searching = await db()
    .collection("trips")
    .where("status", "==", "SEARCHING_DRIVER")
    .limit(25)
    .get();
  for (const doc of searching.docs) {
    const data = doc.data();
    if (data.broadcastReady === false) continue;
    const updated = data.updatedAt?.toMillis?.() ?? 0;
    if (cutoff - updated < tuning.repingIntervalMs) continue;
    await advanceSequentialDispatch(doc.ref, data, tuning);
  }

  // 4b. Expire abandoned online bookings (> 15 mins) that never completed payment
  try {
    const stalePending = await db()
      .collection("trips")
      .where("status", "in", ["pending_payment", "PENDING_PAYMENT"])
      .limit(20)
      .get();
    for (const doc of stalePending.docs) {
      const data = doc.data();
      const createdMs = data.createdAt?.toMillis?.() ?? 0;
      if (createdMs > 0 && cutoff - createdMs > 15 * 60 * 1000) {
        await doc.ref.update({
          status: "PAYMENT_FAILED",
          paymentStatus: "failed",
          chargeStatus: "failed",
          broadcastReady: false,
          cancellationSource: "payment_timeout",
          cancellationReason: "Online checkout expired after 15 minutes",
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        });
      }
    }
  } catch (e) {
    console.warn(`sweepTripPings: stale pending cleanup error: ${e}`);
  }

  // 5. 30-Minute Idle Marketplace Price Adjustment Prompt
  const thirtyMinsAgo = cutoff - 30 * 60 * 1000;
  const idleTrips = await db()
    .collection("trips")
    .where("status", "==", "MARKETPLACE_OPEN")
    .where("idlePromptSent", "==", false)
    .limit(25)
    .get();

  for (const doc of idleTrips.docs) {
    const data = doc.data();
    const createdMs = data.createdAt?.toMillis?.() ?? 0;
    if (createdMs > 0 && createdMs < thirtyMinsAgo) {
      await doc.ref.update({
        idlePromptSent: true,
        statusMessage: "Increase price to get a driver faster",
        idlePromptAt: admin.firestore.FieldValue.serverTimestamp(),
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      });
      try {
        await db()
          .collection("users")
          .doc(data.customerId)
          .collection("notifications")
          .add({
            title: "Get a driver faster",
            body: "Increase price to get a driver faster",
            tripId: doc.id,
            type: "idle_trip_price_prompt",
            createdAt: admin.firestore.FieldValue.serverTimestamp(),
          });
      } catch {
        /* best effort */
      }
    }
  }

  // 6. Public Order Pool Expiration & Order Timeout (Hub-Configured Pool Duration)
  // When an order sits in the public pool (MARKETPLACE_OPEN or MARKETPLACE_LIST) beyond
  // the Hub-configured duration limit (default: 60 min), automatically transition to
  // `returned_to_customer` so it clears out of all driver feeds and notifies customer.
  const poolTimeoutMs = tuning.publicPoolDurationMs;
  for (const poolStatus of ["MARKETPLACE_OPEN", "MARKETPLACE_LIST"] as const) {
    const poolDue = await db()
      .collection("trips")
      .where("status", "==", poolStatus)
      .limit(25)
      .get();

    for (const doc of poolDue.docs) {
      const data = doc.data();
      const droppedAt =
        data.droppedToPoolAt?.toMillis?.() ??
        data.updatedAt?.toMillis?.() ??
        data.createdAt?.toMillis?.() ??
        0;
      const poolExpiresAt =
        typeof data.poolExpiresAt === "number"
          ? data.poolExpiresAt
          : droppedAt > 0
          ? droppedAt + poolTimeoutMs
          : 0;

      if (poolExpiresAt > 0 && cutoff >= poolExpiresAt) {
        await doc.ref.update({
          status: "returned_to_customer",
          isExpired: true,
          expiredAt: admin.firestore.FieldValue.serverTimestamp(),
          statusMessage: "Please increase the fare to catch nearby drivers' attention.",
          cancellationSource: "pool_timeout_returned_to_customer",
          pingDriverId: null,
          pingDriverIds: [],
          pingExpiresAt: null,
          tierExpiresAt: null,
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          statusHistory: admin.firestore.FieldValue.arrayUnion({
            from: data.status,
            to: "returned_to_customer",
            actor: "system_dispatch",
            role: "system",
            reason: "public_pool_timeout_expired",
            timestamp: cutoff,
          }),
        });

        const customerId = String(data.customerId ?? data.userId ?? "");
        if (customerId) {
          try {
            await notifyCustomer(
              customerId,
              doc.id,
              "Order Returned",
              "Please increase the fare to catch nearby drivers' attention.",
              "trip_returned_to_customer",
              { tripId: doc.id, status: "returned_to_customer" }
            );
          } catch {
            /* best effort */
          }
        }
      }
    }
  }
});

// ── Driver actions ─────────────────────────────────────────────────────────

/**
 * Eligibility check shared by accept/decline.
 * Strict single-driver matching: caller must match pingDriverId exclusively.
 */
function isPingTarget(
  data: admin.firestore.DocumentData,
  driverId: string
): boolean {
  if (data.status !== "WAITING_FOR_ACCEPTANCE") return false;
  if (data.pingDriverId === driverId) return true;
  if (Array.isArray(data.pingDriverIds) && data.pingDriverIds.includes(driverId)) {
    return true;
  }
  if (Array.isArray(data.reassignedPoolDriverIds) && data.reassignedPoolDriverIds.includes(driverId)) {
    return true;
  }
  return false;
}

export async function requirePingedDriver(
  tripId: string,
  driverId: string
): Promise<admin.firestore.DocumentSnapshot> {
  const ref = db().collection("trips").doc(tripId);
  const snap = await ref.get();
  if (!snap.exists) {
    throw new HttpsError("not-found", "Trip not found.");
  }
  const data = snap.data()!;
  if (!isPingTarget(data, driverId)) {
    throw new HttpsError(
      "failed-precondition",
      "This trip is no longer waiting on you."
    );
  }
  if (typeof data.pingExpiresAt === "number" && data.pingExpiresAt < nowMs()) {
    throw new HttpsError("deadline-exceeded", "Your ping expired.");
  }
  return snap;
}

function extractPhotoUrlFromRecord(data?: Record<string, unknown> | null): string {
  if (!data) return "";
  for (const key of [
    "photoUrl",
    "photoURL",
    "profileImageUrl",
    "profilePhotoUrl",
    "avatarUrl",
    "photo",
    "imageUrl",
  ]) {
    const val = String(data[key] ?? "").trim();
    if (val) return val;
  }
  return "";
}

export async function resolveAndSyncUserPhotoUrl(
  uid: string,
  primaryData?: Record<string, unknown> | null,
  displayName?: string
): Promise<string> {
  const cleanUid = String(uid ?? "").trim();
  if (!cleanUid) return "";

  let photoUrl = extractPhotoUrlFromRecord(primaryData);

  if (!photoUrl) {
    try {
      const publicSnap = await db()
        .collection("users")
        .doc(cleanUid)
        .collection("public")
        .doc("profile")
        .get();
      photoUrl = extractPhotoUrlFromRecord(publicSnap.data());
    } catch { /* optional */ }
  }

  if (!photoUrl) {
    try {
      const userSnap = await db().collection("users").doc(cleanUid).get();
      photoUrl = extractPhotoUrlFromRecord(userSnap.data());
    } catch { /* optional */ }
  }

  if (!photoUrl) {
    try {
      const driverSnap = await db().collection("drivers").doc(cleanUid).get();
      photoUrl = extractPhotoUrlFromRecord(driverSnap.data());
    } catch { /* optional */ }
  }

  if (!photoUrl) {
    try {
      const authRecord = await admin.auth().getUser(cleanUid);
      photoUrl = String(authRecord.photoURL ?? "").trim();
    } catch { /* optional */ }
  }

  if (photoUrl) {
    const cleanName = String(displayName ?? "").trim();
    const publicPayload: Record<string, unknown> = {
      photoUrl,
      photoURL: photoUrl,
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    };
    if (cleanName) {
      publicPayload.fullName = cleanName;
      publicPayload.displayName = cleanName;
    }
    db()
      .collection("users")
      .doc(cleanUid)
      .collection("public")
      .doc("profile")
      .set(publicPayload, { merge: true })
      .catch(() => {});

    db()
      .collection("users")
      .doc(cleanUid)
      .set({ photoUrl, photoURL: photoUrl }, { merge: true })
      .catch(() => {});
  }

  return photoUrl;
}

export async function buildTripContact(opts: {
  uid: string | null;
  fallbackName: string;
  fallbackPhone: string;
  fallbackPhotoUrl?: string;
  hidePhone: boolean;
  preferFallbackName?: boolean;
}): Promise<{
  uid: string | null;
  name: string;
  phone: string;
  photoUrl: string;
}> {
  const cleanUid = opts.uid ? String(opts.uid).trim() : null;
  let userData: Record<string, unknown> = {};
  if (cleanUid) {
    try {
      const uSnap = await db().collection("users").doc(cleanUid).get();
      if (uSnap.exists) userData = uSnap.data() ?? {};
    } catch { /* optional */ }
  }
  const userFullName = String(
    userData.fullName ??
      userData.displayName ??
      [userData.firstName, userData.lastName].filter(Boolean).join(" ") ??
      ""
  ).trim();
  const cleanFallbackName = String(opts.fallbackName ?? "").trim();
  const resolvedName = opts.preferFallbackName
    ? (cleanFallbackName || userFullName || "Customer")
    : (userFullName || cleanFallbackName || "Customer");

  const userRawPhone = String(
    userData.phoneNumberE164 ?? userData.phoneNumber ?? userData.phone ?? ""
  ).trim();
  const rawPhone = String(opts.fallbackPhone ?? "").trim() || userRawPhone;
  const resolvedPhone =
    opts.hidePhone && rawPhone ? maskPhone(rawPhone) : rawPhone;

  let photoUrl = String(opts.fallbackPhotoUrl ?? "").trim();
  if (!photoUrl && cleanUid) {
    photoUrl = await resolveAndSyncUserPhotoUrl(cleanUid, userData, resolvedName);
  }
  return {
    uid: cleanUid,
    name: resolvedName,
    phone: resolvedPhone,
    photoUrl,
  };
}

/**
 * Builds the canonical driver snapshot attached to a claimed trip.
 * Drivers CANNOT hide their own number in Driver Mode (`hidePhonesEnabled(driverId)`
 * is intentionally ignored). Symmetric masking is applied later per-trip only when
 * the customer opted into `hidePhoneNumber`.
 */
async function driverSnapshot(driverId: string): Promise<Record<string, unknown>> {
  try {
    const doc = await db().collection("drivers").doc(driverId).get();
    const d = doc.exists ? doc.data()! : {};
    let vehicle: Record<string, unknown> = {};
    try {
      const v = await db()
        .collection("drivers").doc(driverId)
        .collection("vehicles").limit(1).get();
      if (!v.empty) vehicle = v.docs[0].data();
    } catch { /* vehicle optional */ }
    let rawPhone = String(d.phoneNumberE164 ?? d.phoneNumber ?? d.phone ?? "").trim();
    const fullName = String(d.fullName ?? d.name ?? "Driver");
    let seqId = String(d.sequentialId ?? "").trim();
    if (!seqId || !rawPhone) {
      try {
        const uDoc = await db().collection("users").doc(driverId).get();
        const uData = uDoc.data() ?? {};
        if (!seqId) seqId = String(uData.sequentialId ?? "").trim();
        if (!rawPhone) {
          rawPhone = String(
            uData.phoneNumberE164 ?? uData.phoneNumber ?? uData.phone ?? ""
          ).trim();
        }
      } catch { /* optional */ }
    }
    const resolvedPhotoUrl = await resolveAndSyncUserPhotoUrl(driverId, d, fullName);
    return {
      driverId,
      sequentialId: seqId,
      name: fullName,
      fullName,
      photoUrl: resolvedPhotoUrl,
      rating: Number(d.rating ?? 0),
      phone: rawPhone,
      phoneMasked: false,
      plateNumber: String(vehicle.licensePlate ?? vehicle.plateNumber ?? ""),
      vehicleModel: String(
        [vehicle.make, vehicle.model].filter(Boolean).join(" ") || vehicle.model || ""
      ),
      vehicleColor: String(vehicle.color ?? ""),
    };
  } catch {
    return {
      driverId,
      sequentialId: "",
      name: "Driver",
      fullName: "Driver",
      phone: "",
      phoneMasked: false,
    };
  }
}

/**
 * Driver accepts → trip goes live with the driver sheet payload.
 *
 * Atomic first-wins claim inside a Firestore transaction
 * (claimOrderAtomic semantics):
 * - Tier 1: caller must be a current ping target.
 * - Tier 3 (MARKETPLACE_OPEN / MARKETPLACE_LIST): any online driver may
 *   claim; the transaction aborts for losers once `driver` is set, so
 *   double assignment is impossible even when two drivers tap the same
 *   millisecond.
 * - Pending bids are verified before assignment: the claimer's own pending
 *   bid (if any) is marked accepted and every other pending bid is
 *   rejected, so no stale `pending` bid survives a claim.
 */
export const acceptTrip = guardedOnCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Drivers must sign in.");
  }
  const driverId = request.auth.uid;
  const tripId = String(request.data?.tripId ?? "");
  if (!tripId) throw new HttpsError("invalid-argument", "tripId is required.");

  // ── Security gates ────────────────────────────────────────────────────────
  // The driver-record suspension check happens inside the transaction below
  // (verification status), but we also gate on the shared user record here
  // so a banned driver with a still-valid driver doc cannot slip through.
  await requireAccountActive(driverId, "driver");
  const drvSnap = await db().collection("drivers").doc(driverId).get();
  if (drvSnap.exists) {
    const preDriverData = (drvSnap.data() ?? {}) as Record<string, unknown>;
    const preEligibility = evaluateDriverOrderAcceptanceEligibility(
      preDriverData,
      nowMs()
    );
    if (!preEligibility.allowed) {
      throw new HttpsError(
        "failed-precondition",
        preEligibility.reason ||
          "Complete your profile verification to continue accepting orders.",
        {
          code: preEligibility.errorCode || PROFILE_INCOMPLETE_ACCEPT_BLOCKED,
          verificationStatus: String(preDriverData.verificationStatus ?? ""),
          reviewGraceGranted: preDriverData.reviewGraceGranted === true,
          initialGraceExpiresAtMs: parseServerTimestampMs(
            preDriverData.initialGraceExpiresAt
          ),
          reviewGraceExpiresAtMs: parseServerTimestampMs(
            preDriverData.reviewGraceExpiresAt
          ),
        }
      );
    }
  }

  const snapshot = await driverSnapshot(driverId);
  await db().runTransaction(async (tx) => {
    const ref = db().collection("trips").doc(tripId);
    const snap = await tx.get(ref);
    if (!snap.exists) {
      throw new HttpsError("not-found", "Trip not found.");
    }

    // Multi-device session guard: ensure driver is currently online and
    // that this device session has not been superseded by another device.
    const statusDoc = await tx.get(db().collection("driver_status").doc(driverId));
    if (statusDoc.exists) {
      const sData = statusDoc.data() ?? {};
      if (sData.isOnline !== true) {
        throw new HttpsError(
          "failed-precondition",
          "You are currently offline. Go online to accept trips."
        );
      }
      const clientSessionId = request.data?.sessionId ? String(request.data.sessionId) : null;
      if (clientSessionId && sData.activeSessionId && sData.activeSessionId !== clientSessionId) {
        throw new HttpsError(
          "failed-precondition",
          "This session is no longer active. You went online on another device."
        );
      }
      // Cross-trip double-booking guard: verify the LIVE trip document before
      // blocking so a stale/orphaned driver_status.activeTripId from an older
      // cancelled/completed/reassigned trip (or a customer-side trip) NEVER
      // blocks the driver from accepting a new external order.
      const existingActiveTripId = String(sData.activeTripId ?? "").trim();
      if (existingActiveTripId && existingActiveTripId !== tripId) {
        const existingTripSnap = await tx.get(
          db().collection("trips").doc(existingActiveTripId)
        );
        if (existingTripSnap.exists) {
          const ex = existingTripSnap.data() ?? {};
          const exStatus = String(ex.status ?? "").toUpperCase();
          const exDriverId = String(ex.driverId ?? ex.driver?.driverId ?? "").trim();
          const exCustomerId = String(ex.customerId ?? "").trim();
          const isTrulyActiveDriverTrip =
            exDriverId === driverId &&
            exCustomerId !== driverId &&
            (exStatus === "DRIVER_ACCEPTED" ||
              exStatus === "DRIVER_ARRIVING" ||
              exStatus === "DRIVER_ARRIVED" ||
              exStatus === "IN_PROGRESS" ||
              exStatus === "PENDING_CUSTOMER_APPROVAL");
          if (isTrulyActiveDriverTrip) {
            throw new HttpsError(
              "failed-precondition",
              "You already have an active trip in progress. Complete it before accepting another order."
            );
          }
        }
      }
    }

    // Low balance guard: Allow accepting trips whenever referralBonusBalance > 0
    // (even if seseCredits < 0). Block only when referralBonusBalance <= 0 AND seseCredits < minBalance.
    const walletDoc = await tx.get(db().collection("wallets").doc(driverId));
    const userBalDoc = await tx.get(db().collection("users").doc(driverId));
    const wData = walletDoc.exists ? (walletDoc.data() ?? {}) : {};
    const uBalData = userBalDoc.exists ? (userBalDoc.data() ?? {}) : {};
    const driverCredits = typeof wData.seseCredits === "number" ? wData.seseCredits : 0;
    const driverReferralBonus =
      typeof wData.referralBalance === "number"
        ? wData.referralBalance
        : typeof uBalData.referralBalance === "number"
          ? uBalData.referralBalance
          : 0;
    const minBalance = await getMinWalletBalanceToOnline();
    if (driverReferralBonus <= 0 && driverCredits < minBalance) {
      throw new HttpsError(
        "failed-precondition",
        "Your balance is low. Please top up to accept trips."
      );
    }

    const data = snap.data()!;
    const status = String(data.status ?? "");

    // Idempotent retry: if this driver has already claimed/accepted this trip,
    // succeed safely rather than failing due to duplicate network requests.
    if (data.driverId === driverId || data.driver?.driverId === driverId) {
      return;
    }

    // Self-assignment guard: drivers cannot accept orders they created as customer
    const orderCustomerId = String(data.customerId ?? data.userId ?? (data.customer && typeof data.customer === "object" ? data.customer.uid : "") ?? "");
    if (orderCustomerId && orderCustomerId === driverId) {
      throw new HttpsError(
        "failed-precondition",
        "You cannot accept an order you created as a customer."
      );
    }

    // Zero-trust Active Vehicle Approval & Category Isolation Gate (runs for all trip acceptances)
    const driverDocSnap = await tx.get(db().collection("drivers").doc(driverId));
    if (!driverDocSnap.exists || driverDocSnap.data()?.isOnline !== true) {
      throw new HttpsError(
        "failed-precondition",
        "You are currently offline. Go online to accept trips."
      );
    }
    const claimer = driverDocSnap.data()!;
    const readinessConfig = await getDriverReadinessConfig();
    if (isDriverBlockedByReadiness(claimer as Record<string, unknown>, readinessConfig)) {
      throw new HttpsError(
        "failed-precondition",
        "Complete your 1-order Readiness Check practice ride before accepting live customer orders.",
        { code: "DRIVER_READINESS_REQUIRED" }
      );
    }
    const txNow = new Date();
    const txEligibility = evaluateDriverOrderAcceptanceEligibility(
      claimer as Record<string, unknown>,
      txNow.getTime()
    );
    if (!txEligibility.allowed) {
      throw new HttpsError(
        "failed-precondition",
        txEligibility.reason ||
          "Complete your profile verification to continue accepting orders.",
        {
          code: txEligibility.errorCode || PROFILE_INCOMPLETE_ACCEPT_BLOCKED,
          verificationStatus: String(claimer.verificationStatus ?? ""),
          reviewGraceGranted: claimer.reviewGraceGranted === true,
          initialGraceExpiresAtMs: parseServerTimestampMs(
            claimer.initialGraceExpiresAt
          ),
          reviewGraceExpiresAtMs: parseServerTimestampMs(
            claimer.reviewGraceExpiresAt
          ),
        }
      );
    }

    const activeVehicleId = String(claimer.activeVehicleId ?? "");
    const activeVehicleCategory = String(claimer.activeVehicleCategory ?? "").toLowerCase();

    const fleetSnap = await tx.get(
      db()
        .collection("drivers")
        .doc(driverId)
        .collection("vehicles")
        .limit(20)
    );

    if (txEligibility.isVerified) {
      const compliance = evaluateDriverDocumentCompliance(
        claimer as Record<string, unknown>,
        fleetSnap.docs.map((vDoc) => ({
          id: vDoc.id,
          data: (vDoc.data() ?? {}) as Record<string, unknown>,
        }))
      );
      if (compliance.isOrderPaused) {
        throw new HttpsError(
          "failed-precondition",
          compliance.pausedReason ||
            "New orders are paused because a required document expired. Upload a replacement to resume."
        );
      }
    }

    let activeDoc = fleetSnap.docs.find((vDoc) => vDoc.id === activeVehicleId);
    if (!activeDoc) {
      activeDoc = fleetSnap.docs.find((vDoc) => vDoc.data()?.isActiveSelected === true);
    }

    if (!activeDoc && !txEligibility.isInGrace) {
      throw new HttpsError(
        "failed-precondition",
        "No active vehicle selected for this session. Go offline and select a verified vehicle."
      );
    }

    const activeVData = activeDoc?.data() ?? {};
    const vStatus = String(activeVData.verificationStatus ?? activeVData.status ?? "").toUpperCase();
    const isVehicleApproved = vStatus === "APPROVED" || vStatus === "VERIFIED" || activeVData.isVerified === true;
    if (!isVehicleApproved && !txEligibility.isInGrace) {
      throw new HttpsError(
        "failed-precondition",
        "Your active vehicle is pending admin approval and cannot accept orders."
      );
    }

    // Category & Tier Isolation Check (strict multi-vehicle + ride-tier enforcement)
    const reqCat = String(data.vehicleCategory ?? "").toLowerCase().trim();
    const reqTiers = Array.isArray(data.selectedTiers)
      ? data.selectedTiers
          .map((t: unknown) => String(t).toLowerCase().trim())
          .filter(Boolean)
      : [];
    const allowedCats = new Set<string>();
    if (reqTiers.length > 0) {
      for (const t of reqTiers) allowedCats.add(t);
    } else if (reqCat) {
      allowedCats.add(reqCat);
    }

    const effectiveDriverCat = (
      activeVehicleCategory || String(activeVData.category ?? "").toLowerCase()
    ).trim();
    const activeDriverRideTier = String(
      activeVData.rideTier ?? activeVData.tier ?? ""
    )
      .toLowerCase()
      .trim();
    const matchesCategoryOrTier =
      allowedCats.has(effectiveDriverCat) ||
      (activeDriverRideTier.length > 0 && allowedCats.has(activeDriverRideTier));
    if (allowedCats.size > 0 && !matchesCategoryOrTier) {
      throw new HttpsError(
        "failed-precondition",
        `Your active vehicle (${activeDriverRideTier || effectiveDriverCat}) cannot accept orders for this trip category.`
      );
    }

    if (status === "WAITING_FOR_ACCEPTANCE") {
      if (!isPingTarget(data, driverId)) {
        throw new HttpsError(
          "failed-precondition",
          "This trip is no longer waiting on you."
        );
      }
      if (typeof data.pingExpiresAt === "number" && data.pingExpiresAt < nowMs()) {
        throw new HttpsError("deadline-exceeded", "Your ping expired.");
      }
    } else if (status === "MARKETPLACE_OPEN" || status === "MARKETPLACE_LIST") {
      // Vehicle checks handled by the zero-trust gate above
    } else {
      throw new HttpsError(
        "failed-precondition",
        "This trip is no longer available."
      );
    }

    if (data.driver?.driverId) {
      throw new HttpsError(
        "failed-precondition",
        "Another driver claimed this trip first."
      );
    }

    // Verify pending bids before assignment: accept the claimer's own
    // pending bid (keeps bid history consistent) and reject everyone
    // else's so no stale pending bid outlives the claim.
    const pendingBids = await tx.get(
      ref.collection("bids").where("status", "==", "pending")
    );
    for (const b of pendingBids.docs) {
      if (b.id === driverId) {
        tx.update(b.ref, {
          status: "accepted",
          acceptedAt: admin.firestore.FieldValue.serverTimestamp(),
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        });
      } else {
        tx.update(b.ref, {
          status: "rejected",
          rejectedReason: "trip_claimed_by_driver",
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        });
      }
    }

    // If this claiming driver previously skipped or rejected this order,
    // supersede that preliminary rejection record so the trip state cleanly resolves.
    const existingRejections = Array.isArray(data.rejections) ? data.rejections : [];
    const updatedRejections = existingRejections.map((r: any) =>
      r && r.driverId === driverId ? { ...r, superseded: true, supersededAt: nowMs() } : r
    );

    const isPoolClaim =
      status === "MARKETPLACE_OPEN" ||
      status === "MARKETPLACE_LIST" ||
      data.isPoolOrder === true ||
      data.droppedToPoolAt != null ||
      data.dispatchStep === 4;

    const fallbackBaseTripFare = Number(
      data.base_trip_fare ??
      data.baseTripFare ??
      data.broadcast_fare ??
      data.broadcastFare ??
      data.baseFare ??
      data.fareAmount ??
      0
    );
    const outstandingDebt = Number(
      data.negativeWalletDebt ??
      data.outstandingBalance ??
      data.outstanding_debt ??
      data.outstandingDebt ??
      data.recoveredDebt ??
      data.outstandingBalanceIncluded ??
      0
    );

    // Resolve the winning driver's own vehicle category / ride tier fare from
    // `vehicleBaseFares` (or `fareTiers`) so a Motorcycle driver accepting a
    // multi-vehicle order locks Motorcycle's fare, never Bicycle's.
    const driverRideTier = String(
      activeVData.rideTier ?? activeVData.tierId ?? claimer.activeRideTier ?? ""
    ).trim().toLowerCase();
    const driverFareLookupKeys = [
      driverRideTier,
      effectiveDriverCat,
      normalizeVehicleFareKey(effectiveDriverCat),
    ].filter((k) => k.length > 0);

    let resolvedBaseFare = lookupVehicleFareFromMap(
      data.vehicleBaseFares as Record<string, unknown> | undefined,
      driverFareLookupKeys
    );
    if (resolvedBaseFare == null && Array.isArray(data.fareTiers)) {
      for (const candidateKey of driverFareLookupKeys) {
        const normKey = normalizeVehicleFareKey(candidateKey);
        const matchTier = data.fareTiers.find(
          (t: any) =>
            t &&
            typeof t === "object" &&
            (String(t.tierId ?? "").toLowerCase() === candidateKey ||
              normalizeVehicleFareKey(t.tierId) === normKey)
        );
        if (matchTier && typeof matchTier.fareAmount === "number" && matchTier.fareAmount > 0) {
          resolvedBaseFare = Number(matchTier.fareAmount);
          break;
        }
      }
    }
    const baseTripFare = resolvedBaseFare != null && resolvedBaseFare > 0
      ? resolvedBaseFare
      : fallbackBaseTripFare;

    const mappedTotalFare = lookupVehicleFareFromMap(
      data.vehicleTotalFares as Record<string, unknown> | undefined,
      driverFareLookupKeys
    );
    const totalCollectibleFare =
      mappedTotalFare != null && mappedTotalFare > 0
        ? mappedTotalFare
        : (baseTripFare + outstandingDebt);

    const acceptedVehicleType = effectiveDriverCat || driverRideTier || String(data.vehicleCategory ?? "car").toLowerCase();
    const finalCashToCollect = data.paymentMethod === "cash"
      ? totalCollectibleFare
      : Number(data.cashToCollect ?? 0);

    // Symmetric customer-controlled privacy: driver never hides their number on their own,
    // but if the customer opted into hidePhoneNumber (data.phoneMasked === true), mask the
    // driver's phone number as well so both parties use in-app call/chat only.
    const tripPhoneMasked = data.phoneMasked === true;
    const rawDriverPhone = String(snapshot.phone ?? "").trim();
    const effectiveDriverPhone =
      tripPhoneMasked && rawDriverPhone ? maskPhone(rawDriverPhone) : rawDriverPhone;
    const effectiveDriverSnapshot: Record<string, unknown> = {
      ...snapshot,
      phone: effectiveDriverPhone,
      phoneMasked: tripPhoneMasked,
    };

    tx.update(ref, {
      status: "DRIVER_ACCEPTED",
      driver: effectiveDriverSnapshot,
      driverId: driverId,
      driverName: String(effectiveDriverSnapshot.fullName ?? "Driver"),
      ...(String(effectiveDriverSnapshot.photoUrl ?? "").trim()
        ? { driverPhotoUrl: String(effectiveDriverSnapshot.photoUrl).trim() }
        : {}),
      driverPhone: effectiveDriverPhone,
      vehiclePlate: String(effectiveDriverSnapshot.plateNumber ?? ""),
      driverSequentialId: String(effectiveDriverSnapshot.sequentialId ?? ""),
      acceptedVehicleType,
      vehicleCategory: acceptedVehicleType,
      finalFare: baseTripFare,
      totalCustomerPayable: totalCollectibleFare,
      isPoolOrder: isPoolClaim,
      isHubReassignedPool: false,
      reassignedPoolDriverIds: [],
      dispatchTier: data.dispatchTier ?? null,
      cancellationSource: null,
      cancellationReason: null,
      rejections: updatedRejections,
      pingDriverId: null,
      pingDriverIds: [],
      pingExpiresAt: null,
      tierExpiresAt: null,
      hasActiveBids: false,
      biddingCompleted: pendingBids.size > 0 ? true : (data.biddingCompleted ?? false),
      acceptedBidDriverId: pendingBids.docs.some((b) => b.id === driverId)
        ? driverId
        : (data.acceptedBidDriverId ?? null),
      // Secure Post-Acceptance Financial Release to Driver UI
      driverAcceptedFinancialsReleased: true,
      driverAcceptedAt: nowMs(),
      fareAmount: baseTripFare,
      proposedFare: baseTripFare,
      base_trip_fare: baseTripFare,
      baseTripFare: baseTripFare,
      baseFare: baseTripFare,
      broadcast_fare: baseTripFare,
      broadcastFare: baseTripFare,
      broadcastFareFormatted: `₦${baseTripFare.toLocaleString()}`,
      outstanding_debt: outstandingDebt,
      outstandingDebt: outstandingDebt,
      negativeWalletDebt: outstandingDebt,
      outstandingBalance: outstandingDebt,
      total_collectible_fare: totalCollectibleFare,
      totalCollectibleFare: totalCollectibleFare,
      totalFare: totalCollectibleFare,
      totalCollectibleFareFormatted: `₦${totalCollectibleFare.toLocaleString()}`,
      cashToCollect: finalCashToCollect,
      fareFormatted: `₦${totalCollectibleFare.toLocaleString()}`,
      paymentBreakdown: {
        ...(typeof data.paymentBreakdown === "object" ? data.paymentBreakdown : {}),
        acceptedVehicleType,
        finalFare: baseTripFare,
        totalCustomerPayable: totalCollectibleFare,
        base_trip_fare: baseTripFare,
        baseTripFare: baseTripFare,
        baseFare: baseTripFare,
        outstanding_debt: outstandingDebt,
        outstandingDebt: outstandingDebt,
        total_collectible_fare: totalCollectibleFare,
        totalCollectibleFare: totalCollectibleFare,
        totalFare: totalCollectibleFare,
        cashToCollect: finalCashToCollect,
        driverAcceptedFinancialsReleased: true,
      },
      statusHistory: admin.firestore.FieldValue.arrayUnion({
        from: status,
        to: "DRIVER_ACCEPTED",
        actor: driverId,
        role: "driver",
        timestamp: nowMs(),
      }),
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    });

    // 00:00 Local Midnight Grace Trigger (First Accepted Order):
    // Atomically stamp `firstOrderAcceptedAt` and `initialGraceExpiresAt`
    // (upcoming 00:00 local midnight in the driver's recorded IANA timezone)
    // when an `unverified_grace` driver accepts their very first order.
    if (txEligibility.shouldStartInitialGraceClock) {
      const gracePatch = buildFirstOrderGracePatch(
        claimer as Record<string, unknown>,
        txNow
      );
      tx.set(
        db().collection("drivers").doc(driverId),
        {
          ...gracePatch,
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );
    }

    // Authoritative active session state update for driver in the database
    tx.set(
      db().collection("driver_status").doc(driverId),
      {
        activeTripId: tripId,
        activeTripStatus: "DRIVER_ACCEPTED",
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      },
      { merge: true }
    );

    persistTripChangeLogInTx(tx, {
      tripId,
      from: status,
      to: "DRIVER_ACCEPTED",
      actor: driverId,
      role: "driver",
      timestamp: nowMs(),
    });
  });

  logTripTransition({
    tripId,
    from: "WAITING_FOR_ACCEPTANCE",
    to: "DRIVER_ACCEPTED",
    actor: driverId,
    role: "driver",
    timestamp: nowMs(),
  });

  return { ok: true };
});


/**
 * Driver declines a Stage 1 ping → streak breaks, then dispatch continues
 * sequentially to the next nearest Stage 1 driver or falls back directly
 * to the global Order Pool (Stage 3).
 */
export const declineTrip = guardedOnCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Drivers must sign in.");
  }
  const driverId = request.auth.uid;
  const tripId = String(request.data?.tripId ?? "");
  if (!tripId) throw new HttpsError("invalid-argument", "tripId is required.");

  // ── Security gates ────────────────────────────────────────────────────────
  await requireAccountActive(driverId, "driver");

  const tripRef = db().collection("trips").doc(tripId);
  const tuning = await getDispatchTuning();
  const rawAction = String(request.data?.action ?? request.data?.reason ?? "").toLowerCase();
  const isSkip = rawAction.includes("skip");
  const action = isSkip ? "skipped" : "rejected";
  const cancellationSource = isSkip ? "skipped_by_driver" : "rejected_by_driver";

  const rejectionEntry = {
    driverId,
    action,
    timestamp: nowMs(),
  };

  let shouldRedispatch = false;
  let fromStatus = "WAITING_FOR_ACCEPTANCE";

  await db().runTransaction(async (tx) => {
    const snap = await tx.get(tripRef);
    if (!snap.exists) {
      throw new HttpsError("not-found", "Trip not found.");
    }
    const data = snap.data()!;
    fromStatus = String(data.status ?? "");

    // Guard: only WAITING_FOR_ACCEPTANCE trips pinged to this driver can be declined
    if (fromStatus !== "WAITING_FOR_ACCEPTANCE") {
      return;
    }
    if (!isPingTarget(data, driverId)) {
      return;
    }

    // Never penalize a locked/unverified driver's acceptance rate or record
    // rejections when they cannot accept due to incomplete profile verification.
    const drvDocInTx = await tx.get(db().collection("drivers").doc(driverId));
    const isAcceptBlocked = drvDocInTx.exists
      ? !evaluateDriverOrderAcceptanceEligibility(
          (drvDocInTx.data() ?? {}) as Record<string, unknown>,
          nowMs()
        ).allowed
      : false;

    shouldRedispatch = true;
    tx.update(tripRef, {
      status: "SEARCHING_DRIVER",
      pingDriverId: null,
      pingDriverIds: [],
      pingExpiresAt: null,
      tierExpiresAt: null,
      attemptedDriverIds: admin.firestore.FieldValue.arrayUnion(driverId),
      ...(isAcceptBlocked
        ? {}
        : {
            cancellationSource,
            declineCount: admin.firestore.FieldValue.increment(1),
            rejections: admin.firestore.FieldValue.arrayUnion(rejectionEntry),
          }),
      statusHistory: admin.firestore.FieldValue.arrayUnion({
        from: fromStatus,
        to: "SEARCHING_DRIVER",
        actor: driverId,
        role: "driver",
        reason: isAcceptBlocked ? "accept_blocked_no_penalty" : action,
        timestamp: nowMs(),
      }),
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    });

    persistTripChangeLogInTx(tx, {
      tripId,
      from: fromStatus,
      to: "SEARCHING_DRIVER",
      actor: driverId,
      role: "driver",
      reason: action,
      timestamp: nowMs(),
    });
  });

  // Advance to next sequential driver (Step 2 / Step 3) or escalate to Public Order Pool (Step 4).
  if (shouldRedispatch) {
    const fresh = await tripRef.get();
    if (fresh.exists && fresh.data()!.status === "SEARCHING_DRIVER") {
      await advanceSequentialDispatch(tripRef, fresh.data()!, tuning);
    }
  }
  return { ok: true };
});


/** Driver GPS heartbeat → powers the customer's live OSM driver marker.
 *
 * Mock Location Guard: heartbeats flagged `isMocked` (GPS spoofing) are
 * rejected so a spoofed fix can never move the live marker, feed
 * proximity triggers, or poison nearest-driver ranking. */
// updateDriverLocation is called every 3–10 s as a live GPS heartbeat from
// the driver's device. App Check is intentionally bypassed here (same as
// hubAdminOnCall) because:
//   1. High-frequency heartbeats on release builds fail App Check without
//      Play Integrity registration, breaking live location for all drivers.
//   2. Security relies on Firebase Auth (request.auth.uid == assigned driver)
//      + server-side ownership check below — no unauthenticated path exists.
//   3. Mock location is independently blocked by the isMocked guard.
export const updateDriverLocation = onCall({ enforceAppCheck: false }, async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Drivers must sign in.");
  }
  const { tripId, lat, lng, isMocked, heading } = request.data ?? {};
  if (!tripId || !isCoord(lat, lng)) {
    throw new HttpsError("invalid-argument", "tripId + valid {lat, lng} required.");
  }
  if (isMocked === true) {
    throw new HttpsError(
      "failed-precondition",
      "Mock location detected. Disable mock locations to continue this trip."
    );
  }
  const ref = db().collection("trips").doc(String(tripId));
  const snap = await ref.get();
  if (!snap.exists) throw new HttpsError("not-found", "Trip not found.");
  const data = snap.data()!;
  const assigned: string | undefined = data.driver?.driverId;
  if (assigned !== request.auth.uid) {
    throw new HttpsError("permission-denied", "Not your trip.");
  }
  if (!LIVE_STATUSES.includes(data.status)) {
    throw new HttpsError("failed-precondition", "Trip is no longer live.");
  }

  // GPS Spoofing / Impossible-Jump & Stale-Timestamp Sanity Guard
  const currentTimeMs = nowMs();
  const rawFixTs = Number((request.data as Record<string, unknown>)?.timestamp ?? 0);
  if (Number.isFinite(rawFixTs) && rawFixTs > 0 && currentTimeMs - rawFixTs > 120_000) {
    // Ignore stale GPS fixes older than 2 minutes without crashing the client
    return { ok: true, ignored: "stale_timestamp" };
  }
  const prevLoc =
    data.driverLocation && typeof data.driverLocation === "object"
      ? (data.driverLocation as Record<string, unknown>)
      : null;
  if (prevLoc && typeof prevLoc.lat === "number" && typeof prevLoc.lng === "number") {
    const prevUpdatedMs = Number(prevLoc.updatedAt ?? 0);
    const dtSec = prevUpdatedMs > 0 ? Math.max(1, (currentTimeMs - prevUpdatedMs) / 1000) : 0;
    if (dtSec > 0 && dtSec < 300) {
      const jumpKm = haversineKm(prevLoc.lat, prevLoc.lng, lat, lng);
      const speedKmh = (jumpKm / dtSec) * 3600;
      // Reject physically impossible teleports (> 5 km jump at > 260 km/h implied speed)
      if (jumpKm > 5.0 && speedKmh > 260) {
        console.warn(
          `[updateDriverLocation] Impossible GPS jump rejected for driver=${request.auth.uid} trip=${tripId}: ${jumpKm.toFixed(2)}km in ${dtSec.toFixed(1)}s (${speedKmh.toFixed(0)} km/h)`
        );
        return { ok: true, ignored: "impossible_jump" };
      }
    }
  }

  const locationPayload: Record<string, unknown> = { lat, lng, updatedAt: currentTimeMs };
  if (typeof heading === "number" && heading >= 0) locationPayload.heading = heading;

  // Primary write: trip document (customer's live-trip screen reads this via snapshots()).
  await ref.update({
    driverLocation: locationPayload,
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
  });
  // Mirror onto driver_status so the customer's _initAssignedDriverListener
  // (driver_status/{driverId} stream) also receives fresh coordinates.
  try {
    await db().collection("driver_status").doc(request.auth.uid).set(
      {
        lastFix: { latitude: lat, longitude: lng, heading: heading ?? 0, updatedAt: nowMs() },
        activeTripId: String(tripId),
        lastSeen: admin.firestore.FieldValue.serverTimestamp(),
      },
      { merge: true }
    );
  } catch {
    // Non-fatal.
  }
  // Mirror the fix onto the driver doc so Tier 1 nearest-driver ranking
  // uses a fresh position (best-effort; trip tracking stays authoritative).
  try {
    await db().collection("drivers").doc(request.auth.uid).set(
      {
        lastLocation: { lat, lng, updatedAt: nowMs() },
        lastSeen: admin.firestore.FieldValue.serverTimestamp(),
      },
      { merge: true }
    );
  } catch {
    // Non-fatal — ranking falls back to the last goOnline fix.
  }
  return { ok: true };
});


const DRIVER_TRANSITIONS: Record<string, string[]> = {
  DRIVER_ACCEPTED: ["DRIVER_ARRIVING", "DRIVER_ARRIVED"],
  DRIVER_ARRIVING: ["DRIVER_ARRIVED"],
  DRIVER_ARRIVED: ["IN_PROGRESS"],
  IN_PROGRESS: ["COMPLETED", "pending_customer_approval"],
  pending_customer_approval: ["COMPLETED", "IN_PROGRESS"],
};

/** Driver advances arrival/progress/completion along the allowed chain. */
export const advanceTripStatus = guardedOnCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Drivers must sign in.");
  }
  // ── Security gates ────────────────────────────────────────────────────────
  await requireAccountActive(request.auth.uid, "driver");
  const { tripId, status, expectedStatus } = request.data ?? {};
  if (!tripId || typeof status !== "string") {
    throw new HttpsError("invalid-argument", "tripId + status required.");
  }
  const ref = db().collection("trips").doc(String(tripId));
  let alreadyInStatus = false;
  let fromStatus = "";
  let snapAfterData: admin.firestore.DocumentData | null = null;
  const dropoffRadiusMeters = await getDropoffRadiusMeters();

  await db().runTransaction(async (tx) => {
    const snap = await tx.get(ref);
    if (!snap.exists) throw new HttpsError("not-found", "Trip not found.");
    const data = snap.data()!;
    const driverId = String(data.driver?.driverId ?? data.driverId ?? "");
    if (driverId !== request.auth!.uid) {
      throw new HttpsError("permission-denied", "Not your trip.");
    }
    const currentStatus = String(data.status);
    fromStatus = currentStatus;

    // Stale write rejection: if client passed expectedStatus, verify it matches current
    if (expectedStatus && typeof expectedStatus === "string" && currentStatus !== expectedStatus) {
      throw new HttpsError(
        "failed-precondition",
        `STALE_WRITE: Trip status is ${currentStatus}, expected ${expectedStatus}.`
      );
    }

    // Terminal/settlement guard: cannot advance an already completed or settled trip
    if (data.settlement?.settled === true && status !== "COMPLETED") {
      throw new HttpsError(
        "failed-precondition",
        "This trip has already been completed and settled."
      );
    }

    if (currentStatus === String(status)) {
      alreadyInStatus = true;
      snapAfterData = data;
      return;
    }
    const allowed = DRIVER_TRANSITIONS[currentStatus] ?? [];
    if (!allowed.includes(String(status))) {
      throw new HttpsError(
        "failed-precondition",
        `Cannot move from ${currentStatus} to ${status}.`
      );
    }

    // ── Delivery PIN Enforcement (0% User Trust) ────────────────────────────
    if (
      status === "COMPLETED" &&
      data.deliveryPinRequired === true &&
      data.deliveryPinVerified !== true &&
      data.dropoffApprovalStatus !== "APPROVED"
    ) {
      throw new HttpsError(
        "failed-precondition",
        "DELIVERY_PIN_REQUIRED: Verify the 4-digit recipient delivery PIN before completing this delivery."
      );
    }

    // ── Drop-off Geofencing Check ───────────────────────────────────────────
    // Valid delivery PIN verification acts as physical recipient authorization and bypasses distance check.
    const isPinBypassed = data.deliveryPinVerified === true;
    if (status === "COMPLETED" && data.dropoffApprovalStatus !== "APPROVED" && !isPinBypassed) {
      const dropoffLat = Number(data.dropoff?.lat ?? data.dropoffLocation?.latitude ?? data.dropoffLat ?? 0);
      const dropoffLng = Number(data.dropoff?.lng ?? data.dropoffLocation?.longitude ?? data.dropoffLng ?? 0);
      if (dropoffLat !== 0 && dropoffLng !== 0) {
        // Prefer server-recorded driver telemetry over untrusted request parameters
        const driverLat = Number(
          data.driverLocation?.lat ??
          data.driverLocation?.latitude ??
          request.data?.driverLat ??
          0
        );
        const driverLng = Number(
          data.driverLocation?.lng ??
          data.driverLocation?.longitude ??
          request.data?.driverLng ??
          0
        );
        if (driverLat !== 0 && driverLng !== 0) {
          const distM = Math.round(haversineKm(driverLat, driverLng, dropoffLat, dropoffLng) * 1000);
          if (distM > dropoffRadiusMeters) {
            throw new HttpsError(
              "failed-precondition",
              `OUT_OF_RANGE: Driver is outside drop-off location (${distM}m away, max allowed is ${dropoffRadiusMeters}m). Customer confirmation required.`
            );
          }
        }
      }
    }
    const update: Record<string, unknown> = {
      status,
      statusHistory: admin.firestore.FieldValue.arrayUnion({
        from: currentStatus,
        to: status,
        actor: driverId,
        role: "driver",
        timestamp: nowMs(),
      }),
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    };
    // Record the timestamp when driver taps "Arrived" for no-show timer tracking
    if (status === "DRIVER_ARRIVED") {
      update["arrivedAt"] = admin.firestore.FieldValue.serverTimestamp();
    } else if (status === "IN_PROGRESS") {
      if (!data.startedAt) {
        update["startedAt"] = admin.firestore.FieldValue.serverTimestamp();
      }
      if (!data.tripStartedAt) {
        update["tripStartedAt"] = admin.firestore.FieldValue.serverTimestamp();
      }
      if (data.paidViaCard || data.paymentStatus === "paid" || data.paymentMethod === "online") {
        update["chargeStatus"] = "captured";
      }
    } else if (status === "pending_customer_approval") {
      const dropoffLat = Number(data.dropoff?.lat ?? data.dropoffLocation?.latitude ?? data.dropoffLat ?? 0);
      const dropoffLng = Number(data.dropoff?.lng ?? data.dropoffLocation?.longitude ?? data.dropoffLng ?? 0);
      const dLat = Number(
        request.data?.driverLat ??
        request.data?.lat ??
        request.data?.latitude ??
        data.driverLocation?.lat ??
        0
      );
      const dLng = Number(
        request.data?.driverLng ??
        request.data?.lng ??
        request.data?.longitude ??
        data.driverLocation?.lng ??
        0
      );
      let distanceM = 0;
      if (dropoffLat !== 0 && dropoffLng !== 0 && dLat !== 0 && dLng !== 0) {
        distanceM = Math.round(haversineKm(dLat, dLng, dropoffLat, dropoffLng) * 1000);
      }
      const reason = String(request.data?.reason ?? "Driver dropped off at customer's new location").trim();
      update["dropoffApprovalStatus"] = "PENDING";
      update["dropoffApprovalRequestedAt"] = admin.firestore.FieldValue.serverTimestamp();
      update["dropoffApprovalDriverLocation"] = { lat: dLat, lng: dLng };
      update["dropoffApprovalDistanceMeters"] = distanceM;
      update["dropoffApprovalReason"] = reason;
    }
    // Keep driver_status/{driverId}.activeTripStatus & activeTripId synchronized
    // throughout DRIVER_ARRIVING / DRIVER_ARRIVED / IN_PROGRESS, and clear them
    // immediately on COMPLETED so the driver is free for their next trip.
    if (driverId) {
      const driverStatusRef = db().collection("driver_status").doc(driverId);
      tx.set(
        driverStatusRef,
        {
          activeTripId: status === "COMPLETED" ? null : String(tripId),
          activeTripStatus: status === "COMPLETED" ? null : String(status),
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );
    }
    if (status === "COMPLETED") {
      update["completedAt"] = admin.firestore.FieldValue.serverTimestamp();
      update["cancellationSource"] = null;
      update["cancellationReason"] = null;
      const rejectionsList = Array.isArray(data.rejections) ? data.rejections : [];
      if (rejectionsList.some((r: any) => r?.driverId === driverId && !r?.superseded)) {
        update["rejections"] = rejectionsList.map((r: any) =>
          r && r.driverId === driverId ? { ...r, superseded: true, supersededAt: nowMs() } : r
        );
      }
    }
    if (request.data?.recordDropoffArrival === true && !data.dropoffArrivedAt) {
      update["dropoffArrivedAt"] = admin.firestore.FieldValue.serverTimestamp();
    }
    tx.update(ref, update);
    snapAfterData = { ...data, ...update };

    persistTripChangeLogInTx(tx, {
      tripId: String(tripId),
      from: currentStatus,
      to: status,
      actor: driverId,
      role: "driver",
      timestamp: nowMs(),
    });
  });

  if (alreadyInStatus) {
    return { ok: true, alreadyInStatus: true };
  }

  // Non-fatally self-heal missing participant photos on active trips so
  // both Driver and Customer screens/maps immediately receive real avatars.
  const afterData = snapAfterData as Record<string, any> | null;
  if (afterData) {
    const existingCustPhoto = String(afterData.customerPhotoUrl ?? "").trim();
    const existingDriverPhoto = extractPhotoUrlFromRecord(
      (afterData.driver as Record<string, unknown> | undefined) ?? null
    );
    const activeCustomerId = String(afterData.customerId ?? "").trim();
    const activeDriverId = String(
      afterData.driverId ?? request.auth?.uid ?? ""
    ).trim();
    if ((!existingCustPhoto && activeCustomerId) || (!existingDriverPhoto && activeDriverId)) {
      Promise.all([
        !existingCustPhoto && activeCustomerId
          ? resolveAndSyncUserPhotoUrl(
              activeCustomerId,
              null,
              String(afterData.customerName ?? "")
            )
          : Promise.resolve(""),
        !existingDriverPhoto && activeDriverId
          ? resolveAndSyncUserPhotoUrl(
              activeDriverId,
              null,
              String(afterData.driverName ?? "")
            )
          : Promise.resolve(""),
      ])
        .then(([custUrl, drvUrl]) => {
          const patch: Record<string, unknown> = {};
          if (custUrl) patch.customerPhotoUrl = custUrl;
          if (drvUrl) {
            patch.driverPhotoUrl = drvUrl;
            patch["driver.photoUrl"] = drvUrl;
          }
          if (Object.keys(patch).length > 0) {
            return ref.update(patch);
          }
          return undefined;
        })
        .catch(() => {});
    }
  }

  logTripTransition({
    tripId: String(tripId),
    from: fromStatus || "UNKNOWN",
    to: String(status),
    actor: String(request.auth!.uid),
    role: "driver",
    timestamp: nowMs(),
  });

  // Synchronous trip completion settlement: immediately post commission debit,
  // update wallet balance and trip settlement metadata with zero delay.
  if (status === "COMPLETED" && snapAfterData) {
    try {
      await handleTripCompletion(String(tripId), snapAfterData);
    } catch (e) {
      console.warn(`advanceTripStatus[${tripId}]: synchronous settlement warning: ${e}`);
    }
  } else if (status === "DRIVER_ARRIVED" && snapAfterData) {
    const tripObj = snapAfterData as Record<string, any>;
    const customerId = String(tripObj.customerId ?? "");
    const driverName = String(tripObj.driver?.fullName ?? "Your driver");
    await notifyCustomer(
      customerId,
      String(tripId),
      "Driver arrived",
      `${driverName} has arrived at the pickup point.`,
      "driver_arrived"
    );
  } else if (status === "IN_PROGRESS" && snapAfterData) {
    const liveTrip = snapAfterData as Record<string, any>;
    const paymentMethod = String(liveTrip["paymentMethod"] ?? "cash").toLowerCase();
    const customerId = String(liveTrip["customerId"] ?? "");
    const driverId = String(
      liveTrip["driver"]?.["driverId"] ?? liveTrip["driverId"] ?? request.auth!.uid
    );
    const cashToCollect = Number(liveTrip["cashToCollect"] ?? 0);

    if (
      (paymentMethod === "card" || paymentMethod === "paystack" || paymentMethod === "wallet") &&
      cashToCollect > 0 &&
      !liveTrip["paidViaCard"]
    ) {
      try {
        const chargeResult = await chargePaystackCardAuthorization({
          uid: customerId,
          tripId: String(tripId),
          amountNaira: cashToCollect,
        });

        if (chargeResult.success) {
          await db().collection("trips").doc(String(tripId)).update({
            paymentMethod: "online",
            cashToCollect: 0,
            paidViaCard: true,
            paymentStatus: "paid",
            paystackReference: chargeResult.reference,
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          });

          await notifyDriver(
            driverId,
            String(tripId),
            "Card Payment Successful",
            `Card payment of ₦${cashToCollect.toLocaleString()} was processed successfully. DO NOT collect cash from customer.`,
            "card_payment_success"
          );
        } else {
          await db().collection("trips").doc(String(tripId)).update({
            paymentMethod: "cash",
            paymentStatus: "cash_fallback",
            cardPaymentFailed: true,
            cardPaymentFailureReason: chargeResult.failureReason ?? "Card charge failed",
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          });

          await notifyDriver(
            driverId,
            String(tripId),
            "Card Payment Failed - Collect Cash",
            `Card payment failed (${chargeResult.failureReason ?? "failed"}). Collect full cash amount (₦${cashToCollect.toLocaleString()}) from customer upon trip completion.`,
            "card_payment_failed"
          );
        }
      } catch (e) {
        console.warn(`advanceTripStatus[${tripId}]: automated card charge error: ${e}`);
        await db().collection("trips").doc(String(tripId)).update({
          paymentMethod: "cash",
          paymentStatus: "cash_fallback",
          cardPaymentFailed: true,
          cardPaymentFailureReason: String(e),
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        });

        await notifyDriver(
          driverId,
          String(tripId),
          "Card Payment Failed - Collect Cash",
          `Card payment failed. Collect full cash amount (₦${cashToCollect.toLocaleString()}) from customer upon trip completion.`,
          "card_payment_failed"
        );
      }
    }
  } else if (status === "pending_customer_approval" && snapAfterData) {
    const tripObj = snapAfterData as Record<string, any>;
    const customerId = String(tripObj.customerId ?? tripObj.userId ?? "");
    const distanceM = Number(tripObj.dropoffApprovalDistanceMeters ?? 0);
    const distStr = distanceM >= 1000 ? `${(distanceM / 1000).toFixed(1)}km` : `${distanceM}m`;
    if (customerId) {
      await notifyCustomer(
        customerId,
        String(tripId),
        "Drop-off Confirmation Required",
        "Confirm driver has dropped off your item at your new location?",
        "dropoff_approval_request",
        {
          tripId: String(tripId),
          type: "dropoff_approval_request",
          distanceMeters: String(distanceM),
          distanceText: distStr,
          click_action: "FLUTTER_NOTIFICATION_CLICK",
        }
      );
    }
    try {
      await db().collection("driver_status").doc(request.auth!.uid).set(
        {
          activeTripId: String(tripId),
          activeTripStatus: "pending_customer_approval",
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );
    } catch (err) {
      console.warn(`advanceTripStatus: driver_status update failed: ${err}`);
    }
  }
  return { ok: true };
});


// ── Customer actions ───────────────────────────────────────────────────────

/** Release active trip wallet escrow hold back to customer's available balance upon cancellation */
export async function releaseTripEscrow(
  tripId: string,
  tripData: Record<string, any>,
  passedTx?: admin.firestore.Transaction
): Promise<void> {
  const walletCoverage = Number(
    tripData["walletCoverageAmount"] ??
    tripData["paymentBreakdown"]?.["walletCoverageAmount"] ??
    0
  );
  if (walletCoverage <= 0 || tripData["escrowRefundedAt"] || tripData["escrowLocked"] === false) {
    return;
  }

  const customerId = String(tripData["customerId"] ?? "");
  if (!customerId) return;

  const coverageKobo = nairaToKobo(walletCoverage);
  const custWalletRef = db().collection("wallets").doc(customerId);
  const refundTxRef = custWalletRef.collection("transactions").doc(`${tripId}_escrow_refund`);
  const tripRef = db().collection("trips").doc(tripId);

  const applyRefund = (tx: admin.firestore.Transaction, currentEscrow?: number) => {
    const newEscrow = currentEscrow != null ? Math.max(0, currentEscrow - walletCoverage) : undefined;
    tx.set(
      custWalletRef,
      {
        ...(newEscrow != null
          ? { escrowBalance: newEscrow }
          : { escrowBalance: admin.firestore.FieldValue.increment(-walletCoverage) }),
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      },
      { merge: true }
    );

    const custSeqId = (tripData["customerSequentialId"] ?? tripData["sequentialId"] ?? null) as string | null;

    tx.set(refundTxRef, {
      type: "trip_escrow_refund",
      role: "customer",
      sequentialId: custSeqId,
      userId: custSeqId || customerId,
      uid: customerId,
      amountNaira: walletCoverage,
      amountKobo: coverageKobo,
      amount: coverageKobo,
      tripId,
      currency: "NGN",
      note: `Escrow hold released for cancelled trip ${tripId}`,
      createdAt: admin.firestore.FieldValue.serverTimestamp(),
    });

    tx.update(tripRef, {
      escrowLocked: false,
      escrowRefundedAt: admin.firestore.FieldValue.serverTimestamp(),
      "paymentBreakdown.escrowLocked": false,
      "paymentBreakdown.escrowRefunded": true,
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    });

    logFinancialMutation({
      tripId,
      type: "trip_escrow_refund",
      accountId: customerId,
      amountNaira: walletCoverage,
      amountKobo: coverageKobo,
      currency: "NGN",
      note: `Escrow hold released for cancelled trip ${tripId}`,
      timestamp: Date.now(),
      stage: "cancellation",
    });
  };

  if (passedTx) {
    applyRefund(passedTx);
  } else {
    await db().runTransaction(async (tx) => {
      const snap = await tx.get(tripRef);
      if (!snap.exists) return;
      const t = snap.data()!;
      if (t["escrowRefundedAt"] || t["escrowLocked"] === false) return;
      const wSnap = await tx.get(custWalletRef);
      const currentEscrow = wSnap.exists ? Number(wSnap.data()?.escrowBalance ?? walletCoverage) : walletCoverage;
      applyRefund(tx, currentEscrow);
    });
  }
}

/** Customer or driver cancels a live trip — sets cancellationSource for streak logic. */
export const cancelTrip = guardedOnCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "You must sign in.");
  }
  // ── Security gates ────────────────────────────────────────────────────────
  // Cancelation can have financial consequences (waiting-fee settlement),
  // so App Check (enforced at guardedOnCall wrapper level) + suspension gate apply.
  await requireAccountActive(request.auth.uid);
  const tripId = String(request.data?.tripId ?? "");
  if (!tripId) throw new HttpsError("invalid-argument", "tripId is required.");
  const ref = db().collection("trips").doc(tripId);
  const snap = await ref.get();
  if (!snap.exists) throw new HttpsError("not-found", "Trip not found.");
  const data = snap.data()!;

  const callerId = request.auth.uid;
  const isCustomer = data.customerId === callerId;
  const isDriver = data.driver?.driverId === callerId || data.driverId === callerId;

  if (!isCustomer && !isDriver) {
    throw new HttpsError("permission-denied", "Not your trip.");
  }
  const tuning = await getDispatchTuning();

  // ── In-Progress Cancellation Lock ──────────────────────────────────────────
  // Per platform policy: Once a trip is started (IN_PROGRESS or pending approval),
  // cancellation is strictly locked for both customer and driver to prevent
  // fare avoidance, mid-trip ride abandonment, or unfair cancellation.
  // Users must contact support if they need emergency cancellation.
  const cancelLockEnabled = tuning.enableCancellationLock !== false;
  if (cancelLockEnabled && (data.status === "IN_PROGRESS" || data.status === "pending_customer_approval")) {
    throw new HttpsError(
      "failed-precondition",
      "This trip is currently in progress and cannot be cancelled. Please contact customer support if you need assistance."
    );
  }

  const CANCELLABLE_STATUSES = new Set<string>([
    "pending_payment",
    "PENDING_PAYMENT",
    "SEARCHING_DRIVER",
    "WAITING_FOR_ACCEPTANCE",
    "MARKETPLACE_OPEN",
    "MARKETPLACE_LIST",
    "DRIVER_ACCEPTED",
    "DRIVER_ARRIVING",
    "DRIVER_ARRIVED",
    "returned_to_customer",
    "expired",
    "needs_customer_action",
  ]);

  if (!CANCELLABLE_STATUSES.has(data.status)) {
    if (
      data.status === "CANCELLED" ||
      data.status === "CANCELLED_BY_CUSTOMER" ||
      data.status === "CANCELLED_BY_DRIVER" ||
      data.status === "CANCELLED_WAITING_CASH_SETTLEMENT"
    ) {
      return { ok: true, alreadyCancelled: true };
    }
    throw new HttpsError("failed-precondition", "Trip is already closed.");
  }

  // ── Cancellation reason (audited, allow-listed) ──────────────────────
  // Unknown/absent codes land as `other` — the audit stays complete while
  // a hostile client can never inject a free-form value into the trail.
  const rawReason = String(request.data?.reason ?? "other").trim();
  const reason = CANCEL_REASONS.has(rawReason) ? rawReason : "other";
  const role = isCustomer ? "customer" : "driver";

  // ── Spam-cancel rate limit (10/hour per account, no index needed) ────
  // A per-user `cancelStats {count, windowStartMs}` counter lives on the
  // user doc and is bumped transactionally, so two racing cancels cannot
  // both slip under the cap. The window is fixed (not sliding): exceeding
  // it rejects with `resource-exhausted` and a user-safe message.
  const CANCEL_WINDOW_MS = 60 * 60 * 1000;
  const CANCEL_MAX_PER_HOUR = 10;
  const userRef = db().collection("users").doc(callerId);
  await db().runTransaction(async (tx) => {
    const userSnap = await tx.get(userRef);
    const stats = (userSnap.data()?.cancelStats ?? {}) as {
      count?: unknown; windowStartMs?: unknown;
    };
    const now = nowMs();
    let count = typeof stats.count === "number" ? stats.count : 0;
    let windowStart = typeof stats.windowStartMs === "number"
      ? stats.windowStartMs
      : 0;
    if (!windowStart || now - windowStart >= CANCEL_WINDOW_MS) {
      count = 0;
      windowStart = now;
    }
    if (count >= CANCEL_MAX_PER_HOUR) {
      throw new HttpsError(
        "resource-exhausted",
        "Too many cancellations in the last hour. Please wait before cancelling again."
      );
    }
    tx.set(
      userRef,
      { cancelStats: { count: count + 1, windowStartMs: windowStart } },
      { merge: true }
    );
  });

  // ── Immutable audit row (server-only writes via rules) ───────────────
  // Timestamp, actor, role, reason, trip id, and the status at cancel time.
  // Best-effort ordering after the rate-limit gate: a failed audit write
  // must never block a legitimate cancellation, so it never throws.
  try {
    await db().collection("cancellation_audits").add({
      tripId,
      userId: callerId,
      role,
      reason,
      statusAtCancel: String(data.status ?? ""),
      createdAt: admin.firestore.FieldValue.serverTimestamp(),
    });
  } catch (e) {
    console.warn(`cancelTrip: audit write failed for ${tripId}: ${e}`);
  }

  // Customer cancellation with paid waiting fee & trusted customer / cash settlement logic
  if (isCustomer) {
    let paidWaitingFee = 0;
    const isArrivedOrProgress = data.status === "DRIVER_ARRIVED" || data.status === "IN_PROGRESS";
    const arrivedAtMs = (data.status === "IN_PROGRESS" && data.dropoffArrivedAt?.toMillis?.())
      ? data.dropoffArrivedAt.toMillis()
      : (data.arrivedAt?.toMillis?.() ?? 0);
    const enableWaitingBilling = data.enableWaitingTimeBilling !== false && tuning.enableWaitingTimeBilling !== false;
    const freeWaitMinutes = typeof tuning.freeWaitingMinutes === "number" ? tuning.freeWaitingMinutes : 10;
    const waitRatePerMin = typeof tuning.waitingRatePerMinute === "number" ? tuning.waitingRatePerMinute : (Number(data.timeRatePerMinute ?? 20));

    if (isArrivedOrProgress && arrivedAtMs > 0 && enableWaitingBilling) {
      const elapsedMs = nowMs() - arrivedAtMs;
      const freeWaitMs = freeWaitMinutes * 60 * 1000;
      if (elapsedMs > freeWaitMs) {
        const paidWaitMins = Math.ceil((elapsedMs - freeWaitMs) / (60 * 1000));
        paidWaitingFee = Math.max(0, paidWaitMins * waitRatePerMin);
      }
    }

    const useCashSettlement = request.data?.useCashSettlement === true;

    const result = await handleTripCancellationSettlement({
      tripId,
      cancelledBy: "customer",
      actorId: callerId,
      role: "customer",
      reason,
      paidWaitingFee,
      useCashSettlement,
    });

    if (result.cashSettlementPending) {
      const assignedDriverId = String(data.driver?.driverId ?? data.driverId ?? "");
      if (assignedDriverId) {
        await notifyCustomer(
          assignedDriverId,
          tripId,
          "Cash Settlement Requested",
          `Customer cancelled during paid waiting. Collect ₦${paidWaitingFee} cash from customer and tap "Accept Cash & Cancel".`,
          "cash_settlement_requested",
          {},
          `driver_${assignedDriverId}`
        );
      }
      return { ok: true, cancelledBy: "customer", cashSettlement: true, fee: paidWaitingFee };
    }

    // Immediate cancellation propagation to assigned driver & broadcast pools
    const assignedDriverId = String(data.driver?.driverId ?? data.driverId ?? "");
    if (assignedDriverId) {
      await notifyDriver(
        assignedDriverId,
        tripId,
        "Trip Cancelled",
        "Customer has cancelled this order.",
        "trip_cancelled",
        {
          tripId,
          cancellationSource: "customer",
          reason,
          status: "CANCELLED",
        }
      );
    }

    // Instant offer cancellation propagation to all pinged drivers (Stage 1 & Stage 2)
    const pingDrivers: string[] = [];
    if (data.pingDriverId) pingDrivers.push(String(data.pingDriverId));
    if (Array.isArray(data.pingDriverIds)) {
      for (const pId of data.pingDriverIds) {
        if (pId && !pingDrivers.includes(String(pId))) pingDrivers.push(String(pId));
      }
    }
    for (const pId of pingDrivers) {
      if (pId !== assignedDriverId) {
        await notifyDriver(
          pId,
          tripId,
          "Order Cancelled",
          "Customer cancelled the trip request.",
          "offer_cancelled",
          { tripId, status: "CANCELLED" }
        );
      }
    }

    return { ok: true, cancelledBy: "customer", paidWaitingFee: result.paidWaitingFee };
  }

  // Driver cancellation logic
  let cancellationSource = "unknown";
  if (data.status === "DRIVER_ARRIVED") {
    const arrivedAt = data.arrivedAt?.toMillis?.() ?? 0;
    const waitedMs = nowMs() - arrivedAt;
    const noShowWaitMs = (data["noShowWaitMinutes"] ?? 10) * 60 * 1000;
    cancellationSource =
      waitedMs >= noShowWaitMs ? "driver_no_show" : "driver_before_arrival";
  } else {
    cancellationSource = "driver_before_arrival";
  }

  // Driver Reassignment Loop (Up to 3 Times)
  // Per spec: If a driver cancels a ride after accepting (even if arrived or picked up),
  // it must NOT cancel the order for the customer — server holds and re-assigns.
  const isDriverActiveStatus = [
    "DRIVER_ACCEPTED",
    "DRIVER_ARRIVING",
    "DRIVER_ARRIVED",
    "IN_PROGRESS",
  ].includes(String(data.status));

  if (isDriverActiveStatus) {
    const currentCount = Number(data.reassignmentCount ?? 0);
    const nextCount = currentCount + 1;
    const history = Array.isArray(data.reassignmentHistory)
      ? [...data.reassignmentHistory, { driverId: callerId, cancelledAt: nowMs(), reason }]
      : [{ driverId: callerId, cancelledAt: nowMs(), reason }];

    // Clear stale bid docs from the cancelled assignment. A leftover
    // `bids/{driverId}` with status "accepted" made the driver app treat the
    // re-opened pool order as already accepted and auto-dismiss the bidding
    // sheet, so the cancelling driver could never re-pick it. Deleting lets
    // any driver (including the one who cancelled) bid or accept afresh.
    try {
      const staleBids = await ref
        .collection("bids")
        .where("status", "in", ["accepted", "pending"])
        .get();
      if (!staleBids.empty) {
        const bidBatch = db().batch();
        for (const b of staleBids.docs) bidBatch.delete(b.ref);
        await bidBatch.commit();
      }
    } catch (e) {
      console.warn(`cancelTrip: stale bid cleanup failed for ${tripId}: ${e}`);
    }

    // Clear the cancelling driver's activeTripId so they are immediately free
    // to accept another order (or re-pick this order from the pool).
    try {
      await db()
        .collection("driver_status")
        .doc(callerId)
        .set(
          {
            activeTripId: null,
            activeTripStatus: null,
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          },
          { merge: true }
        );
    } catch (e) {
      console.warn(`cancelTrip: driver_status clear failed for ${callerId}: ${e}`);
    }

    // Reset every assignment-scoped field so the re-opened trip behaves
    // exactly like a fresh open order for the same or a new driver.
    const assignmentReset: Record<string, unknown> = {
      driver: null,
      driverLocation: null,
      driverId: null,
      driverName: null,
      driverPhone: null,
      driverPhotoUrl: null,
      driverSequentialId: null,
      vehiclePlate: null,
      arrivedAt: null,
      startedAt: null,
      tripStartedAt: null,
      driverAcceptedAt: null,
      driverAcceptedFinancialsReleased: false,
      acceptedBidDriverId: null,
      hasActiveBids: false,
      biddingCompleted: false,
      dropoffApprovalStatus: null,
      dropoffArrivedAt: null,
    };

    if (nextCount <= 3) {
      // Auto-reassign to next nearest driver — DO NOT cancel for the customer!
      await ref.update({
        ...assignmentReset,
        reassignmentCount: nextCount,
        reassignmentHistory: history,
        attemptedDriverIds: admin.firestore.FieldValue.arrayUnion(callerId),
        status: "SEARCHING_DRIVER",
        cancellationSource: "driver_cancelled_reassigning",
        cancellationReason: reason,
        statusMessage: `Driver had to cancel. Finding you another nearby driver (Attempt ${nextCount} of 3)...`,
        statusHistory: admin.firestore.FieldValue.arrayUnion({
          from: String(data.status ?? ""),
          to: "SEARCHING_DRIVER",
          actor: callerId,
          role: "driver",
          reason,
          attempt: nextCount,
          timestamp: nowMs(),
        }),
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      });

      logTripTransition({
        tripId,
        from: String(data.status ?? ""),
        to: "SEARCHING_DRIVER",
        actor: callerId,
        role: "driver",
        reason: `driver_cancelled_reassigning_attempt_${nextCount}`,
        timestamp: nowMs(),
      });

      // Chain next nearest dispatch
      const freshSnap = await ref.get();
      if (freshSnap.exists) {
        await advanceSequentialDispatch(
          ref,
          freshSnap.data()!,
          await getDispatchTuning()
        );
      }
      return { ok: true, reassigned: true, attempt: nextCount };
    } else {
      // Reached 3 cancellations: revert to needs_customer_action so customer gets prompt modal
      await ref.update({
        status: "needs_customer_action",
        reassignmentCount: nextCount,
        reassignmentHistory: history,
        attemptedDriverIds: admin.firestore.FieldValue.arrayUnion(callerId),
        ...assignmentReset,
        pingDriverId: null,
        pingDriverIds: [],
        pingExpiresAt: null,
        tierExpiresAt: null,
        cancellationSource: "driver_cancelled_max_reached",
        cancellationReason: reason,
        statusMessage:
          "All drivers are busy right now. Keep searching or wait?",
        statusHistory: admin.firestore.FieldValue.arrayUnion({
          from: String(data.status ?? ""),
          to: "needs_customer_action",
          actor: callerId,
          role: "driver",
          reason: "max_reassignments_reached",
          attempt: nextCount,
          timestamp: nowMs(),
        }),
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      });

      logTripTransition({
        tripId,
        from: String(data.status ?? ""),
        to: "needs_customer_action",
        actor: callerId,
        role: "driver",
        reason: "driver_cancelled_max_reached",
        timestamp: nowMs(),
      });

      // Notify customer
      try {
        await db()
          .collection("users")
          .doc(data.customerId)
          .collection("notifications")
          .add({
            title: "All drivers are currently busy",
            body: "Do you still want to order? All drivers are busy right now. Keep searching or wait?",
            tripId,
            type: "trip_needs_customer_action",
            createdAt: admin.firestore.FieldValue.serverTimestamp(),
          });
      } catch {
        /* best-effort */
      }

      return { ok: true, needsCustomerAction: true };
    }
  }

  // Fallback cancellation (e.g. driver no-show after waiting)
  await handleTripCancellationSettlement({
    tripId,
    cancelledBy: "driver",
    actorId: callerId,
    role: "driver",
    reason: cancellationSource,
  });

  return { ok: true, cancelledBy: "driver" };
});

/**
 * Customer switches a pending online payment booking to Cash,
 * transitioning the trip to SEARCHING_DRIVER and initiating driver broadcast.
 */
export const switchTripToCash = guardedOnCall<{ tripId: string }>(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "You must sign in.");
  }
  await requireAccountActive(request.auth.uid, "customer");

  const tripId = String(request.data?.tripId ?? "").trim();
  if (!tripId) {
    throw new HttpsError("invalid-argument", "tripId is required.");
  }

  const tripRef = db().collection("trips").doc(tripId);
  const snap = await tripRef.get();
  if (!snap.exists) {
    throw new HttpsError("not-found", "Trip not found.");
  }
  const data = snap.data()!;
  if (data.customerId !== request.auth.uid) {
    throw new HttpsError("permission-denied", "Not your trip.");
  }

  const currentStatus = String(data.status ?? "").toLowerCase();
  if (currentStatus !== "pending_payment" && data.broadcastReady !== false) {
    throw new HttpsError(
      "failed-precondition",
      "Trip is already broadcast or in progress."
    );
  }

  const totalFare = Number(
    data.totalFare ?? data.totalCollectibleFare ?? data.baseFare ?? data.fareAmount ?? 0
  );

  await tripRef.update({
    status: "SEARCHING_DRIVER",
    broadcastReady: true,
    paymentMethod: "cash",
    paymentStatus: "cash",
    cashToCollect: totalFare,
    paidViaCard: false,
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    statusHistory: admin.firestore.FieldValue.arrayUnion({
      from: data.status,
      to: "SEARCHING_DRIVER",
      actor: request.auth.uid,
      role: "customer",
      reason: "switched_to_cash",
      timestamp: Date.now(),
    }),
  });

  const tuning = await getDispatchTuning();
  const fresh = (await tripRef.get()).data()!;
  await advanceSequentialDispatch(tripRef, fresh, tuning);

  return { ok: true, status: "SEARCHING_DRIVER" };
});

// ── Multi-Driver Bidding System & Customer Actions ─────────────────────────

/** Driver submits a custom fare bid on an open trip document */
export const submitBid = guardedOnCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Drivers must sign in to bid.");
  }
  const driverId = request.auth.uid;

  // ── Security gates ────────────────────────────────────────────────────────
  await requireAccountActive(driverId, "driver");
  const { tripId, offeredFare, etaMinutes } = request.data ?? {};
  if (!tripId || typeof offeredFare !== "number" || offeredFare <= 0) {
    throw new HttpsError(
      "invalid-argument",
      "tripId and valid offeredFare (number > 0) are required."
    );
  }

  // 1. Verify driver is active, online, and verified
  const driverDoc = await db().collection("drivers").doc(driverId).get();
  if (!driverDoc.exists) {
    throw new HttpsError("permission-denied", "Driver profile not found.");
  }
  const driverData = driverDoc.data()!;
  if (driverData.isOnline !== true) {
    throw new HttpsError(
      "failed-precondition",
      "You must be online to submit bids."
    );
  }
  const bidEligibility = evaluateDriverOrderAcceptanceEligibility(
    driverData as Record<string, unknown>,
    nowMs()
  );
  if (!bidEligibility.allowed) {
    throw new HttpsError(
      "failed-precondition",
      bidEligibility.reason ||
        "Complete your profile verification to continue accepting orders.",
      {
        code: bidEligibility.errorCode || PROFILE_INCOMPLETE_ACCEPT_BLOCKED,
        verificationStatus: String(driverData.verificationStatus ?? ""),
        reviewGraceGranted: driverData.reviewGraceGranted === true,
        initialGraceExpiresAtMs: parseServerTimestampMs(
          driverData.initialGraceExpiresAt
        ),
        reviewGraceExpiresAtMs: parseServerTimestampMs(
          driverData.reviewGraceExpiresAt
        ),
      }
    );
  }

  const fleetSnapForBid = await db()
    .collection("drivers")
    .doc(driverId)
    .collection("vehicles")
    .limit(20)
    .get();
  if (bidEligibility.isVerified) {
    const bidCompliance = evaluateDriverDocumentCompliance(
      driverData as Record<string, unknown>,
      fleetSnapForBid.docs.map((vDoc) => ({
        id: vDoc.id,
        data: (vDoc.data() ?? {}) as Record<string, unknown>,
      }))
    );
    if (bidCompliance.isOrderPaused) {
      throw new HttpsError(
        "failed-precondition",
        bidCompliance.pausedReason ||
          "New orders are paused because a required document expired. Upload a replacement to resume."
      );
    }
  }

  const tripRef = db().collection("trips").doc(String(tripId));
  const tripSnap = await tripRef.get();
  if (!tripSnap.exists) {
    throw new HttpsError("not-found", "Trip not found.");
  }
  const tripData = tripSnap.data()!;

  // System-Wide Bidding Setting Guard
  const tuning = await getDispatchTuning();
  if (tuning.allowBidding === false) {
    throw new HttpsError(
      "failed-precondition",
      "Driver bidding is currently disabled platform-wide by system administration."
    );
  }

  // Fixed-Fare Order Guard: If customer disabled driver bidding for this trip, reject counter-offers
  const isBiddingAllowed = tripData.allowBidding !== false && tripData.allow_bidding !== false;
  if (!isBiddingAllowed) {
    throw new HttpsError(
      "failed-precondition",
      "This trip is fixed-price only and does not accept driver counter-offers."
    );
  }

  // Active Vehicle Approval & Category Isolation Guard
  const activeVehicleId = String(driverData.activeVehicleId ?? "");
  const activeVehicleCategory = String(driverData.activeVehicleCategory ?? "").toLowerCase();

  const fleetSnap = await db()
    .collection("drivers")
    .doc(driverId)
    .collection("vehicles")
    .limit(20)
    .get();

  let activeDoc = fleetSnap.docs.find((vDoc) => vDoc.id === activeVehicleId);
  if (!activeDoc) {
    activeDoc = fleetSnap.docs.find((vDoc) => vDoc.data()?.isActiveSelected === true);
  }

  if (!activeDoc && !bidEligibility.isInGrace) {
    throw new HttpsError(
      "failed-precondition",
      "No active vehicle selected for this session. Go offline and select a verified vehicle."
    );
  }

  const activeVData = activeDoc?.data() ?? {};
  const vStatus = String(activeVData.verificationStatus ?? activeVData.status ?? "").toUpperCase();
  const isVehicleApproved = vStatus === "APPROVED" || vStatus === "VERIFIED" || activeVData.isVerified === true;
  if (!isVehicleApproved && !bidEligibility.isInGrace) {
    throw new HttpsError(
      "failed-precondition",
      "Your active vehicle is pending admin approval and cannot submit bids."
    );
  }

  // Low balance guard: Allow bidding whenever referralBonusBalance > 0 (even if seseCredits < 0).
  // Block only when referralBonusBalance <= 0 AND seseCredits < minBalance.
  const [walletDoc, userBalDoc] = await Promise.all([
    db().collection("wallets").doc(driverId).get(),
    db().collection("users").doc(driverId).get(),
  ]);
  const wData = walletDoc.exists ? (walletDoc.data() ?? {}) : {};
  const uBalData = userBalDoc.exists ? (userBalDoc.data() ?? {}) : {};
  const driverCredits = typeof wData.seseCredits === "number" ? wData.seseCredits : 0;
  const driverReferralBonus =
    typeof wData.referralBalance === "number"
      ? wData.referralBalance
      : typeof uBalData.referralBalance === "number"
        ? uBalData.referralBalance
        : 0;
  const minBalance = await getMinWalletBalanceToOnline();
  if (driverReferralBonus <= 0 && driverCredits < minBalance) {
    throw new HttpsError(
      "failed-precondition",
      "Your balance is low. Please top up to accept trips."
    );
  }

  // Category & Tier Isolation Check
  const reqCat = String(tripData.vehicleCategory ?? "").toLowerCase();
  const reqTiers = Array.isArray(tripData.selectedTiers)
    ? tripData.selectedTiers.map((t: unknown) => String(t).toLowerCase())
    : [];
  const allowedCats = new Set<string>();
  if (reqCat) allowedCats.add(reqCat);
  for (const t of reqTiers) if (t) allowedCats.add(t);

  const effectiveDriverCat = activeVehicleCategory || String(activeVData.category ?? "").toLowerCase();
  if (allowedCats.size > 0 && !allowedCats.has(effectiveDriverCat)) {
    throw new HttpsError(
      "failed-precondition",
      `Your active vehicle (${effectiveDriverCat}) cannot bid on orders for this trip category.`
    );
  }

  // Self-assignment guard: drivers cannot bid on orders they created as customer
  const orderCustomerId = String(tripData.customerId ?? tripData.userId ?? (tripData.customer && typeof tripData.customer === "object" ? tripData.customer.uid : "") ?? "");
  if (orderCustomerId && orderCustomerId === driverId) {
    throw new HttpsError(
      "failed-precondition",
      "You cannot bid on an order you created as a customer."
    );
  }

  // 2. Validate offered fare against the driver's exact vehicle tier baseline, rounded to nearest 100
  const vehBaseFares =
    tripData.vehicleBaseFares && typeof tripData.vehicleBaseFares === "object"
      ? (tripData.vehicleBaseFares as Record<string, unknown>)
      : {};
  const tierSpecificBaseline = Number(
    vehBaseFares[effectiveDriverCat] ?? 0
  );
  const baseline =
    tierSpecificBaseline > 0
      ? tierSpecificBaseline
      : Number(tripData.baselineFare ?? tripData.fareAmount ?? 0);
  const roundedOfferedFare = roundToNearest100(offeredFare, baseline);
  if (baseline > 0 && roundedOfferedFare < baseline) {
    throw new HttpsError(
      "invalid-argument",
      `Offered fare (₦${roundedOfferedFare}) cannot be lower than the baseline fare (₦${baseline}).`
    );
  }

  if (tripData.driver?.driverId) {
    throw new HttpsError(
      "failed-precondition",
      "This trip has already been claimed by another driver."
    );
  }

  const currentStatus = String(tripData.status ?? "").trim().toUpperCase();
  const allowedStatuses = [
    "SEARCHING_DRIVER",
    "SEARCHING",
    "WAITING_FOR_ACCEPTANCE",
    "WAITING_ACCEPTANCE",
    "DRIVER_PINGED",
    "MARKETPLACE_OPEN",
    "MARKETPLACE_LIST",
    "NEEDS_CUSTOMER_ACTION",
    "BIDDING",
  ];
  if (!allowedStatuses.includes(currentStatus)) {
    throw new HttpsError(
      "failed-precondition",
      `This trip is no longer open for bidding (status: ${tripData.status}).`
    );
  }

  // Single Active Bid Guard: check if driver already has an unexpired pending bid
  const currentTime = Date.now();
  try {
    const existingPendingBids = await db()
      .collectionGroup("bids")
      .where("driverId", "==", driverId)
      .where("status", "==", "pending")
      .get();

    for (const bDoc of existingPendingBids.docs) {
      const bData = bDoc.data();
      const expMs = bData.expiresAt?.toMillis?.() ?? 0;
      const bidTripId = String(bData.tripId ?? bDoc.ref.parent?.parent?.id ?? "");
      // Drivers can update/re-submit on the same trip. Block only if an active pending bid exists on ANOTHER trip.
      if (expMs > currentTime && bidTripId && bidTripId !== tripId) {
        throw new HttpsError(
          "failed-precondition",
          "You already have an active bid on another trip waiting for a customer decision."
        );
      }
    }
  } catch (err: any) {
    if (err instanceof HttpsError) throw err;
    console.warn(
      `[submitBid] collectionGroup bids query failed (${err?.message}) — falling back to per-trip check.`
    );
  }

  const expiresAtMs = currentTime + tuning.bidCountdownMs;
  const expiresAt = admin.firestore.Timestamp.fromMillis(expiresAtMs);

  const snapshot = await driverSnapshot(driverId);
  const bidRef = tripRef.collection("bids").doc(driverId);

  // Atomic transaction: re-verify trip is still open & unassigned so a late
  // submitBid can NEVER overwrite DRIVER_ACCEPTED / CANCELLED back to "bidding"
  // or clobber an already accepted bid. Only update trips/{tripId} when status
  // or hasActiveBids actually needs to change, eliminating write contention
  // when 10+ drivers bid simultaneously.
  await db().runTransaction(async (tx) => {
    const liveTripSnap = await tx.get(tripRef);
    if (!liveTripSnap.exists) {
      throw new HttpsError("not-found", "Trip not found.");
    }
    const liveTrip = liveTripSnap.data()!;
    if (liveTrip.driver?.driverId || liveTrip.driverId) {
      throw new HttpsError(
        "failed-precondition",
        "This trip has already been claimed by another driver."
      );
    }
    const liveStatus = String(liveTrip.status ?? "").trim().toUpperCase();
    if (!allowedStatuses.includes(liveStatus)) {
      throw new HttpsError(
        "failed-precondition",
        `This trip is no longer open for bidding (status: ${liveTrip.status}).`
      );
    }

    const bidPhoneMasked = liveTrip.phoneMasked === true;
    const rawBidPhone = String(snapshot.phone ?? "").trim();
    const effectiveBidPhone =
      bidPhoneMasked && rawBidPhone ? maskPhone(rawBidPhone) : rawBidPhone;

    tx.set(bidRef, {
      bidId: driverId,
      tripId,
      driverId,
      customerId: String(liveTrip.customerId ?? ""),
      driverName: snapshot.fullName,
      photoUrl: snapshot.photoUrl,
      rating: snapshot.rating,
      phone: effectiveBidPhone,
      phoneMasked: bidPhoneMasked,
      vehicleModel: snapshot.vehicleModel,
      vehicleColor: snapshot.vehicleColor,
      plateNumber: snapshot.plateNumber,
      offeredFare: roundedOfferedFare,
      etaMinutes: typeof etaMinutes === "number" ? etaMinutes : 5,
      status: "pending",
      bidCountdownSeconds: tuning.bidCountdownSec,
      expiresAt,
      createdAt: admin.firestore.FieldValue.serverTimestamp(),
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    });

    const isLiveMarketplace =
      liveStatus === "MARKETPLACE_OPEN" ||
      liveStatus === "MARKETPLACE_LIST";
    const needsStatusFlip = !isLiveMarketplace && liveStatus !== "BIDDING";
    const needsFlagFlip = liveTrip.hasActiveBids !== true;
    if (needsStatusFlip || needsFlagFlip) {
      tx.update(tripRef, {
        hasActiveBids: true,
        ...(needsStatusFlip ? { status: "bidding" } : {}),
        lastBidAt: admin.firestore.FieldValue.serverTimestamp(),
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      });
    }
  });

  const vehicleDetails = [snapshot.vehicleColor, snapshot.vehicleModel]
    .filter(Boolean)
    .join(" ");
  const vehicleStr = snapshot.plateNumber
    ? `${vehicleDetails} (${snapshot.plateNumber})`.trim()
    : vehicleDetails;

  // Rich counter-bid alert: in-app notification + FCM push to the customer
  // with complete driver details, ETA, vehicle info, offered fare, and Accept/Reject payload
  await notifyCustomer(
    String(tripData.customerId ?? ""),
    String(tripId),
    "New Driver Offer",
    `${snapshot.fullName} offered ₦${Number(roundedOfferedFare).toLocaleString()} (~${etaMinutes ?? 5} mins away)`,
    "driver_counter_bid",
    {
      driverId,
      driverName: String(snapshot.fullName),
      driverPhoto: String(snapshot.photoUrl ?? ""),
      driverRating: String(snapshot.rating ?? 0),
      offeredFare: String(roundedOfferedFare),
      offeredFareFormatted: `₦${Number(roundedOfferedFare).toLocaleString()}`,
      etaMinutes: String(etaMinutes ?? 5),
      vehicleModel: String(snapshot.vehicleModel ?? ""),
      vehicleColor: String(snapshot.vehicleColor ?? ""),
      plateNumber: String(snapshot.plateNumber ?? ""),
      vehicleDetails: vehicleStr,
    }
  );

  return { ok: true, bidId: driverId };
});

/** Customer rejects a driver's bid (driver may re-bid later) */
export const rejectBid = guardedOnCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "You must sign in.");
  }
  const customerId = request.auth.uid;
  const { tripId, driverId } = request.data ?? {};
  if (!tripId || !driverId) {
    throw new HttpsError(
      "invalid-argument",
      "tripId and driverId are required."
    );
  }

  const tripRef = db().collection("trips").doc(String(tripId));
  const bidRef = tripRef.collection("bids").doc(String(driverId));

  // Atomic transaction prevents rejecting a bid that was concurrently accepted.
  await db().runTransaction(async (tx) => {
    const tripSnap = await tx.get(tripRef);
    if (!tripSnap.exists) {
      throw new HttpsError("not-found", "Trip not found.");
    }
    const tripData = tripSnap.data()!;
    const orderCustomerId = String(
      tripData.customerId ??
        tripData.userId ??
        (tripData.customer && typeof tripData.customer === "object"
          ? tripData.customer.uid
          : "") ??
        ""
    );
    if (orderCustomerId !== customerId) {
      throw new HttpsError(
        "permission-denied",
        "Only the requesting customer can reject bids."
      );
    }
    if (tripData.driver?.driverId || tripData.driverId) {
      throw new HttpsError(
        "failed-precondition",
        "A driver has already been assigned to this trip."
      );
    }
    const bidSnap = await tx.get(bidRef);
    if (!bidSnap.exists) return;
    if (String(bidSnap.data()?.status ?? "") !== "pending") {
      return;
    }
    tx.update(bidRef, {
      status: "rejected",
      rejectedAt: admin.firestore.FieldValue.serverTimestamp(),
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    });
  });

  return { ok: true };
});


/** Customer accepts a driver's bid via an atomic Firestore Transaction */
export const acceptBid = guardedOnCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "You must sign in.");
  }
  const customerId = request.auth.uid;
  const { tripId, driverId } = request.data ?? {};
  if (!tripId || !driverId) {
    throw new HttpsError(
      "invalid-argument",
      "tripId and driverId are required."
    );
  }

  const tripRef = db().collection("trips").doc(String(tripId));
  const bidRef = tripRef.collection("bids").doc(String(driverId));

  // Pre-resolve driver & customer avatars before opening the transaction so
  // both participant profiles and the assigned trip document carry valid URLs.
  const [preResolvedDriverPhoto, preResolvedCustomerPhoto] = await Promise.all([
    resolveAndSyncUserPhotoUrl(String(driverId)),
    resolveAndSyncUserPhotoUrl(customerId),
  ]);

  await db().runTransaction(async (tx) => {
    const tripSnap = await tx.get(tripRef);
    if (!tripSnap.exists) {
      throw new HttpsError("not-found", "Trip not found.");
    }
    const tripData = tripSnap.data()!;

    // System-Wide Bidding Setting Guard
    const tuning = await getDispatchTuning();
    if (tuning.allowBidding === false) {
      throw new HttpsError(
        "failed-precondition",
        "Driver bidding is currently disabled platform-wide by system administration."
      );
    }

    // Fixed-Fare Order Guard: If customer disabled driver bidding for this trip, reject counter-offers
    const isBiddingAllowed = tripData.allowBidding !== false && tripData.allow_bidding !== false;
    if (!isBiddingAllowed) {
      throw new HttpsError(
        "failed-precondition",
        "This trip is fixed-price only and does not accept counter-offer bids."
      );
    }
    const orderCustomerId = String(
      tripData.customerId ??
        tripData.userId ??
        (tripData.customer && typeof tripData.customer === "object"
          ? tripData.customer.uid
          : "") ??
        ""
    );
    if (orderCustomerId !== customerId) {
      throw new HttpsError(
        "permission-denied",
        "Only the requesting customer can accept bids."
      );
    }
    if (String(driverId) === customerId || String(driverId) === orderCustomerId) {
      throw new HttpsError(
        "failed-precondition",
        "Customer cannot accept their own driver bid."
      );
    }

    const allowedBiddingStatuses = [
      "SEARCHING_DRIVER",
      "SEARCHING",
      "WAITING_FOR_ACCEPTANCE",
      "WAITING_ACCEPTANCE",
      "DRIVER_PINGED",
      "MARKETPLACE_OPEN",
      "MARKETPLACE_LIST",
      "NEEDS_CUSTOMER_ACTION",
      "BIDDING",
    ];
    if (!allowedBiddingStatuses.includes(String(tripData.status ?? "").trim().toUpperCase())) {
      throw new HttpsError(
        "failed-precondition",
        `This trip is no longer open for bidding (current status: ${tripData.status}).`
      );
    }

    if (tripData.driver?.driverId || tripData.driverId) {
      throw new HttpsError(
        "failed-precondition",
        "A driver has already been assigned to this trip."
      );
    }

    const bidSnap = await tx.get(bidRef);
    if (!bidSnap.exists) {
      throw new HttpsError("not-found", "Bid not found.");
    }
    const bidData = bidSnap.data()!;
    if (bidData.status !== "pending") {
      throw new HttpsError(
        "failed-precondition",
        "This bid is no longer pending."
      );
    }

    // ── Server-side expiry enforcement ───────────────────────────────────────
    // Block any Accept that arrives after the bid timer has elapsed, even by a
    // fraction of a second. The server timestamp is the authoritative clock.
    if (bidData.expiresAt) {
      const expiresAtMs: number =
        typeof bidData.expiresAt.toMillis === "function"
          ? bidData.expiresAt.toMillis()
          : Number(bidData.expiresAt);
      const nowMs = Date.now();
      if (nowMs >= expiresAtMs) {
        // Mark the bid as expired atomically so the client stream reflects it
        // immediately, clearing any stale banner without requiring a re-fetch.
        tx.update(bidRef, {
          status: "expired",
          isExpired: true,
          expiredAt: admin.firestore.FieldValue.serverTimestamp(),
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        });
        throw new HttpsError(
          "deadline-exceeded",
          "This offer has expired. The driver will need to re-submit a bid."
        );
      }
    }

    // Perform all queries/reads BEFORE any writes to satisfy Firestore transaction requirements
    const otherBids = await tx.get(
      tripRef.collection("bids").where("status", "==", "pending")
    );

    const driverSnap = await tx.get(db().collection("drivers").doc(driverId));
    const driverStatusSnap = await tx.get(db().collection("driver_status").doc(driverId));
    const dsData = driverStatusSnap.exists ? (driverStatusSnap.data() ?? {}) : {};
    const d = driverSnap.exists ? driverSnap.data()! : {};
    const bidAcceptNow = new Date();
    const bidDriverEligibility = evaluateDriverOrderAcceptanceEligibility(
      d as Record<string, unknown>,
      bidAcceptNow.getTime()
    );
    if (!bidDriverEligibility.allowed) {
      throw new HttpsError(
        "failed-precondition",
        "This driver is no longer eligible to accept orders. Please choose another offer."
      );
    }
    if (d.isOnline === false || dsData.isOnline === false) {
      throw new HttpsError(
        "failed-precondition",
        "This driver is no longer online. Please choose another offer."
      );
    }
    // Cross-trip double-booking guard: verify the LIVE trip document so a stale
    // driver_status.activeTripId never blocks assigning a free driver.
    const existingDriverTripId = String(dsData.activeTripId ?? "").trim();
    if (existingDriverTripId && existingDriverTripId !== String(tripId)) {
      const existingTripSnap = await tx.get(
        db().collection("trips").doc(existingDriverTripId)
      );
      if (existingTripSnap.exists) {
        const ex = existingTripSnap.data() ?? {};
        const exStatus = String(ex.status ?? "").toUpperCase();
        const exDriverId = String(ex.driverId ?? ex.driver?.driverId ?? "").trim();
        const exCustomerId = String(ex.customerId ?? "").trim();
        const isTrulyActiveDriverTrip =
          exDriverId === String(driverId) &&
          exCustomerId !== String(driverId) &&
          (exStatus === "DRIVER_ACCEPTED" ||
            exStatus === "DRIVER_ARRIVING" ||
            exStatus === "DRIVER_ARRIVED" ||
            exStatus === "IN_PROGRESS" ||
            exStatus === "PENDING_CUSTOMER_APPROVAL");
        if (isTrulyActiveDriverTrip) {
          throw new HttpsError(
            "failed-precondition",
            "This driver has already accepted another trip. Please choose another offer."
          );
        }
      }
    }

    const resolvedDriverPhoto =
      extractPhotoUrlFromRecord(bidData) ||
      extractPhotoUrlFromRecord(d) ||
      preResolvedDriverPhoto;
    const bidTripPhoneMasked = tripData.phoneMasked === true;
    const rawAcceptedDriverPhone = String(
      d.phoneNumberE164 ?? d.phoneNumber ?? d.phone ?? bidData.phone ?? ""
    ).trim();
    const effectiveAcceptedDriverPhone =
      bidTripPhoneMasked && rawAcceptedDriverPhone
        ? maskPhone(rawAcceptedDriverPhone)
        : rawAcceptedDriverPhone;
    const driverPayload = {
      driverId,
      fullName: String(bidData.driverName || d.fullName || d.name || "Driver"),
      photoUrl: resolvedDriverPhoto,
      rating: Number(bidData.rating || d.rating || 0),
      phone: effectiveAcceptedDriverPhone,
      phoneMasked: bidTripPhoneMasked,
      plateNumber: String(bidData.plateNumber || ""),
      vehicleModel: String(bidData.vehicleModel || ""),
      vehicleColor: String(bidData.vehicleColor || ""),
    };

    // Recompute canonical fare & collectible breakdown so commission settlement
    // and any rolled-in customer debt use the accepted bid fare consistently.
    const walletCoverage = Number(tripData.walletCoverageAmount ?? 0);
    const updatedOfferedFare = Number(bidData.offeredFare);
    const outstandingDebt = Number(
      tripData.outstanding_debt ??
        tripData.outstandingDebt ??
        tripData.recoveredDebt ??
        tripData.outstandingBalanceIncluded ??
        0
    );
    const totalCollectibleFare = updatedOfferedFare + outstandingDebt;
    const newCashToCollect = Math.max(0, totalCollectibleFare - walletCoverage);

    tx.update(bidRef, {
      status: "accepted",
      acceptedAt: admin.firestore.FieldValue.serverTimestamp(),
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    });

    // If this accepted bidder previously skipped or rejected this order,
    // supersede that preliminary rejection record so the trip state cleanly resolves.
    const existingBidRejections = Array.isArray(tripData.rejections) ? tripData.rejections : [];
    const updatedBidRejections = existingBidRejections.map((r: any) =>
      r && r.driverId === driverId ? { ...r, superseded: true, supersededAt: nowMs() } : r
    );

    const isPoolBid =
      tripData.status === "MARKETPLACE_OPEN" ||
      tripData.status === "MARKETPLACE_LIST" ||
      tripData.isPoolOrder === true ||
      tripData.droppedToPoolAt != null ||
      tripData.dispatchStep === 4;

    tx.update(tripRef, {
      status: "DRIVER_ACCEPTED",
      driver: driverPayload,
      driverId,
      driverName: String(driverPayload.fullName ?? "Driver"),
      ...(resolvedDriverPhoto ? { driverPhotoUrl: resolvedDriverPhoto } : {}),
      ...(!String(tripData.customerPhotoUrl ?? "").trim() && preResolvedCustomerPhoto
        ? { customerPhotoUrl: preResolvedCustomerPhoto }
        : {}),
      driverPhone: String(driverPayload.phone ?? ""),
      vehiclePlate: String(driverPayload.plateNumber ?? ""),
      driverSequentialId: String((driverPayload as any).sequentialId ?? ""),
      isPoolOrder: isPoolBid,
      cancellationSource: null,
      cancellationReason: null,
      rejections: updatedBidRejections,
      base_trip_fare: updatedOfferedFare,
      baseTripFare: updatedOfferedFare,
      broadcast_fare: updatedOfferedFare,
      total_collectible_fare: totalCollectibleFare,
      totalCollectibleFare: totalCollectibleFare,
      totalFare: totalCollectibleFare,
      fareAmount: updatedOfferedFare,
      fareFormatted: `₦${totalCollectibleFare.toLocaleString()}`,
      cashToCollect: newCashToCollect,
      senderCashToCollect: tripData.paymentMode === "split"
        ? Math.max(0, Number(tripData.senderShareAmount ?? (totalCollectibleFare / 2)) - walletCoverage)
        : newCashToCollect,
      paymentBreakdown: {
        ...(typeof tripData.paymentBreakdown === "object" ? tripData.paymentBreakdown : {}),
        base_trip_fare: updatedOfferedFare,
        baseTripFare: updatedOfferedFare,
        outstanding_debt: outstandingDebt,
        outstandingDebt: outstandingDebt,
        total_collectible_fare: totalCollectibleFare,
        totalCollectibleFare: totalCollectibleFare,
        cash_to_collect: newCashToCollect,
        cashToCollect: newCashToCollect,
      },
      biddingCompleted: true,
      hasActiveBids: false,
      acceptedBidDriverId: driverId,
      pingDriverId: null,
      pingDriverIds: [],
      pingExpiresAt: null,
      tierExpiresAt: null,
      statusHistory: admin.firestore.FieldValue.arrayUnion({
        from: tripData.status ?? "MARKETPLACE_OPEN",
        to: "DRIVER_ACCEPTED",
        actor: customerId,
        role: "customer",
        reason: "accepted_driver_bid",
        timestamp: nowMs(),
      }),
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    });

    if (bidDriverEligibility.shouldStartInitialGraceClock) {
      const gracePatch = buildFirstOrderGracePatch(
        d as Record<string, unknown>,
        bidAcceptNow
      );
      tx.set(
        db().collection("drivers").doc(driverId),
        {
          ...gracePatch,
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );
    }

    const driverStatusRef = db().collection("driver_status").doc(driverId);
    tx.set(
      driverStatusRef,
      {
        activeTripId: String(tripId),
        activeTripStatus: "DRIVER_ACCEPTED",
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      },
      { merge: true }
    );

    for (const b of otherBids.docs) {
      if (b.id !== driverId) {
        tx.update(b.ref, {
          status: "rejected",
          rejectedReason: "another_bid_accepted",
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        });
      }
    }

    persistTripChangeLogInTx(tx, {
      tripId: String(tripId),
      from: String(tripData.status ?? "MARKETPLACE_OPEN"),
      to: "DRIVER_ACCEPTED",
      actor: customerId,
      role: "customer",
      reason: "accepted_driver_bid",
      timestamp: nowMs(),
    });
  });

  logTripTransition({
    tripId: String(tripId),
    from: "MARKETPLACE_OPEN",
    to: "DRIVER_ACCEPTED",
    actor: customerId,
    role: "customer",
    reason: "accepted_driver_bid",
    timestamp: nowMs(),
  });

  return { ok: true };
});


/** Customer raises the offered price / fare to attract drivers faster */
export const increaseTripFare = guardedOnCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "You must sign in.");
  }
  const customerId = request.auth.uid;
  const { tripId, newFare, vehicleType, vehicleBaseFares: requestedVehicleFares } = request.data ?? {};
  const hasPerVehicleMap =
    requestedVehicleFares &&
    typeof requestedVehicleFares === "object" &&
    Object.keys(requestedVehicleFares).length > 0;
  if (!tripId || (!hasPerVehicleMap && (typeof newFare !== "number" || newFare <= 0))) {
    throw new HttpsError(
      "invalid-argument",
      "tripId and valid newFare (or vehicleBaseFares) are required."
    );
  }

  const tripRef = db().collection("trips").doc(String(tripId));
  const tripSnap = await tripRef.get();
  if (!tripSnap.exists) {
    throw new HttpsError("not-found", "Trip not found.");
  }
  const tripData = tripSnap.data()!;
  if (tripData.customerId !== customerId) {
    throw new HttpsError("permission-denied", "Not your trip.");
  }

  const tuning = await getDispatchTuning();
  const maxOfferBoostPct = Number(tuning.maxOfferBoostPct ?? 100);
  const debt = Number(
    tripData.negativeWalletDebt ??
    tripData.outstandingBalance ??
    tripData.outstanding_debt ??
    tripData.outstandingDebt ??
    tripData.recoveredDebt ??
    0
  );

  const rawFareTiers = Array.isArray(tripData.fareTiers) ? tripData.fareTiers : [];
  const selectedVehicleTypes: string[] = Array.isArray(tripData.selectedVehicleTypes) && tripData.selectedVehicleTypes.length > 0
    ? tripData.selectedVehicleTypes.map((v: unknown) => String(v).toLowerCase())
    : (Array.isArray(tripData.selectedTiers) && tripData.selectedTiers.length > 0
      ? tripData.selectedTiers.map((v: unknown) => String(v).toLowerCase())
      : [String(tripData.vehicleCategory ?? "car").toLowerCase()]);

  // Hydrate existing per-vehicle base fares map.
  const existingVehicleBaseFares: Record<string, number> = {};
  if (tripData.vehicleBaseFares && typeof tripData.vehicleBaseFares === "object") {
    for (const [k, v] of Object.entries(tripData.vehicleBaseFares)) {
      if (typeof v === "number" && Number.isFinite(v) && v > 0) {
        existingVehicleBaseFares[k.toLowerCase()] = v;
      }
    }
  }
  for (const vKey of selectedVehicleTypes) {
    if (existingVehicleBaseFares[vKey] == null) {
      const normKey = normalizeVehicleFareKey(vKey);
      const t = rawFareTiers.find(
        (x: any) =>
          x &&
          typeof x === "object" &&
          (String(x.tierId ?? "").toLowerCase() === vKey ||
            normalizeVehicleFareKey(x.tierId) === normKey)
      );
      existingVehicleBaseFares[vKey] = Number(t?.fareAmount ?? tripData.fareAmount ?? 0);
    }
  }

  const nextVehicleBaseFares: Record<string, number> = { ...existingVehicleBaseFares };
  let primaryCurrentFare = Number(tripData.fareAmount ?? tripData.baselineFare ?? 0);
  let primaryRoundedNewFare = primaryCurrentFare;

  if (hasPerVehicleMap) {
    let anyIncreased = false;
    for (const [rawKey, rawVal] of Object.entries(requestedVehicleFares)) {
      const vKey = rawKey.toLowerCase();
      if (typeof rawVal !== "number" || !Number.isFinite(rawVal) || rawVal <= 0) continue;
      const prev = existingVehicleBaseFares[vKey] ?? primaryCurrentFare;
      const rounded = roundToNearest100(rawVal);
      const maxForKey = Math.round(Math.max(prev, 100) * (1 + maxOfferBoostPct / 100));
      if (rounded > maxForKey) {
        throw new HttpsError(
          "failed-precondition",
          `Offer boost for ${vKey} cannot exceed ${maxOfferBoostPct}% above base fare (max ₦${maxForKey.toLocaleString()}).`
        );
      }
      if (rounded > prev) {
        nextVehicleBaseFares[vKey] = rounded;
        anyIncreased = true;
      }
    }
    if (!anyIncreased) {
      throw new HttpsError(
        "invalid-argument",
        "New fare must be higher than current fare."
      );
    }
    const firstKey = selectedVehicleTypes[0];
    primaryRoundedNewFare = nextVehicleBaseFares[firstKey] ?? primaryCurrentFare;
  } else if (typeof vehicleType === "string" && vehicleType.trim().length > 0) {
    const vKey = vehicleType.trim().toLowerCase();
    const prev = existingVehicleBaseFares[vKey] ?? primaryCurrentFare;
    const rounded = roundToNearest100(Number(newFare));
    if (rounded <= prev) {
      throw new HttpsError(
        "invalid-argument",
        "New fare must be higher than current fare."
      );
    }
    const maxForKey = Math.round(Math.max(prev, 100) * (1 + maxOfferBoostPct / 100));
    if (rounded > maxForKey) {
      throw new HttpsError(
        "failed-precondition",
        `Offer boost cannot exceed ${maxOfferBoostPct}% above original base fare (max ₦${maxForKey.toLocaleString()}).`
      );
    }
    nextVehicleBaseFares[vKey] = rounded;
    const firstKey = selectedVehicleTypes[0];
    primaryRoundedNewFare = nextVehicleBaseFares[firstKey] ?? rounded;
  } else {
    // Legacy single-scalar boost: apply the positive delta across every selected vehicle
    // so multi-vehicle orders preserve each category's own fare tier.
    const roundedNewFare = roundToNearest100(Number(newFare));
    if (roundedNewFare <= primaryCurrentFare) {
      throw new HttpsError(
        "invalid-argument",
        "New fare must be higher than current fare."
      );
    }
    const originalBase = Number(
      tripData.baselineFare && Number(tripData.baselineFare) > 0
        ? tripData.baselineFare
        : (tripData.fareAmount ?? 0)
    );
    const maxAllowedFare = Math.round(originalBase * (1 + maxOfferBoostPct / 100));
    if (roundedNewFare > maxAllowedFare) {
      throw new HttpsError(
        "failed-precondition",
        `Offer boost cannot exceed ${maxOfferBoostPct}% above original base fare (max ₦${maxAllowedFare.toLocaleString()}).`
      );
    }
    const delta = roundedNewFare - primaryCurrentFare;
    for (const vKey of selectedVehicleTypes) {
      const prev = existingVehicleBaseFares[vKey] ?? primaryCurrentFare;
      nextVehicleBaseFares[vKey] = roundToNearest100(prev + delta);
    }
    primaryRoundedNewFare = nextVehicleBaseFares[selectedVehicleTypes[0]] ?? roundedNewFare;
  }

  const nextVehicleTotalFares: Record<string, number> = {};
  for (const [k, v] of Object.entries(nextVehicleBaseFares)) {
    nextVehicleTotalFares[k] = v + debt;
  }

  const wasNeedsAction = tripData.status === "needs_customer_action";
  const boostPct =
    primaryCurrentFare > 0
      ? Math.round(((primaryRoundedNewFare - primaryCurrentFare) / primaryCurrentFare) * 100)
      : 0;

  const updatedFareTiers = rawFareTiers.map((t: any) => {
    if (t && typeof t === "object") {
      const tKey = String(t.tierId ?? "").toLowerCase();
      const matchedBase = lookupVehicleFareFromMap(nextVehicleBaseFares, [
        tKey,
        normalizeVehicleFareKey(tKey),
      ]);
      if (matchedBase != null && matchedBase > 0) {
        return { ...t, fareAmount: matchedBase };
      }
    }
    return t;
  });

  const newTotalCollectible = primaryRoundedNewFare + debt;

  const updatePayload: Record<string, any> = {
    fareAmount: primaryRoundedNewFare,
    proposedFare: primaryRoundedNewFare,
    base_trip_fare: primaryRoundedNewFare,
    baseTripFare: primaryRoundedNewFare,
    baseFare: primaryRoundedNewFare,
    broadcast_fare: primaryRoundedNewFare,
    broadcastFare: primaryRoundedNewFare,
    broadcastFareFormatted: `₦${primaryRoundedNewFare.toLocaleString()}`,
    fareFormatted: `₦${primaryRoundedNewFare.toLocaleString()}`,
    total_collectible_fare: newTotalCollectible,
    totalCollectibleFare: newTotalCollectible,
    totalFare: newTotalCollectible,
    totalCollectibleFareFormatted: `₦${newTotalCollectible.toLocaleString()}`,
    outstanding_debt: debt,
    outstandingDebt: debt,
    negativeWalletDebt: debt,
    outstandingBalance: debt,
    recoveredDebt: debt,
    vehicleBaseFares: nextVehicleBaseFares,
    vehicleTotalFares: nextVehicleTotalFares,
    fareBoosted: true,
    boostPercent: boostPct,
    boostedAt: admin.firestore.FieldValue.serverTimestamp(),
    status: wasNeedsAction ? "SEARCHING_DRIVER" : tripData.status,
    reassignmentCount: wasNeedsAction ? 0 : (tripData.reassignmentCount ?? 0),
    statusMessage: "Price increased! Searching for nearby drivers...",
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
  };
  if (updatedFareTiers.length > 0) {
    updatePayload.fareTiers = updatedFareTiers;
  }

  await tripRef.update(updatePayload);

  if (wasNeedsAction) {
    const fresh = (await tripRef.get()).data()!;
    await advanceSequentialDispatch(
      tripRef,
      fresh,
      await getDispatchTuning()
    );
  }

  return { ok: true, newFare };
});

/**
 * Reassign / Retry Dispatch Engine callable:
 * Instantly retries the dispatch sequence from the beginning (re-running the
 * 1st -> 2nd -> 3rd nearest driver loop followed by the public order pool).
 *
 * Supports instant one-tap fare boosting when `newFare` is provided, atomically
 * saving the new higher price in Firestore and immediately restarting matchmaking.
 */
async function handleReassignTrip(request: { auth?: { uid: string }; data?: any }) {
  const customerId = request.auth?.uid;
  if (!customerId) {
    throw new HttpsError("unauthenticated", "Must be logged in.");
  }
  const { tripId, newFare } = (request.data ?? {}) as {
    tripId?: string;
    newFare?: number;
  };
  if (!tripId) {
    throw new HttpsError("invalid-argument", "tripId is required.");
  }

  const tripRef = db().collection("trips").doc(String(tripId));
  const tripSnap = await tripRef.get();
  if (!tripSnap.exists) {
    throw new HttpsError("not-found", "Trip not found.");
  }
  const tripData = tripSnap.data()!;
  const orderCustomerId = String(
    tripData.customerId ??
      tripData.userId ??
      (tripData.customer && typeof tripData.customer === "object"
        ? tripData.customer.uid
        : "") ??
      (tripData.tripBooker && typeof tripData.tripBooker === "object"
        ? tripData.tripBooker.uid
        : "") ??
      ""
  );
  if (orderCustomerId !== customerId) {
    throw new HttpsError("permission-denied", "Not your trip.");
  }

  const validStatuses = [
    "returned_to_customer",
    "expired",
    "needs_customer_action",
    "SEARCHING_DRIVER",
    "MARKETPLACE_OPEN",
    "MARKETPLACE_LIST",
    "CANCELLED",
  ];
  const fromStatus = String(tripData.status ?? "");
  if (!validStatuses.includes(fromStatus)) {
    throw new HttpsError(
      "failed-precondition",
      `Cannot reassign trip with status ${fromStatus}.`
    );
  }

  const tuning = await getDispatchTuning();
  let fareUpdate: Record<string, any> = {};

  if (typeof newFare === "number" && Number.isFinite(newFare) && newFare > 0) {
    const currentFare = Number(tripData.fareAmount ?? tripData.baselineFare ?? 0);
    const roundedNewFare = roundToNearest100(newFare);
    if (roundedNewFare < currentFare) {
      throw new HttpsError(
        "invalid-argument",
        "New fare cannot be lower than current fare."
      );
    }
    const maxOfferBoostPct = Number(tuning.maxOfferBoostPct ?? 100);
    const originalBase = Number(
      tripData.baselineFare && Number(tripData.baselineFare) > 0
        ? tripData.baselineFare
        : (tripData.fareAmount ?? 0)
    );
    const maxAllowedFare = Math.round(originalBase * (1 + maxOfferBoostPct / 100));
    if (roundedNewFare > maxAllowedFare) {
      throw new HttpsError(
        "failed-precondition",
        `Offer boost cannot exceed ${maxOfferBoostPct}% above original base fare (max ₦${maxAllowedFare.toLocaleString()}).`
      );
    }
    const boostPct =
      currentFare > 0
        ? Math.round(((roundedNewFare - currentFare) / currentFare) * 100)
        : 0;

    const rawFareTiers = Array.isArray(tripData.fareTiers) ? tripData.fareTiers : [];
    const selectedTiers: string[] = Array.isArray(tripData.selectedTiers)
      ? tripData.selectedTiers
      : [];
    const updatedFareTiers = rawFareTiers.map((t: any) => {
      if (
        t &&
        typeof t === "object" &&
        (selectedTiers.length === 0 || selectedTiers.includes(t.tierId))
      ) {
        return { ...t, fareAmount: roundedNewFare };
      }
      return t;
    });

    fareUpdate = {
      fareAmount: roundedNewFare,
      proposedFare: roundedNewFare,
      fareFormatted: `₦${roundedNewFare.toLocaleString()}`,
      fareBoosted: true,
      boostPercent: boostPct,
      boostedAt: admin.firestore.FieldValue.serverTimestamp(),
    };
    if (updatedFareTiers.length > 0) {
      fareUpdate.fareTiers = updatedFareTiers;
    }
  }

  const updatePayload: Record<string, any> = {
    ...fareUpdate,
    status: "SEARCHING_DRIVER",
    isPoolOrder: false,
    dispatchTier: 1,
    dispatchStep: 0,
    attemptedDriverIds: [],
    reassignmentCount: 0,
    reassignmentHistory: [],
    declineCount: 0,
    pingDriverId: null,
    pingDriverIds: [],
    pingExpiresAt: null,
    tierExpiresAt: null,
    poolExpiresAt: null,
    droppedToPoolAt: null,
    isExpired: false,
    cancellationSource: null,
    cancellationReason: null,
    driver: null,
    driverLocation: null,
    driverId: null,
    arrivedAt: null,
    statusMessage: fareUpdate.fareAmount
      ? `Fare updated to ₦${fareUpdate.fareAmount.toLocaleString()}! Reassigning drivers...`
      : "Searching for available drivers nearby...",
    statusHistory: admin.firestore.FieldValue.arrayUnion({
      from: fromStatus,
      to: "SEARCHING_DRIVER",
      actor: customerId,
      role: "customer",
      reason: fareUpdate.fareAmount ? "reassign_with_fare_boost" : "reassign_retry",
      timestamp: nowMs(),
    }),
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
  };

  // Race-safe re-check + update inside a transaction: the trip may have been
  // cancelled or reassigned between the caller's read and this update —
  // must not resurrect terminal trips or overwrite newer state.
  const fareAmount = await db().runTransaction(async (tx) => {
    const snap = await tx.get(tripRef);
    if (!snap.exists) {
      throw new HttpsError("not-found", "Trip not found.");
    }
    const current = snap.data()!;
    const currentCustomerId = String(
      current.customerId ??
        current.userId ??
        (current.customer && typeof current.customer === "object"
          ? current.customer.uid
          : "") ??
        ""
    );
    if (currentCustomerId && currentCustomerId !== customerId) {
      throw new HttpsError("permission-denied", "Not your trip.");
    }
    tx.update(tripRef, updatePayload);
    return Number(current.fareAmount ?? fareUpdate.fareAmount ?? 0);
  });

  // Instantly trigger sequential dispatch router from Step 1!
  const fresh = (await tripRef.get()).data()!;
  await advanceSequentialDispatch(tripRef, fresh, tuning);

  return {
    ok: true,
    status: "SEARCHING_DRIVER",
    fareAmount,
    reassigned: true,
  };
}

export const reassignTrip = guardedOnCall(handleReassignTrip);
export const retryTripDispatch = reassignTrip;
export const keepSearchingTrip = reassignTrip;

/**
 * Callable: driver submits the 4-digit delivery PIN at drop-off.
 *
 * The recipient gives the driver the code (issued at mint via
 * `delivery_pin_issued`); a correct code marks the delivery verified and
 * completes the trip through the same settlement path as a normal
 * completion, so streak/settlement logic is untouched.
 *
 * Zero-trust: the code lives in `delivery_pins/{tripId}`, readable only by
 * the customer and admins — never on the trip doc the driver reads. The
 * client never sees it except the customer on their own PIN doc. Wrong codes
 * are rejected without revealing the code, and there is no lockout — a
 * lockout would let anyone deny a delivery by spamming guesses.
 */
export const verifyDeliveryPin = guardedOnCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Drivers must sign in.");
  }
  const driverId = request.auth.uid;
  const tripId = String(request.data?.tripId ?? "");
  const pin = String(request.data?.pin ?? "").trim();
  if (!tripId || !/^\d{4}$/.test(pin)) {
    throw new HttpsError(
      "invalid-argument",
      "A 4-digit delivery PIN is required."
    );
  }

  const ref = db().collection("trips").doc(tripId);
  const snap = await ref.get();
  if (!snap.exists) throw new HttpsError("not-found", "Trip not found.");
  const data = snap.data()!;

  if (data.driver?.driverId !== driverId) {
    throw new HttpsError("permission-denied", "Not your trip.");
  }
  const serviceType = String(data.serviceType ?? "ride");
  if (serviceType === "ride") {
    throw new HttpsError(
      "failed-precondition",
      "Passenger trips do not use a delivery PIN."
    );
  }
  if (data.deliveryPinVerified === true) {
    return { ok: true, alreadyVerified: true };
  }

  const pinSnap = await db().collection("delivery_pins").doc(tripId).get();
  if (String(pinSnap.data()?.pin ?? "") !== pin) {
    throw new HttpsError(
      "invalid-argument",
      "That code does not match. Ask the recipient for the 4-digit PIN."
    );
  }
  if (!(LIVE_STATUSES as readonly string[]).includes(String(data.status ?? ""))) {
    throw new HttpsError(
      "failed-precondition",
      "This delivery is no longer active."
    );
  }

  // ── Drop-off Geofencing Bypass on Valid PIN ─────────────────────────────
  // Valid recipient entry of the secret 4-digit PIN proves physical authorization
  // at the recipient location, bypassing the distance geofence check.

  const batch = db().batch();
  batch.update(ref, {
    deliveryPinVerified: true,
    deliveryPinVerifiedAt: admin.firestore.FieldValue.serverTimestamp(),
    status: "COMPLETED",
    completedAt: admin.firestore.FieldValue.serverTimestamp(),
    statusHistory: admin.firestore.FieldValue.arrayUnion({
      from: String(data.status ?? ""),
      to: "COMPLETED",
      actor: driverId,
      role: "driver",
      reason: "pin_verified",
      timestamp: nowMs(),
    }),
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
  });
  batch.update(pinSnap.ref, {
    verified: true,
    verifiedAt: admin.firestore.FieldValue.serverTimestamp(),
  });
  await batch.commit();

  logTripTransition({
    tripId,
    from: String(data.status ?? ""),
    to: "COMPLETED",
    actor: driverId,
    role: "driver",
    reason: "pin_verified",
    timestamp: nowMs(),
  });

  try {
    const snapAfter = await ref.get();
    if (snapAfter.exists) {
      await handleTripCompletion(tripId, snapAfter.data()!);
    }
  } catch (e) {
    console.warn(`verifyDeliveryPin[${tripId}]: synchronous settlement warning: ${e}`);
  }

  return { ok: true };
});


// ── Hub Admin Dispute Actions ──────────────────────────────────────────────

/**
 * Callable Function: hubForceCompleteTrip
 *
 * Enforces Hub Staff / Admin RBAC Authorization:
 * - Executes `assertHubStaffOrAdmin(request.auth)` at top of function.
 * - Restricts execution to primary platform owners, super admins, operations admins,
 *   or active Hub staff members in `hub_staff/{email}`.
 * - Atomically force-completes live trip and triggers synchronous settlement.
 */
export const hubForceCompleteTrip = hubAdminOnCall(async (request) => {
  await assertHubStaffOrAdmin(request.auth);
  const adminUid = request.auth!.uid;
  const tripId = String(request.data?.tripId ?? "").trim();
  if (!tripId) throw new HttpsError("invalid-argument", "tripId required.");

  const ref = db().collection("trips").doc(tripId);
  let snapAfterData: any = null;
  await db().runTransaction(async (tx) => {
    const snap = await tx.get(ref);
    if (!snap.exists) throw new HttpsError("not-found", "Trip not found.");
    const data = snap.data()!;
    const currentStatus = String(data.status ?? "");

    if (currentStatus === "COMPLETED") {
      snapAfterData = data;
      return;
    }
    if (!(LIVE_STATUSES as readonly string[]).includes(currentStatus)) {
      throw new HttpsError(
        "failed-precondition",
        `Cannot force complete trip with closed status ${currentStatus}.`
      );
    }

    const assignedDriverId = String(data.driver?.driverId ?? data.driverId ?? "");
    const rejectionsList = Array.isArray(data.rejections) ? data.rejections : [];
    const updatedRejections = assignedDriverId
      ? rejectionsList.map((r: any) =>
          r && r.driverId === assignedDriverId ? { ...r, superseded: true, supersededAt: nowMs() } : r
        )
      : rejectionsList;

    const updates = {
      status: "COMPLETED",
      deliveryPinVerified: true,
      forceCompletedBy: adminUid,
      forceCompletedAt: admin.firestore.FieldValue.serverTimestamp(),
      completedAt: admin.firestore.FieldValue.serverTimestamp(),
      cancellationSource: null,
      cancellationReason: null,
      rejections: updatedRejections,
      statusHistory: admin.firestore.FieldValue.arrayUnion({
        from: currentStatus,
        to: "COMPLETED",
        actor: adminUid,
        role: "hub_admin",
        timestamp: nowMs(),
      }),
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    };
    tx.update(ref, updates);
    snapAfterData = { ...data, ...updates };

    persistTripChangeLogInTx(tx, {
      tripId,
      from: currentStatus,
      to: "COMPLETED",
      actor: adminUid,
      role: "hub_admin",
      timestamp: nowMs(),
    });
  });

  if (snapAfterData?.status === "COMPLETED" && snapAfterData.forceCompletedBy !== adminUid) {
    return { ok: true, alreadyCompleted: true, tripId };
  }

  try {
    if (snapAfterData) {
      await handleTripCompletion(tripId, snapAfterData);
    }
  } catch (e) {
    console.warn(`hubForceCompleteTrip[${tripId}]: synchronous settlement warning: ${e}`);
  }

  return { ok: true, tripId };
});

/** Driver confirms cash collected from customer for waiting time cancellation */
export const confirmCashCancellation = guardedOnCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Drivers must sign in.");
  }
  const driverId = request.auth.uid;
  const tripId = String(request.data?.tripId ?? "");
  const cashCollected = request.data?.cashCollected !== false;
  if (!tripId) throw new HttpsError("invalid-argument", "tripId is required.");

  const ref = db().collection("trips").doc(tripId);

  await db().runTransaction(async (tx) => {
    // 1. ALL READS FIRST
    const snap = await tx.get(ref);
    if (!snap.exists) throw new HttpsError("not-found", "Trip not found.");
    const data = snap.data()!;

    const assignedDriverId = String(data.driver?.driverId ?? data.driverId ?? "");
    if (assignedDriverId !== driverId) {
      throw new HttpsError("permission-denied", "Not your trip.");
    }

    const currentStatus = String(data.status ?? "");
    if (currentStatus === "CANCELLED" && (data.cashSettlementConfirmed === true || data.settlement?.settled === true)) {
      return;
    }
    if (currentStatus !== "CANCELLED_WAITING_CASH_SETTLEMENT") {
      throw new HttpsError(
        "failed-precondition",
        `Cannot confirm cash cancellation for trip in status ${currentStatus}.`
      );
    }

    const customerId = String(data.customerId ?? data.userId ?? "");
    const custWalletRef = customerId ? db().collection("wallets").doc(customerId) : null;
    if (custWalletRef) await tx.get(custWalletRef);
    const driverWalletRef = driverId ? db().collection("wallets").doc(driverId) : null;
    if (driverWalletRef) await tx.get(driverWalletRef);
    const custUserRef = customerId ? db().collection("users").doc(customerId) : null;
    if (custUserRef) await tx.get(custUserRef);

    const fee = Math.max(0, Number(data.pendingCashFee ?? data.paidWaitingFee ?? 0));
    const feeKobo = nairaToKobo(fee);

    // 2. ATOMIC WRITES
    if (cashCollected) {
      tx.update(ref, {
        status: "CANCELLED",
        cashSettlementConfirmed: true,
        cashCollected: true,
        cashSettlementConfirmedAt: admin.firestore.FieldValue.serverTimestamp(),
        pendingCashFee: 0,
        "settlement.cashSettlementConfirmed": true,
        "settlement.settled": true,
        "settlement.settledAt": admin.firestore.FieldValue.serverTimestamp(),
        pingDriverId: null,
        pingExpiresAt: null,
        statusHistory: admin.firestore.FieldValue.arrayUnion({
          from: currentStatus,
          to: "CANCELLED",
          actor: driverId,
          role: "driver",
          reason: "cash_waiting_fee_collected",
          timestamp: nowMs(),
        }),
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      });

      persistTripChangeLogInTx(tx, {
        tripId,
        from: currentStatus,
        to: "CANCELLED",
        actor: driverId,
        role: "driver",
        reason: "cash_waiting_fee_collected",
        timestamp: nowMs(),
      });

      if (fee > 0) {
        persistFinancialAuditLogInTx(tx, {
          tripId,
          type: "waiting_fee_cash_collected",
          accountId: driverId,
          amountNaira: fee,
          amountKobo: feeKobo,
          currency: "NGN",
          actor: driverId,
          role: "driver",
          reason: "cash_waiting_fee_collected",
          timestamp: Date.now(),
          stage: "cancellation",
          invariantsChecked: true,
        });
      }
    } else {
      // Driver reports "Cash Not Collected" -> debit customer wallet (allowing negative balance) and credit driver wallet
      tx.update(ref, {
        status: "CANCELLED",
        cashSettlementConfirmed: false,
        cashCollected: false,
        cashNotCollectedReason: "driver_reported_unpaid",
        cashSettlementConfirmedAt: admin.firestore.FieldValue.serverTimestamp(),
        pendingCashFee: 0,
        "settlement.cashSettlementConfirmed": false,
        "settlement.settled": true,
        "settlement.settledAt": admin.firestore.FieldValue.serverTimestamp(),
        pingDriverId: null,
        pingExpiresAt: null,
        statusHistory: admin.firestore.FieldValue.arrayUnion({
          from: currentStatus,
          to: "CANCELLED",
          actor: driverId,
          role: "driver",
          reason: "cash_waiting_fee_not_collected_debited",
          timestamp: nowMs(),
        }),
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      });

      persistTripChangeLogInTx(tx, {
        tripId,
        from: currentStatus,
        to: "CANCELLED",
        actor: driverId,
        role: "driver",
        reason: "cash_waiting_fee_not_collected_debited",
        timestamp: nowMs(),
      });

      if (fee > 0) {
        if (custWalletRef) {
          tx.set(
            custWalletRef,
            {
              userId: customerId,
              seseCredits: admin.firestore.FieldValue.increment(-fee),
              currency: "NGN",
              updatedAt: admin.firestore.FieldValue.serverTimestamp(),
            },
            { merge: true }
          );

          tx.set(
            custWalletRef.collection("transactions").doc(`${tripId}_unpaid_waiting_fee_debited`),
            {
              type: "waiting_fee_paid",
              role: "customer",
              amountNaira: -fee,
              amountKobo: -feeKobo,
              amount: -feeKobo,
              tripId,
              currency: "NGN",
              note: `Unpaid cash waiting fee debited for trip ${tripId}`,
              createdAt: admin.firestore.FieldValue.serverTimestamp(),
            }
          );
        }

        if (custUserRef) {
          tx.set(
            custUserRef,
            { outstandingNegativeBalance: admin.firestore.FieldValue.increment(fee) },
            { merge: true }
          );
        }

        if (driverWalletRef) {
          tx.set(
            driverWalletRef,
            {
              userId: driverId,
              seseCredits: admin.firestore.FieldValue.increment(fee),
              currency: "NGN",
              updatedAt: admin.firestore.FieldValue.serverTimestamp(),
            },
            { merge: true }
          );

          tx.set(
            driverWalletRef.collection("transactions").doc(`${tripId}_unpaid_waiting_fee_credited`),
            {
              type: "waiting_fee_credited",
              role: "driver",
              amountNaira: fee,
              amountKobo: feeKobo,
              amount: feeKobo,
              tripId,
              currency: "NGN",
              note: `Unpaid cash waiting fee credited for trip ${tripId}`,
              createdAt: admin.firestore.FieldValue.serverTimestamp(),
            }
          );
        }

        if (customerId) {
          persistFinancialAuditLogInTx(tx, {
            tripId,
            type: "waiting_fee_unpaid_debited",
            accountId: customerId,
            amountNaira: -fee,
            amountKobo: -feeKobo,
            currency: "NGN",
            actor: driverId,
            role: "driver",
            reason: "cash_waiting_fee_not_collected",
            timestamp: Date.now(),
            stage: "cancellation",
            invariantsChecked: true,
          });
        }

        persistFinancialAuditLogInTx(tx, {
          tripId,
          type: "waiting_fee_unpaid_credited",
          accountId: driverId,
          amountNaira: fee,
          amountKobo: feeKobo,
          currency: "NGN",
          actor: driverId,
          role: "driver",
          reason: "cash_waiting_fee_not_collected",
          timestamp: Date.now(),
          stage: "cancellation",
          invariantsChecked: true,
        });
      }
    }
  });

  return { ok: true, tripId, cashCollected };
});

/**
 * Callable Function: hubCancelRefundTrip
 *
 * Enforces Hub Staff / Admin RBAC Authorization:
 * - Executes `assertHubStaffOrAdmin(request.auth)` at top of function.
 * - Restricts execution to primary platform owners, super admins, operations admins,
 *   or active Hub staff members in `hub_staff/{email}`.
 * - Cancels trip and refunds customer escrow atomically.
 */
export const hubCancelRefundTrip = hubAdminOnCall(async (request) => {
  await assertHubStaffOrAdmin(request.auth);
  const adminUid = request.auth!.uid;
  const tripId = String(request.data?.tripId ?? "").trim();
  const reason = String(request.data?.reason ?? "Cancelled by Hub admin");
  if (!tripId) throw new HttpsError("invalid-argument", "tripId required.");

  let paidWaitingFee = 0;
  try {
    const tripSnap = await db().collection("trips").doc(tripId).get();
    if (tripSnap.exists) {
      const data = tripSnap.data()!;
      const arrivedAtMs = data.arrivedAt?.toMillis?.() ?? 0;
      const enableWaitingBilling = data.enableWaitingTimeBilling !== false;
      if (arrivedAtMs > 0 && enableWaitingBilling) {
        const elapsedMs = Date.now() - arrivedAtMs;
        const freeWaitMs = 10 * 60 * 1000;
        if (elapsedMs > freeWaitMs) {
          const paidWaitMins = Math.ceil((elapsedMs - freeWaitMs) / (60 * 1000));
          const timeRatePerMin = Number(data.timeRatePerMinute ?? 20);
          paidWaitingFee = Math.max(0, paidWaitMins * timeRatePerMin);
        }
      }
    }
  } catch (_) {}

  const result = await handleTripCancellationSettlement({
    tripId,
    cancelledBy: "hub_admin",
    actorId: adminUid,
    role: "hub_admin",
    reason,
    paidWaitingFee,
  });

  return { ok: true, tripId, alreadyCancelled: result.alreadyCancelled };
});

/**
 * Callable Function: hubManualPinBypass
 *
 * Enforces Hub Staff / Admin RBAC Authorization:
 * - Executes `assertHubStaffOrAdmin(request.auth)` at top of function.
 * - Restricts execution to primary platform owners, super admins, operations admins,
 *   or active Hub staff members in `hub_staff/{email}`.
 * - Manually verifies delivery PIN during support phone verification.
 */
export const hubManualPinBypass = hubAdminOnCall(async (request) => {
  await assertHubStaffOrAdmin(request.auth);
  const adminUid = request.auth!.uid;
  const tripId = String(request.data?.tripId ?? "").trim();
  if (!tripId) throw new HttpsError("invalid-argument", "tripId required.");

  const ref = db().collection("trips").doc(tripId);
  const snap = await ref.get();
  if (!snap.exists) throw new HttpsError("not-found", "Trip not found.");

  await ref.update({
    deliveryPinVerified: true,
    manualPinBypassBy: adminUid,
    manualPinBypassAt: admin.firestore.FieldValue.serverTimestamp(),
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
  });

  return { ok: true, tripId };
});

/**
 * Submit cancellation feedback for a trip.
 *
 * Accepts a structured reason and optional detail from either the customer or
 * driver after a trip is cancelled. Writes to `cancellation_feedback` with a
 * compound doc ID of `{tripId}_{userId}` so first-write wins — idempotent on
 * duplicate submissions.
 */
export const submitCancellationFeedback = guardedOnCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError(
      "unauthenticated",
      "Authentication is required to submit cancellation feedback."
    );
  }
  const userId = request.auth.uid;
  const tripId = String(request.data?.tripId ?? "").trim();
  const role = String(request.data?.role ?? "").trim() as "customer" | "driver";
  const reason = String(request.data?.reason ?? "").trim();
  const detail = String(request.data?.detail ?? "").trim();

  if (!tripId) throw new HttpsError("invalid-argument", "tripId is required.");
  if (role !== "customer" && role !== "driver") {
    throw new HttpsError("invalid-argument", "role must be 'customer' or 'driver'.");
  }
  if (!reason) throw new HttpsError("invalid-argument", "reason is required.");
  if (reason.length > 100) {
    throw new HttpsError("invalid-argument", "reason must be at most 100 characters.");
  }
  if (detail.length > 300) {
    throw new HttpsError("invalid-argument", "detail must be at most 300 characters.");
  }

  const docId = `${tripId}_${userId}`;
  const ref = db().collection("cancellation_feedback").doc(docId);

  try {
    await ref.set(
      {
        tripId,
        userId,
        role,
        reason,
        detail: detail ?? "",
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
      },
      { merge: false }
    );
  } catch (e) {
    console.error(`submitCancellationFeedback[${docId}]: ${e}`);
    throw new HttpsError("internal", "Unable to save feedback.");
  }

  return { ok: true };
});


/**
 * Submit post-trip star rating and update rated user's cumulative profile metrics.
 *
 * Atomically writes to `ratings/{tripId}_{raterId}` and updates:
 * - `users/{ratedUserId}`: totalRatingSum, totalRatingCount, averageRating
 * - `drivers/{ratedUserId}`: (if isRatedUserDriver) totalRatingSum, totalRatingCount, averageRating, rating
 */
export const submitTripRating = guardedOnCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "User must be authenticated.");
  }

  const tripId = String(request.data?.tripId ?? "").trim();
  const raterId = request.auth.uid;
  const ratedUserId = String(request.data?.ratedUserId ?? "").trim();
  const rating = Number(request.data?.rating);
  const comment = String(request.data?.comment ?? "").trim();
  const lowRatingReasons = Array.isArray(request.data?.lowRatingReasons)
    ? request.data.lowRatingReasons.map((r: any) => String(r).trim()).filter(Boolean)
    : [];

  if (!tripId) throw new HttpsError("invalid-argument", "tripId is required.");
  if (!ratedUserId) throw new HttpsError("invalid-argument", "ratedUserId is required.");
  if (raterId === ratedUserId) {
    throw new HttpsError("invalid-argument", "Cannot rate yourself.");
  }
  if (!Number.isInteger(rating) || rating < 1 || rating > 5) {
    throw new HttpsError("invalid-argument", "rating must be an integer between 1 and 5.");
  }
  if (comment.length > 500) {
    throw new HttpsError("invalid-argument", "comment must be at most 500 characters.");
  }

  // Fetch trip to verify caller participation and target user validity
  const tripSnap = await db().collection("trips").doc(tripId).get();
  if (!tripSnap.exists) {
    throw new HttpsError("not-found", "Trip not found.");
  }
  const tripData = tripSnap.data() || {};
  const customerId = String(tripData.customerId ?? tripData.userId ?? "").trim();
  const driverId = String(tripData.driver?.driverId ?? tripData.driverId ?? "").trim();

  const isCallerCustomer = raterId === customerId;
  const isCallerDriver = raterId === driverId;

  if (!isCallerCustomer && !isCallerDriver) {
    throw new HttpsError(
      "permission-denied",
      "You are not a participant in this trip."
    );
  }

  const expectedRatedUserId = isCallerCustomer ? driverId : customerId;
  if (ratedUserId !== expectedRatedUserId) {
    throw new HttpsError(
      "permission-denied",
      "Rated user was not a participant in this trip."
    );
  }

  const isRatedUserDriver = isCallerCustomer;

  const ratingDocId = `${tripId}_${raterId}`;
  const ratingRef = db().collection("ratings").doc(ratingDocId);
  const userRef = db().collection("users").doc(ratedUserId);
  const driverRef = isRatedUserDriver ? db().collection("drivers").doc(ratedUserId) : null;
  const lowRatingRef = rating < 3 ? db().collection("low_rating_reviews").doc(ratingDocId) : null;

  try {
    await db().runTransaction(async (tx) => {
      // 1. ALL READS MUST PRECEDE ALL WRITES in Firestore transactions
      const existing = await tx.get(ratingRef);
      if (existing.exists) {
        return; // Idempotent — no double-counting
      }

      const userSnap = await tx.get(userRef);
      const userData = userSnap.exists ? (userSnap.data() || {}) : {};
      const driverSnap = driverRef ? await tx.get(driverRef) : null;
      const driverData = driverSnap?.exists ? (driverSnap.data() || {}) : {};

      // 2. Compute updated aggregates with rolling 50-trip window (FIFO queue max length 50)
      const currentSum = Number(userData.totalRatingSum || 0);
      const currentCount = Number(userData.totalRatingCount || 0);
      const currentAvg = Number(userData.averageRating || 5.0);

      let uRatingsWindow: number[] = Array.isArray(userData.recentRatings)
        ? [...userData.recentRatings]
        : [];

      // Backwards compatibility fallback if recentRatings array is empty on existing account
      if (uRatingsWindow.length === 0 && currentCount > 0) {
        const seedVal = Math.round(currentAvg) || 5;
        const seedCount = Math.min(currentCount, 50);
        uRatingsWindow = Array(seedCount).fill(seedVal);
      }

      uRatingsWindow.push(rating);
      if (uRatingsWindow.length > 50) {
        uRatingsWindow = uRatingsWindow.slice(-50);
      }

      const uWindowCount = uRatingsWindow.length;
      const uWindowSum = uRatingsWindow.reduce((a, b) => a + b, 0);
      const newAverage = Math.round((uWindowSum / uWindowCount) * 10) / 10;
      const newPercentage = Math.round((uWindowSum / (uWindowCount * 5)) * 100);
      const totalCount = currentCount + 1;
      const totalSum = currentSum + rating;

      // 3. ALL WRITES AFTER ALL READS
      tx.set(ratingRef, {
        ratingId: ratingDocId,
        tripId,
        raterId,
        ratedUserId,
        rating,
        comment,
        lowRatingReasons,
        isLowRating: rating < 3,
        createdAt: admin.firestore.FieldValue.serverTimestamp(),
      });

      tx.set(
        userRef,
        {
          recentRatings: uRatingsWindow,
          totalRatingSum: totalSum,
          totalRatingCount: totalCount,
          averageRating: newAverage,
          ratingPercentage: newPercentage,
        },
        { merge: true }
      );

      // Mirror to drivers/{ratedUserId} if rated party is a driver
      if (driverRef) {
        const dCurrentSum = Number(driverData.totalRatingSum ?? currentSum ?? 0);
        const dCurrentCount = Number(driverData.totalRatingCount ?? currentCount ?? 0);
        const dCurrentAvg = Number(driverData.averageRating ?? currentAvg ?? 5.0);

        let dRatingsWindow: number[] = Array.isArray(driverData.recentRatings)
          ? [...driverData.recentRatings]
          : Array.isArray(userData.recentRatings)
            ? [...userData.recentRatings]
            : [];

        if (dRatingsWindow.length === 0 && dCurrentCount > 0) {
          const seedVal = Math.round(dCurrentAvg) || 5;
          const seedCount = Math.min(dCurrentCount, 50);
          dRatingsWindow = Array(seedCount).fill(seedVal);
        }

        dRatingsWindow.push(rating);
        if (dRatingsWindow.length > 50) {
          dRatingsWindow = dRatingsWindow.slice(-50);
        }

        const dWindowCount = dRatingsWindow.length;
        const dWindowSum = dRatingsWindow.reduce((a, b) => a + b, 0);
        const dNewAverage = Math.round((dWindowSum / dWindowCount) * 10) / 10;
        const dNewPercentage = Math.round((dWindowSum / (dWindowCount * 5)) * 100);
        const dTotalCount = dCurrentCount + 1;
        const dTotalSum = dCurrentSum + rating;

        tx.set(
          driverRef,
          {
            recentRatings: dRatingsWindow,
            totalRatingSum: dTotalSum,
            totalRatingCount: dTotalCount,
            averageRating: dNewAverage,
            rating: dNewAverage,
            ratingPercentage: dNewPercentage,
          },
          { merge: true }
        );
      }

      // Flag and route strictly < 3 star ratings (1 or 2 stars) to Hub review queue
      if (lowRatingRef) {
        const customerName = String(tripData.customerName ?? "").trim();
        const customerPhone = String(tripData.customerPhone ?? "").trim();
        const driverName = String(tripData.driver?.fullName ?? tripData.driverName ?? "").trim();
        const driverPhone = String(tripData.driver?.phoneNumber ?? tripData.driverPhone ?? "").trim();

        tx.set(lowRatingRef, {
          ratingId: ratingDocId,
          tripId,
          sequentialTripId: String(tripData.sequentialId ?? "").trim(),
          rating,
          comment,
          lowRatingReasons,
          raterId,
          raterRole: isCallerCustomer ? "customer" : "driver",
          raterName: isCallerCustomer ? customerName : driverName,
          raterPhone: isCallerCustomer ? customerPhone : driverPhone,
          ratedUserId,
          ratedUserRole: isRatedUserDriver ? "driver" : "customer",
          ratedUserName: isRatedUserDriver
            ? (driverName || String(driverData.fullName ?? userData.fullName ?? "").trim())
            : (customerName || String(userData.fullName ?? "").trim()),
          ratedUserPhone: isRatedUserDriver
            ? (driverPhone || String(driverData.phoneNumber ?? userData.phoneNumber ?? "").trim())
            : (customerPhone || String(userData.phoneNumber ?? "").trim()),
          customerId,
          customerName,
          customerPhone,
          driverId,
          driverName,
          driverPhone,
          serviceType: String(tripData.serviceType ?? "ride"),
          tripStatus: String(tripData.status ?? ""),
          deliveryPinVerified: tripData.deliveryPinVerified === true,
          deliveryPinSkipped: tripData.deliveryPinSkipped === true,
          dropoffApprovalStatus: String(tripData.dropoffApprovalStatus ?? ""),
          pickupAddress: String(tripData.pickupAddress ?? ""),
          dropoffAddress: String(tripData.dropoffAddress ?? ""),
          fareAmount: Number(tripData.fareAmount ?? 0),
          countryCode: String(tripData.countryCode ?? ""),
          reviewStatus: "pending",
          resolutionNote: "",
          reviewedBy: "",
          createdAt: admin.firestore.FieldValue.serverTimestamp(),
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        });
      }
    });

    return { ok: true, ratingDocId };
  } catch (err: any) {
    if (err instanceof HttpsError) throw err;
    console.error(`submitTripRating[${ratingDocId}] error:`, err);
    throw new HttpsError("internal", "Failed to submit rating.");
  }
});

/**
 * Callable: driver skips the 4-digit delivery PIN after the recipient is
 * unreachable for 10 minutes at the drop-off location.
 *
 * This is an escape-hatch designed to prevent drivers from being indefinitely
 * stuck if a recipient cannot be contacted. The driver assumes full liability
 * for the delivery outcome by explicitly confirming the liability warning in
 * the app before this callable is invoked. The trip is marked
 * `deliveryPinSkipped: true` and `deliveryPinVerified: true` so that the
 * normal settlement path can continue — but the audit trail is permanent.
 *
 * Security gates enforced on the server:
 *  1. Caller must be the assigned driver.
 *  2. Trip must be a delivery (serviceType != 'ride').
 *  3. PIN must be required and not yet verified or previously skipped.
 *  4. At least 10 minutes must have elapsed since the trip entered
 *     `IN_PROGRESS` status (using `startedAt` timestamp on the trip doc).
 *
 * Client-side: the driver must confirm a liability warning dialog before
 * calling this function. The server does NOT enforce the dialog — it is a UX
 * gate only. The permanent audit trail is the real safeguard.
 */
export const skipDeliveryPin = guardedOnCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Drivers must sign in.");
  }
  await requireAccountActive(request.auth.uid, "driver");

  const driverId = request.auth.uid;
  const tripId = String(request.data?.tripId ?? "").trim();
  if (!tripId) {
    throw new HttpsError("invalid-argument", "tripId is required.");
  }

  const ref = db().collection("trips").doc(tripId);
  const snap = await ref.get();
  if (!snap.exists) throw new HttpsError("not-found", "Trip not found.");
  const data = snap.data()!;

  // Gate 1: caller must be the assigned driver (supports both nested driver.driverId and flat driverId schemas).
  const assignedDriverId = data.driver?.driverId ?? data.driverId;
  if (assignedDriverId !== driverId) {
    throw new HttpsError("permission-denied", "Not your trip.");
  }

  // Gate 2: delivery trips only.
  const serviceType = String(data.serviceType ?? "ride");
  if (serviceType === "ride") {
    throw new HttpsError(
      "failed-precondition",
      "Passenger trips do not use a delivery PIN."
    );
  }

  // Gate 3: PIN must be required and not already handled.
  if (!data.deliveryPinRequired) {
    throw new HttpsError(
      "failed-precondition",
      "Delivery PIN is not required for this trip."
    );
  }
  if (data.deliveryPinVerified === true || data.deliveryPinSkipped === true) {
    // Idempotent — already completed or skipped.
    return { ok: true, alreadyHandled: true };
  }

  // Gate 4: at least 10 minutes must have passed since the trip started
  // (entered IN_PROGRESS). We use `startedAt` written by advanceTripStatus.
  // If `startedAt` is absent we fall back to `updatedAt` as a conservative
  // proxy — the server can never be tricked into skipping prematurely.
  const skipWaitMs = 10 * 60 * 1000; // 10 minutes
  const startedAtMs: number =
    data.startedAt?.toMillis?.() ??
    data.updatedAt?.toMillis?.() ??
    Date.now();
  const elapsedMs = nowMs() - startedAtMs;
  if (elapsedMs < skipWaitMs) {
    const remainingSec = Math.ceil((skipWaitMs - elapsedMs) / 1000);
    throw new HttpsError(
      "failed-precondition",
      `You can only skip the PIN after waiting 10 minutes. ${remainingSec}s remaining.`
    );
  }

  // All gates passed — mark as skipped with full audit trail.
  await ref.update({
    deliveryPinVerified: true,
    deliveryPinSkipped: true,
    deliveryPinSkippedAt: admin.firestore.FieldValue.serverTimestamp(),
    deliveryPinSkippedBy: driverId,
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
  });

  // Best-effort audit log for operations/dispute review.
  try {
    await db().collection("delivery_pin_skips").add({
      tripId,
      driverId,
      skippedAt: admin.firestore.FieldValue.serverTimestamp(),
      elapsedMs,
    });
  } catch (e) {
    console.warn(`skipDeliveryPin: audit write failed for ${tripId}: ${e}`);
  }

  return { ok: true };
});


/** Records driver arrival timestamp at drop-off for waiting & billing tracking. */
export const recordDropoffArrival = guardedOnCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Drivers must sign in.");
  }
  const { tripId } = request.data ?? {};
  if (!tripId || typeof tripId !== "string") {
    throw new HttpsError("invalid-argument", "tripId required.");
  }
  const ref = db().collection("trips").doc(String(tripId));
  await db().runTransaction(async (tx) => {
    const snap = await tx.get(ref);
    if (!snap.exists) throw new HttpsError("not-found", "Trip not found.");
    const data = snap.data()!;
    const driverId = String(data.driver?.driverId ?? data.driverId ?? "");
    if (driverId !== request.auth!.uid) {
      throw new HttpsError("permission-denied", "Not your trip.");
    }
    if (data.status !== "IN_PROGRESS") return;
    if (!data.dropoffArrivedAt) {
      tx.update(ref, {
        dropoffArrivedAt: admin.firestore.FieldValue.serverTimestamp(),
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      });
    }
  });
  return { ok: true };
});


/**
 * Driver requests customer approval for completing an out-of-range drop-off.
 *
 * Triggered when the driver taps complete while outside the Hub-configured
 * drop-off completion radius. Puts the order in a non-blocking `PENDING`
 * customer approval state and alerts the customer via push and in-app prompt.
 */
export const requestDropoffApproval = guardedOnCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Drivers must sign in.");
  }
  await requireAccountActive(request.auth.uid, "driver");

  const driverId = request.auth.uid;
  const tripId = String(request.data?.tripId ?? "").trim();
  const driverLat = Number(
    request.data?.driverLat ?? request.data?.lat ?? request.data?.latitude ?? 0
  );
  const driverLng = Number(
    request.data?.driverLng ?? request.data?.lng ?? request.data?.longitude ?? 0
  );
  const reason = String(
    request.data?.reason ?? "Driver dropped off at customer's new location"
  ).trim();

  if (!tripId) {
    throw new HttpsError("invalid-argument", "tripId is required.");
  }
  if (!driverLat || !driverLng) {
    throw new HttpsError("invalid-argument", "Valid driver GPS location is required.");
  }

  const ref = db().collection("trips").doc(tripId);
  const snap = await ref.get();
  if (!snap.exists) throw new HttpsError("not-found", "Trip not found.");
  const data = snap.data()!;

  const assignedDriverId = String(data.driver?.driverId ?? data.driverId ?? "");
  if (assignedDriverId !== driverId) {
    throw new HttpsError("permission-denied", "Not your trip.");
  }

  if (data.status !== "IN_PROGRESS" && data.status !== "pending_customer_approval") {
    throw new HttpsError(
      "failed-precondition",
      `Trip must be IN_PROGRESS or pending_customer_approval (currently ${data.status}).`
    );
  }

  const dropoffLat = Number(
    data.dropoff?.lat ?? data.dropoffLocation?.latitude ?? data.dropoffLat ?? 0
  );
  const dropoffLng = Number(
    data.dropoff?.lng ?? data.dropoffLocation?.longitude ?? data.dropoffLng ?? 0
  );
  let distanceM = 0;
  if (dropoffLat !== 0 && dropoffLng !== 0) {
    distanceM = Math.round(haversineKm(driverLat, driverLng, dropoffLat, dropoffLng) * 1000);
  }

  const radiusM = await getDropoffRadiusMeters();

  await ref.update({
    status: "pending_customer_approval",
    dropoffApprovalStatus: "PENDING",
    dropOffConfirmationStatus: "PENDING",
    pendingDropOffConfirmation: true,
    dropoffApprovalRequestedAt: admin.firestore.FieldValue.serverTimestamp(),
    dropoffApprovalDriverLocation: { lat: driverLat, lng: driverLng },
    dropoffApprovalDistanceMeters: distanceM,
    dropoffApprovalReason: reason,
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    statusHistory: admin.firestore.FieldValue.arrayUnion({
      from: String(data.status),
      to: "pending_customer_approval",
      actor: driverId,
      role: "driver",
      action: "request_dropoff_approval",
      distanceMeters: distanceM,
      timestamp: nowMs(),
    }),
  });

  try {
    await db().collection("driver_status").doc(driverId).set(
      {
        activeTripId: tripId,
        activeTripStatus: "pending_customer_approval",
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      },
      { merge: true }
    );
  } catch (err) {
    console.warn(`requestDropoffApproval: driver_status update failed: ${err}`);
  }

  const customerId = String(data.customerId ?? data.userId ?? "");
  if (customerId) {
    const distStr = distanceM >= 1000 ? `${(distanceM / 1000).toFixed(1)}km` : `${distanceM}m`;
    await notifyCustomer(
      customerId,
      tripId,
      "Drop-off Confirmation Required",
      "Confirm driver has dropped off your item at your new location?",
      "dropoff_approval_request",
      {
        tripId,
        type: "dropoff_approval_request",
        drop_off_confirmation: "true",
        distanceMeters: String(distanceM),
        distanceText: distStr,
        fullScreen: "true",
        priority: "high",
        content_available: "true",
        click_action: "FLUTTER_NOTIFICATION_CLICK",
      }
    );
  }

  return { ok: true, pending: true, distanceMeters: distanceM, radiusMeters: radiusM };
});

/**
 * Customer responds to an out-of-range drop-off confirmation request.
 *
 * If approved: the server immediately and securely finalizes and completes the trip,
 * triggers synchronous commission and wallet settlement, and alerts the driver.
 * If rejected: keeps trip in `IN_PROGRESS` and alerts the driver to proceed to destination.
 */
export const respondDropoffApproval = guardedOnCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Authentication required.");
  }
  await requireAccountActive(request.auth.uid);

  const customerId = request.auth.uid;
  const tripId = String(request.data?.tripId ?? "").trim();
  const approved = request.data?.approved === true;
  const isTimeout = request.data?.timeout === true;

  if (!tripId) {
    throw new HttpsError("invalid-argument", "tripId is required.");
  }

  const ref = db().collection("trips").doc(tripId);
  let snapAfterData: admin.firestore.DocumentData | null = null;
  let driverId = "";

  await db().runTransaction(async (tx) => {
    const snap = await tx.get(ref);
    if (!snap.exists) throw new HttpsError("not-found", "Trip not found.");
    const data = snap.data()!;

    const tripCustomerId = String(data.customerId ?? data.userId ?? "");
    if (tripCustomerId !== customerId) {
      throw new HttpsError(
        "permission-denied",
        "Only the customer who ordered this trip can respond to drop-off approval."
      );
    }

    if (data.dropoffApprovalStatus !== "PENDING" && data.status !== "pending_customer_approval") {
      if (data.status === "COMPLETED") {
        return; // Idempotent
      }
      throw new HttpsError("failed-precondition", "No pending drop-off approval request.");
    }

    driverId = String(data.driver?.driverId ?? data.driverId ?? "");

    if (approved) {
      const currentStatus = String(data.status);
      const update: Record<string, unknown> = {
        dropoffApprovalStatus: "APPROVED",
        dropOffConfirmationStatus: "accepted",
        pendingDropOffConfirmation: false,
        dropoffApprovalRespondedAt: admin.firestore.FieldValue.serverTimestamp(),
        status: "COMPLETED",
        completedAt: admin.firestore.FieldValue.serverTimestamp(),
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        cancellationSource: null,
        cancellationReason: null,
        statusHistory: admin.firestore.FieldValue.arrayUnion({
          from: currentStatus,
          to: "COMPLETED",
          actor: customerId,
          role: "customer",
          reason: "remote_customer_dropoff_approved",
          timestamp: nowMs(),
        }),
      };
      tx.update(ref, update);
      snapAfterData = { ...data, ...update };
      persistTripChangeLogInTx(tx, {
        tripId,
        from: currentStatus,
        to: "COMPLETED",
        actor: customerId,
        role: "customer",
        reason: "remote_customer_dropoff_approved",
        timestamp: nowMs(),
      });
    } else {
      const currentStatus = String(data.status);
      const newApprovalStatus = isTimeout ? "EXPIRED" : "REJECTED";
      const dropOffConfirmationStatus = isTimeout ? "expired" : "rejected";
      const reason = isTimeout ? "remote_customer_dropoff_timed_out" : "remote_customer_dropoff_rejected";
      const update: Record<string, unknown> = {
        status: "IN_PROGRESS",
        dropoffApprovalStatus: newApprovalStatus,
        dropOffConfirmationStatus,
        pendingDropOffConfirmation: false,
        dropoffApprovalRespondedAt: admin.firestore.FieldValue.serverTimestamp(),
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        statusHistory: admin.firestore.FieldValue.arrayUnion({
          from: currentStatus,
          to: "IN_PROGRESS",
          actor: customerId,
          role: "customer",
          reason,
          timestamp: nowMs(),
        }),
      };
      tx.update(ref, update);
      snapAfterData = { ...data, ...update };
    }
  });

  if (approved && snapAfterData) {
    try {
      const fromStatus = String((snapAfterData as any)?.statusHistory?.slice(-2)?.[0]?.from ?? "IN_PROGRESS");
      logTripTransition({
        tripId,
        from: fromStatus,
        to: "COMPLETED",
        actor: customerId,
        role: "customer",
        reason: "remote_customer_dropoff_approved",
        timestamp: nowMs(),
      });
    } catch (e) {
      console.warn(`respondDropoffApproval[${tripId}]: logTripTransition warning: ${e}`);
    }

    try {
      await handleTripCompletion(tripId, snapAfterData);
    } catch (e) {
      console.warn(`respondDropoffApproval[${tripId}]: synchronous settlement warning: ${e}`);
    }

    if (driverId) {
      await notifyCustomer(
        driverId,
        tripId,
        "Drop-off Approved",
        "Customer has confirmed drop-off. Trip completed successfully!",
        "dropoff_approved",
        { tripId, type: "dropoff_approved" },
        `driver_${driverId}`
      );
    }
    return { ok: true, approved: true, completed: true };
  } else {
    if (driverId) {
      try {
        await db().collection("driver_status").doc(driverId).set(
          {
            activeTripId: tripId,
            activeTripStatus: "IN_PROGRESS",
            updatedAt: admin.firestore.FieldValue.serverTimestamp(),
          },
          { merge: true }
        );
      } catch (err) {
        console.warn(`respondDropoffApproval: driver_status update failed: ${err}`);
      }
      await notifyCustomer(
        driverId,
        tripId,
        isTimeout ? "Drop-off Confirmation Timed Out" : "Drop-off Confirmation Rejected",
        isTimeout
          ? "Customer did not respond within the time limit. You can re-request confirmation or proceed to the drop-off location."
          : "Customer declined out-of-range drop-off. Please reach the scheduled drop-off location or contact support.",
        isTimeout ? "dropoff_expired" : "dropoff_rejected",
        { tripId, type: isTimeout ? "dropoff_expired" : "dropoff_rejected" },
        `driver_${driverId}`
      );
    }
    return { ok: true, approved: false, completed: false, expired: isTimeout };
  }
});

/** Driver cancels an active pending out-of-range drop-off confirmation request. */
export const cancelDropoffApprovalRequest = guardedOnCall(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Drivers must sign in.");
  }
  const driverId = request.auth.uid;
  const tripId = String(request.data?.tripId ?? "").trim();
  if (!tripId) throw new HttpsError("invalid-argument", "tripId is required.");

  const ref = db().collection("trips").doc(tripId);
  const snap = await ref.get();
  if (!snap.exists) throw new HttpsError("not-found", "Trip not found.");
  const data = snap.data()!;

  const assignedDriverId = String(data.driver?.driverId ?? data.driverId ?? "");
  if (assignedDriverId !== driverId) {
    throw new HttpsError("permission-denied", "Not your trip.");
  }

  if (data.dropoffApprovalStatus === "PENDING" || data.status === "pending_customer_approval") {
    await ref.update({
      status: "IN_PROGRESS",
      dropoffApprovalStatus: null,
      dropOffConfirmationStatus: "none",
      pendingDropOffConfirmation: false,
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    });
    try {
      await db().collection("driver_status").doc(driverId).set(
        {
          activeTripId: tripId,
          activeTripStatus: "IN_PROGRESS",
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );
    } catch (err) {
      console.warn(`cancelDropoffApprovalRequest: driver_status update failed: ${err}`);
    }
  }
  return { ok: true };
});

/**
 * Callable Function: hubReassignTrip
 *
 * Allows Hub staff / admin to re-assign a pending or active order to one or
 * multiple drivers in the area on a first-to-pick basis.
 * Wallet balance enforcement still runs atomically on driver acceptance inside `acceptTrip`.
 */
export const hubReassignTrip = hubAdminOnCall(async (request) => {
  await assertHubStaffOrAdmin(request.auth);
  const adminUid = request.auth!.uid;
  const tripId = String(request.data?.tripId ?? "").trim();
  const rawDriverIds = Array.isArray(request.data?.driverIds) ? request.data.driverIds : [];
  const driverIds: string[] = Array.from(
    new Set(
      rawDriverIds
        .map((id: unknown) => String(id).trim())
        .filter((id: string) => id.length > 0)
    )
  );
  const reason = String(request.data?.reason ?? "Re-assigned by Hub").trim();

  if (!tripId) throw new HttpsError("invalid-argument", "tripId is required.");
  if (driverIds.length === 0) {
    throw new HttpsError("invalid-argument", "Select at least one driver.");
  }
  if (driverIds.length > 50) {
    throw new HttpsError("invalid-argument", "Maximum 50 drivers per dispatch.");
  }

  const ref = db().collection("trips").doc(tripId);
  let tripSnapshotData: admin.firestore.DocumentData | null = null;
  await db().runTransaction(async (tx) => {
    const snap = await tx.get(ref);
    if (!snap.exists) throw new HttpsError("not-found", "Trip not found.");
    const data = snap.data()!;
    const status = String(data.status ?? "").toUpperCase();
    if (status === "COMPLETED" || status.startsWith("CANCELLED")) {
      throw new HttpsError(
        "failed-precondition",
        `Cannot re-assign a ${status} trip.`
      );
    }
    tripSnapshotData = data;
    const prevDriverId = String(data.driverId ?? data.driver?.driverId ?? "").trim();
    if (prevDriverId) {
      tx.set(
        db().collection("driver_status").doc(prevDriverId),
        {
          activeTripId: null,
          activeTripStatus: null,
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        },
        { merge: true }
      );
    }
    tx.update(ref, {
      status: "WAITING_FOR_ACCEPTANCE",
      dispatchTier: null,
      tierExpiresAt: null,
      tier1DriverId: null,
      broadcastReady: false,
      pingDriverId: driverIds[0],
      pingDriverIds: driverIds,
      reassignedPoolDriverIds: driverIds,
      isHubReassignedPool: true,
      pingExpiresAt: nowMs() + 15 * 60 * 1000,
      driver: null,
      driverId: null,
      driverName: null,
      driverPhone: null,
      vehiclePlate: null,
      driverSequentialId: null,
      cancellationSource: null,
      cancellationReason: null,
      reassignedBy: adminUid,
      reassignmentReason: reason,
      reassignedAt: admin.firestore.FieldValue.serverTimestamp(),
      reassignmentCount: admin.firestore.FieldValue.increment(1),
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    });
  });

  const tData = (tripSnapshotData ?? {}) as Record<string, any>;
  const pickupAddress = String(tData.pickupAddress ?? tData.pickup?.address ?? tData.pickup?.name ?? "Pickup location");
  const dropoffAddress = String(tData.dropoffAddress ?? tData.dropoff?.address ?? tData.dropoff?.name ?? "Drop-off location");
  const fareFormatted = String(tData.fareFormatted ?? "");
  const offerTitle = fareFormatted
    ? `New Order • ${fareFormatted}`
    : "New Order Available";
  const offerBody = `Pickup: ${pickupAddress}\nDrop-off: ${dropoffAddress}`;

  await Promise.allSettled(
    driverIds.map((dId) =>
      notifyCustomer(
        dId,
        tripId,
        offerTitle,
        offerBody,
        "new_trip_offer",
        {
          tripId,
          orderId: tripId,
          orderCode: String(tData.orderCode ?? tData.displayOrderId ?? ""),
          type: "new_trip_offer",
          pickupAddress,
          dropoffAddress,
        },
        `driver_${dId}`
      )
    )
  );

  return { ok: true, tripId, dispatchedCount: driverIds.length };
});


