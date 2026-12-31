import * as admin from "firebase-admin";

// DEPLOYMENT CREDENTIAL-PROBE GUARD.
// `admin.initializeApp()` calls google-auth-library, which probes the GCE
// metadata server to detect the project ID when credentials come from
// `gcloud auth application-default login` (stored in
// ~/.config/gcloud/application_default_credentials.json). In that case
// GOOGLE_APPLICATION_CREDENTIALS is NOT set, so the old guard on that var
// never fired — the CLI's 10-second trigger-discovery worker then hung on
// every deploy.
//
// Correct sentinel: GCP runtime environment variables.
//   K_SERVICE     — always set by Cloud Run (2nd-gen Cloud Functions).
//   FUNCTION_NAME — always set by 1st-gen Cloud Functions.
// Neither is present in the Firebase CLI's local trigger-discovery subprocess,
// so suppressing the probe here is safe and has zero effect on cold starts.
if (!process.env.K_SERVICE && !process.env.FUNCTION_NAME) {
  process.env.METADATA_SERVER_DETECTION = "none";
  process.env.CLOUD_SDK_METADATA_SERVER_DISABLE = "true";
}

// Initialize BEFORE importing/re-exporting any module that touches the
// Admin SDK, so trigger discovery (which requires this entry point in an
// isolated worker) never observes an uninitialized default app.
admin.initializeApp();

import { setGlobalOptions } from "firebase-functions/v2";
import { HttpsError } from "firebase-functions/v2/https";

setGlobalOptions({
  region: "us-central1",
  memory: "256MiB",
  timeoutSeconds: 30,
  minInstances: 0,
  maxInstances: 40,
});
import { guardedOnCall } from "./accountGuard";
import { fetchRoute } from "./routing";
import { computeFares } from "./pricing";
import { generateFareToken } from "./fareToken";
import {
  resolveCountryFromCoordinates,
  getCountryMeta,
  getCurrencySymbol,
  getCachedExchangeRates,
  convertCurrencyAmount,
} from "./exchangeRates";

export {
  createTrip,
  onTripCreated,
  sweepTripPings,
  acceptTrip,
  declineTrip,
  updateDriverLocation,
  advanceTripStatus,
  cancelTrip,
  switchTripToCash,
  confirmCashCancellation,
  submitBid,
  rejectBid,
  acceptBid,
  increaseTripFare,
  keepSearchingTrip,
  reassignTrip,
  retryTripDispatch,
  verifyDeliveryPin,
  skipDeliveryPin,
  recordDropoffArrival,
  requestDropoffApproval,
  respondDropoffApproval,
  cancelDropoffApprovalRequest,
  hubForceCompleteTrip,
  hubCancelRefundTrip,
  hubManualPinBypass,
  hubReassignTrip,
  onTripChatMessage,
  submitTripRating,
  submitCancellationFeedback,
} from "./trips";

export {
  createTripShareLink,
  revokeTripShareLink,
  getSharedTrip,
  onTripStatusSyncShares,
} from "./tripShare";

export { getPublicSosAlert } from "./sos/publicSosEndpoint";
export {
  upsertEmergencyContact,
  deleteEmergencyContact,
  respondEmergencyContactRequest,
} from "./sos/emergencyContacts";

export {
  setOrResetGuardianPin,
  verifyAndUnlockGuardianLink,
  parentOverrideGuardianLink,
} from "./family/guardianLock";

export { goOnline, goOffline, hubSetDriverOnlineStatus } from "./driverStatus";

export {
  completeRoadsideDriverSignup,
  submitDriverVerificationDocuments,
} from "./driverOnboardingGrace";

export { updateDriverOnboardingConfig } from "./driverOnboardingConfig";

export {
  evaluateDriverFaceCheck,
  verifyDriverFaceCheck,
} from "./riskFaceCheck";

export { claimWelcomeBonus } from "./welcomeBonuses";

export {
  startDriverReadinessRide,
  saveDriverReadinessPreflight,
  rejectOrExpireDriverReadinessRide,
  advanceDriverReadinessRide,
  resetDriverReadiness,
  markDriverReadinessCompleted,
  updateDriverReadinessConfig,
} from "./driverReadiness";

export {
  sweepAutoOnlineSchedule,
  saveAutoScheduleSettings,
} from "./autoOnlineSchedule";

export {
  getAgoraToken,
  getIceServers,
  onCallCreated,
  onCallUpdated,
  recordCallDuration,
  terminateCall,
  cleanupTripCalls,
} from "./callTokens";

export {
  onTripCompleted,
  onTripCancelled,
} from "./tripSettlement";

export {
  onTripWrittenForDriverHistory,
  backfillDriverTripHistory,
} from "./driverTripHistory";

export {
  initializePayment,
  initializePaystackTopUp,
  verifyPayment,
  paystackWebhook,
  opayWebhook,
  getPaymentGatewayConfigStatus,
} from "./payments";

// NOTE: `onSupportTicketReply` was removed. It was bound to
// `support_tickets/{ticketId}/messages`, a legacy collection nothing writes
// to any more (the app and hub both use `support_chats`), so it was dead code
// reading a collection that no longer exists. It has been replaced by
// `onAgentReplied` in supportBot.ts, which notifies the user on the real
// `support_chats` path.
export { onSupportMessageCreated, onAgentReplied, hubClaimSupportChat } from "./supportBot";

export { deleteAccount } from "./deleteAccount";

export {
  requestReferralCashOut,
  requestReferralWithdrawal,
  resolveBankAccountName,
  approveReferralWithdrawal,
  rejectReferralWithdrawal,
  savePaymentSecretConfig,
  getPaymentSecretStatus,
} from "./referralCashOut";

// Granular targeted push broadcast engine (admin console + inbox).
export { sendTargetedBroadcast } from "./broadcast";

// Google Maps Platform proxy: the only server holder of the web-services
// key. Clients call it for autocomplete/details/geocode/directions — the
// key never ships in client code. See googleMaps.ts for the key-delivery
// and quota-discipline notes.
export { googleMapsProxy } from "./googleMaps";
export { recordMapUsage } from "./mapQuotas";

// Pub/Sub Cloud Billing budget notification alert & emergency circuit breaker.
export { handleBillingBudgetAlert } from "./billingAlert";

// Transaction Security PIN authority (hashed, server-verified) + gates.
// Money callables verify via `requireValidPin` — see transactionPin.ts.
export { setTransactionPin, verifyTransactionPin, resetTransactionPin } from "./transactionPin";

export {
  reviewCustomerVerification,
  reviewDriverVerification,
  hubReviewCustomerPhoto,
  onUserVerificationUpdated,
  onDriverVerificationUpdated,
  onDriverVehicleVerified,
  onUserCreated,
  onDriverCreated,
  onUserUpdated,
  onDriverUpdated,
  onHubStaffCreated,
  onHubStaffUpdated,
} from "./verification";

export {
  onHubDriverReviewAlert,
  onHubCustomerReviewAlert,
  onHubVehicleReviewAlert,
  onHubAgentApplicationAlert,
  onAdminApplicationSubmitted,
  onFamilyLinkWritten,
  onSosAlertWritten,
  onHubLowRatingAlert,
  onHubWithdrawalRequestAlert,
} from "./hubAlerts";

export {
  syncDriverDocumentCompliance,
  sweepDriverDocumentCompliance,
  submitDocumentRenewal,
  hubReviewDocumentRenewal,
  setDriverDocumentOverride,
} from "./documentCompliance";

export { backfillSequentialIds, validateReferralCode, applyReferralCode } from "./sequentialIds";

export {
  lookupAccountForOnboarding,
  sendOnboardingOtp,
  verifyOnboardingOtp,
  adminRegisterUser,
} from "./adminOnboarding";

export { bootstrapHubOwner } from "./hubBootstrap";

export {
  sendTransactionalEmail,
  sendEmailOtp,
  verifyEmailOtp,
} from "./email";

export {
  onTripCompletedSendReceipt,
  sendWeeklyActivityStatements,
  sendTestEmailDocument,
  saveResendSecretConfig,
  getResendSecretStatus,
} from "./emailDocuments";

export {
  checkIdentifierAvailability,
  registerUser,
  updateProfile,
  registerVehicle,
  resubmitVehicle,
  releaseIdentifier,
  releaseVehicle,
  submitDriverOnboarding,
  submitCustomerKyc,
  resolveUnifiedAccount,
  hubFlagOrRevokeVerification,
  hubReviewProfileUpdate,
} from "./uniqueIdentifiers";

export {
  getAiControlCenterConfig,
  saveAiControlCenterConfig,
  getAiVerificationConfigStatus,
  saveAiVerificationConfig,
  onVerificationSubmittedRunAiCheck,
  onCustomerVerificationSubmittedRunAiCheck,
  onVehicleSubmittedRunAiCheck,
} from "./aiVerification";

export {
  syncDailyExchangeRates,
  calibrateWeeklyCountryPricing,
  syncExchangeRatesNow,
  saveExchangeRateApiKey,
} from "./exchangeRates";

interface CalculateFareData {
  pickup: { lat: number; lng: number };
  dropoff: { lat: number; lng: number };
  serviceType: "ride" | "send_item" | "receive_item";
  selectedTiers?: string[];
  countryCode?: string;
  stateOrRegion?: string;
  buyerCurrencyCode?: string;
}

/**
 * Callable Function: calculateFare
 *
 * Enforces Zero-Trust Architecture:
 * 1. Verifies caller authentication.
 * 2. Computes road network distance and travel duration via Google Routes API.
 * 3. Pulls active server-side region pricing rates from Firestore.
 * 4. Computes minimum fare floor, per-km/per-min rates, and multipliers.
 * 5. Generates a signed cryptographic fareToken ensuring zero client-side tampering.
 */
export const calculateFare = guardedOnCall<CalculateFareData>(async (request) => {
  // Zero-Trust Guard: reject unauthenticated callers. The Firebase SDK
  // attaches the verified JWT session as request.auth; absence of it means
  // the caller is not signed in and must never receive authoritative fares.
  if (!request.auth) {
    throw new HttpsError(
      "unauthenticated",
      "You must sign in before calculating fares."
    );
  }
  const uid = request.auth.uid;

  const {
    pickup,
    dropoff,
    serviceType,
    selectedTiers,
    countryCode,
    stateOrRegion,
    buyerCurrencyCode,
  } = request.data ?? {};

  if (
    !pickup ||
    typeof pickup.lat !== "number" ||
    typeof pickup.lng !== "number" ||
    !dropoff ||
    typeof dropoff.lat !== "number" ||
    typeof dropoff.lng !== "number"
  ) {
    throw new HttpsError(
      "invalid-argument",
      "Both pickup and dropoff coordinates ({lat, lng}) are required."
    );
  }

  // Validate coordinate bounds to reject absurd/tampered inputs.
  const isValidCoord = (lat: number, lng: number) =>
    Number.isFinite(lat) &&
    Number.isFinite(lng) &&
    lat >= -90 && lat <= 90 &&
    lng >= -180 && lng <= 180;

  if (
    !isValidCoord(pickup.lat, pickup.lng) ||
    !isValidCoord(dropoff.lat, dropoff.lng)
  ) {
    throw new HttpsError(
      "invalid-argument",
      "Coordinates are outside valid geographic bounds."
    );
  }

  if (!serviceType || !["ride", "send_item", "receive_item"].includes(serviceType)) {
    throw new HttpsError(
      "invalid-argument",
      "Valid serviceType ('ride', 'send_item', or 'receive_item') is required."
    );
  }

  if (
    selectedTiers !== undefined &&
    (!Array.isArray(selectedTiers) ||
      selectedTiers.some((t) => typeof t !== "string" || t.trim().length === 0))
  ) {
    throw new HttpsError(
      "invalid-argument",
      "selectedTiers must be an array of non-empty tier/category ids."
    );
  }

  // 1. Fetch actual road-network route distance and duration
  let distanceKm = 10.0;
  let durationMins = 20.0;

  try {
    const route = await fetchRoute(pickup.lat, pickup.lng, dropoff.lat, dropoff.lng);
    distanceKm = Math.round(route.distanceKm * 10) / 10;
    durationMins = Math.round(route.durationMins);
  } catch (err) {
    // Fallback: approximate crow-flies distance if external routing engine is temporarily unreachable
    const dLat = (dropoff.lat - pickup.lat) * (Math.PI / 180);
    const dLng = (dropoff.lng - pickup.lng) * (Math.PI / 180);
    const a =
      Math.sin(dLat / 2) * Math.sin(dLat / 2) +
      Math.cos(pickup.lat * (Math.PI / 180)) *
        Math.cos(dropoff.lat * (Math.PI / 180)) *
        Math.sin(dLng / 2) *
        Math.sin(dLng / 2);
    const c = 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a));
    const crowKm = 6371 * c;
    distanceKm = Math.max(1.0, Math.round(crowKm * 1.35 * 10) / 10); // 1.35 road winding factor
    durationMins = Math.max(5.0, Math.round((distanceKm / 25) * 60)); // ~25 km/h urban speed
  }

  // 2. Resolve pickup-location country & currency (borderless: pickup pin sets trip currency)
  const resolvedPickupCountry =
    (typeof countryCode === "string" && countryCode.trim()
      ? countryCode.trim().toUpperCase()
      : resolveCountryFromCoordinates(pickup.lat, pickup.lng)) ?? "NG";
  const pickupMeta = getCountryMeta(resolvedPickupCountry);
  const tripCurrencyCode = pickupMeta.currencyCode;
  const tripCurrencySymbol = pickupMeta.currencySymbol;

  // Compute authoritative fares for requested vehicle categories or ride tiers
  const tiers = await computeFares({
    serviceType,
    selectedTiers,
    distanceKm,
    durationMins,
    countryCode: resolvedPickupCountry,
    stateOrRegion: typeof stateOrRegion === "string" ? stateOrRegion : undefined,
  });

  // Cross-border buyer FX conversion (when buyerCurrencyCode != tripCurrencyCode)
  const cleanBuyerCurrency =
    typeof buyerCurrencyCode === "string" && buyerCurrencyCode.trim().length === 3
      ? buyerCurrencyCode.trim().toUpperCase()
      : tripCurrencyCode;
  const buyerCurrencySymbol = getCurrencySymbol(cleanBuyerCurrency);
  let appliedFxRate = 1;
  let enrichedTiers: Array<
    (typeof tiers)[number] & {
      buyerFareAmount?: number;
      buyerFareFormatted?: string;
    }
  > = tiers;

  if (cleanBuyerCurrency !== tripCurrencyCode) {
    try {
      const usdRates = await getCachedExchangeRates();
      const probe = convertCurrencyAmount(
        1,
        tripCurrencyCode,
        cleanBuyerCurrency,
        usdRates
      );
      appliedFxRate = probe.appliedFxRate;
      enrichedTiers = tiers.map((t) => {
        const conv = convertCurrencyAmount(
          t.fareAmount,
          tripCurrencyCode,
          cleanBuyerCurrency,
          usdRates
        );
        return {
          ...t,
          buyerFareAmount: conv.convertedAmount,
          buyerFareFormatted: `${buyerCurrencySymbol}${conv.convertedAmount.toLocaleString("en-US", { minimumFractionDigits: conv.convertedAmount % 1 === 0 ? 0 : 2, maximumFractionDigits: 2 })}`,
        };
      });
    } catch (fxErr) {
      console.warn("calculateFare FX conversion fallback to local currency:", fxErr);
    }
  }

  // 3. Generate signed tamper-proof fare token
  const fareToken = generateFareToken({
    uid,
    serviceType,
    pickup,
    dropoff,
    distanceKm,
    durationMins,
    tiers: tiers.map((t) => ({ tierId: t.tierId, fareAmount: t.fareAmount })),
    timestamp: Date.now(),
  });

  return {
    distanceKm,
    durationMins,
    tripCountryCode: resolvedPickupCountry,
    tripCurrencyCode,
    tripCurrencySymbol,
    buyerCurrencyCode: cleanBuyerCurrency,
    buyerCurrencySymbol,
    appliedFxRate,
    tiers: enrichedTiers,
    fareToken,
  };
});

// ── Peer-to-Peer Request Address (Dual App-Ring + Public Web Pin) ────────────
export {
  createPendingPinRequest,
  retryPendingPinRequest,
  getPublicPinRequest,
  confirmPublicPinRequest,
  onPinRequestAccepted,
  expirePendingPinRequests,
} from "./pinRequests";
