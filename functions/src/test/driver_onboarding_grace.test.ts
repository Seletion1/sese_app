import { describe, it } from "node:test";
import assert from "node:assert/strict";
import {
  DEFAULT_DRIVER_TIMEZONE,
  PROFILE_INCOMPLETE_ACCEPT_BLOCKED,
  REVIEW_GRACE_DURATION_MS,
  buildFirstOrderGracePatch,
  computeAiEscalationGraceTransition,
  computeNextLocalMidnightUtc,
  evaluateDriverOrderAcceptanceEligibility,
  isDriverAllowedOnlineBypass,
  isValidIanaTimezone,
  resolveDriverTimezone,
} from "../driverOnboardingGrace";
import {
  DEFAULT_AI_VERIFICATION_CONFIG,
  detectPendingSubmission,
  enforceAiVerificationGuardrails,
  AiModelRawOutput,
} from "../aiVerification";

function makePassingAiOutput(overrides?: Partial<AiModelRawOutput>): AiModelRawOutput {
  return {
    decision: "AUTO_APPROVE",
    overallConfidence: 0.96,
    checks: {
      faceMatch: { passed: true, confidence: 0.95, note: "Face matches" },
      nameMatch: { passed: true, confidence: 0.97, note: "First & last name match" },
      dobAndNinMatch: { passed: true, confidence: 0.96, note: "DOB and NIN match" },
      vehicleAndPlateMatch: {
        passed: true,
        confidence: 0.95,
        note: "Manual plate matches front & back vehicle photos",
      },
      documentLegibilityAndAuthenticity: {
        passed: true,
        confidence: 0.95,
        note: "Clear, sharp, authentic documents",
      },
      notExpired: {
        passed: true,
        detectedExpiryDate: "2029-01-01",
        note: "Valid until 2029",
      },
    },
    humanReviewReasons: [],
    ...(overrides ?? {}),
  };
}

describe("Fast Roadside Driver Onboarding & Grace State Machine", () => {
  it("validates IANA timezones and falls back to Africa/Lagos", () => {
    assert.equal(isValidIanaTimezone("Africa/Lagos"), true);
    assert.equal(isValidIanaTimezone("America/New_York"), true);
    assert.equal(isValidIanaTimezone("UTC"), true);
    assert.equal(isValidIanaTimezone("Mars/Olympus_Mons"), false);
    assert.equal(isValidIanaTimezone(""), false);
    assert.equal(isValidIanaTimezone(null), false);

    assert.equal(resolveDriverTimezone("America/New_York"), "America/New_York");
    assert.equal(resolveDriverTimezone("Invalid/Zone"), DEFAULT_DRIVER_TIMEZONE);
  });

  it("computes exact next 00:00 local midnight in Africa/Lagos (UTC+1) and across DST", () => {
    // 2026-12-20 14:30 WAT (UTC+1) = 2026-12-20T13:30:00.000Z
    // Next 00:00 WAT = 2026-12-21 00:00 WAT = 2026-12-20T23:00:00.000Z
    const lagosAfternoon = new Date("2026-12-20T13:30:00.000Z");
    const lagosMidnight = computeNextLocalMidnightUtc(lagosAfternoon, "Africa/Lagos");
    assert.equal(lagosMidnight.toISOString(), "2026-12-20T23:00:00.000Z");

    // 2026-12-20 23:59:30 WAT (UTC+1) = 2026-12-20T22:59:30.000Z
    // Next 00:00 WAT is 30 seconds later = 2026-12-20T23:00:00.000Z
    const lagosJustBeforeMidnight = new Date("2026-12-20T22:59:30.000Z");
    assert.equal(
      computeNextLocalMidnightUtc(lagosJustBeforeMidnight, "Africa/Lagos").toISOString(),
      "2026-12-20T23:00:00.000Z"
    );

    // 2026-12-21 00:00:00 WAT = 2026-12-20T23:00:00.000Z
    // Next 00:00 WAT is 24h later = 2026-12-21T23:00:00.000Z
    const lagosAtMidnight = new Date("2026-12-20T23:00:00.000Z");
    assert.equal(
      computeNextLocalMidnightUtc(lagosAtMidnight, "Africa/Lagos").toISOString(),
      "2026-12-21T23:00:00.000Z"
    );

    // DST spring-forward day in America/New_York: 2026-03-08 (clocks jump 02:00 -> 03:00 EDT = UTC-4)
    // At 2026-03-08 01:30 EST (UTC-5) = 2026-03-08T06:30:00.000Z
    // Next local midnight is 2026-03-09 00:00 EDT (UTC-4) = 2026-03-09T04:00:00.000Z
    const nySpringForward = new Date("2026-03-08T06:30:00.000Z");
    assert.equal(
      computeNextLocalMidnightUtc(nySpringForward, "America/New_York").toISOString(),
      "2026-03-09T04:00:00.000Z"
    );
  });

  it("keeps clock unstarted before 1st order, triggers 00:00 midnight cutoff on 1st order, and blocks after 00:00", () => {
    // 1. Fresh roadside signup: unverified_grace, firstOrderAcceptedAt = null
    const freshDriver = {
      verificationStatus: "unverified_grace",
      timezone: "Africa/Lagos",
      firstOrderAcceptedAt: null,
      initialGraceExpiresAt: null,
      reviewGraceGranted: false,
      reviewGraceExpiresAt: null,
      roadsideOnboardingCompleted: true,
    };

    assert.equal(isDriverAllowedOnlineBypass(freshDriver), true);

    const beforeFirstOrder = evaluateDriverOrderAcceptanceEligibility(
      freshDriver,
      Date.parse("2026-12-20T13:30:00.000Z")
    );
    assert.equal(beforeFirstOrder.allowed, true);
    assert.equal(beforeFirstOrder.isInGrace, true);
    assert.equal(beforeFirstOrder.shouldStartInitialGraceClock, true);
    assert.equal(beforeFirstOrder.activeGraceType, "initial_pre_first_order");

    // 2. First accepted order stamps firstOrderAcceptedAt + initialGraceExpiresAt = next 00:00 WAT
    const firstOrderTime = new Date("2026-12-20T13:30:00.000Z");
    const gracePatch = buildFirstOrderGracePatch(freshDriver, firstOrderTime);
    assert.equal(gracePatch.timezone, "Africa/Lagos");
    assert.equal(
      gracePatch.initialGraceExpiresAt.toDate().toISOString(),
      "2026-12-20T23:00:00.000Z"
    );

    const afterFirstOrderDriver = {
      ...freshDriver,
      firstOrderAcceptedAt: gracePatch.firstOrderAcceptedAt,
      initialGraceExpiresAt: gracePatch.initialGraceExpiresAt,
    };

    // 3. Before 00:00 WAT (23:59:59 WAT = 22:59:59Z) -> still allowed, does NOT re-start clock
    const beforeMidnight = evaluateDriverOrderAcceptanceEligibility(
      afterFirstOrderDriver,
      Date.parse("2026-12-20T22:59:59.000Z")
    );
    assert.equal(beforeMidnight.allowed, true);
    assert.equal(beforeMidnight.isInGrace, true);
    assert.equal(beforeMidnight.shouldStartInitialGraceClock, false);
    assert.equal(beforeMidnight.activeGraceType, "initial_midnight");

    // 4. At/after 00:00 WAT (23:00:00Z) -> Accept Order BLOCKED server-side with structured code,
    //    while going online remains allowed!
    const atMidnight = evaluateDriverOrderAcceptanceEligibility(
      afterFirstOrderDriver,
      Date.parse("2026-12-20T23:00:00.000Z")
    );
    assert.equal(atMidnight.allowed, false);
    assert.equal(atMidnight.errorCode, PROFILE_INCOMPLETE_ACCEPT_BLOCKED);
    assert.equal(isDriverAllowedOnlineBypass(afterFirstOrderDriver), true);
  });

  it("grants ONE-TIME 24h review grace on 1st AI escalation and NEVER grants a 2nd 24h grace after human rejection", () => {
    const t0 = Date.parse("2026-12-21T08:00:00.000Z");

    // 1. First full document submission -> AI escalates -> reviewGraceGranted flips false -> true
    const firstEscalation = computeAiEscalationGraceTransition(
      {
        verificationStatus: "pending_review",
        reviewGraceGranted: false,
      },
      t0
    );
    assert.equal(firstEscalation.verificationStatus, "under_review_grace");
    assert.equal(firstEscalation.reviewGraceGranted, true);
    assert.equal(firstEscalation.grantedNewReviewGrace, true);
    assert.equal(firstEscalation.reviewGraceExpiresAtMs, t0 + REVIEW_GRACE_DURATION_MS);

    // During 24h review grace -> driver can keep accepting orders
    const underReviewDriver = {
      verificationStatus: "under_review_grace",
      reviewGraceGranted: true,
      reviewGraceExpiresAt: firstEscalation.reviewGraceExpiresAtMs,
    };
    const within24h = evaluateDriverOrderAcceptanceEligibility(
      underReviewDriver,
      t0 + 12 * 60 * 60 * 1000
    );
    assert.equal(within24h.allowed, true);
    assert.equal(within24h.activeGraceType, "review_24h");

    // After 24h expires -> Accept Order blocked
    const after24h = evaluateDriverOrderAcceptanceEligibility(
      underReviewDriver,
      t0 + REVIEW_GRACE_DURATION_MS
    );
    assert.equal(after24h.allowed, false);
    assert.equal(after24h.errorCode, PROFILE_INCOMPLETE_ACCEPT_BLOCKED);

    // 2. Human Hub Admin rejects -> verificationStatus = 'rejected_awaiting_approval',
    //    grace cleared immediately, reviewGraceGranted stays true!
    const rejectedDriver = {
      verificationStatus: "rejected_awaiting_approval",
      rejectionReason: "NIN slip photo is blurry",
      reviewGraceGranted: true,
      reviewGraceExpiresAt: null,
      initialGraceExpiresAt: null,
    };
    const whileRejected = evaluateDriverOrderAcceptanceEligibility(
      rejectedDriver,
      t0 + 1 * 60 * 60 * 1000
    );
    assert.equal(whileRejected.allowed, false);
    assert.equal(whileRejected.errorCode, PROFILE_INCOMPLETE_ACCEPT_BLOCKED);
    assert.equal(isDriverAllowedOnlineBypass(rejectedDriver), true);

    // 3. Resubmission after human rejection -> AI escalates again -> NO second 24h grace!
    const secondEscalation = computeAiEscalationGraceTransition(
      {
        verificationStatus: "pending_review",
        reviewGraceGranted: true, // One-time latch preserved!
      },
      t0 + 2 * 60 * 60 * 1000
    );
    assert.equal(secondEscalation.verificationStatus, "human_review_pending");
    assert.equal(secondEscalation.reviewGraceGranted, true);
    assert.equal(secondEscalation.grantedNewReviewGrace, false);
    assert.equal(secondEscalation.reviewGraceExpiresAtMs, null);

    // Driver in human_review_pending waits for human approval before accepting orders
    const waitingHuman = evaluateDriverOrderAcceptanceEligibility(
      {
        verificationStatus: "human_review_pending",
        reviewGraceGranted: true,
        reviewGraceExpiresAt: null,
      },
      t0 + 2 * 60 * 60 * 1000
    );
    assert.equal(waitingHuman.allowed, false);
    assert.equal(waitingHuman.errorCode, PROFILE_INCOMPLETE_ACCEPT_BLOCKED);
  });

  it("AI auto-approves clean 1st/2nd attempt (including front/back plate photos) and NEVER rejects on mismatch", () => {
    // Detect roadside driver submission with front & back vehicle/plate photos
    const sub = detectPendingSubmission("drivers", "drv_roadside_1", {
      verificationStatus: "pending_review",
      firstName: "Chidi",
      lastName: "Okafor",
      dateOfBirth: "1992-07-14",
      nationalIdentificationNumber: "12345678901",
      plateNumber: "LSD456XY",
      selfieUrl: "https://example.com/selfie.jpg",
      idFrontUrl: "https://example.com/nin.jpg",
      vehicleFrontPhotoUrl: "https://example.com/front.jpg",
      vehicleBackPhotoUrl: "https://example.com/back.jpg",
      aiAttemptCount: 1, // 2nd attempt after previous escalation/rejection
      rejectionReason: "Plate photo was blurry",
    });

    assert.ok(sub);
    assert.equal(sub!.kind, "initial_kyc");
    assert.equal(sub!.hasVehicleEvidence, true);
    assert.ok(
      sub!.imageEntries.some((i) => i.label === "Vehicle Front / Plate Photo"),
      "Must include Vehicle Front / Plate Photo for AI plate matching"
    );
    assert.ok(
      sub!.imageEntries.some((i) => i.label === "Vehicle Back / Plate Photo"),
      "Must include Vehicle Back / Plate Photo for AI plate matching"
    );
    assert.equal(sub!.fields.priorAiAttemptCount, "1");

    // Clean 2nd attempt -> AUTO_APPROVE
    const cleanReport = enforceAiVerificationGuardrails({
      config: DEFAULT_AI_VERIFICATION_CONFIG,
      submissionKind: "initial_kyc",
      isDriver: true,
      hasVehicleEvidence: true,
      modelOutput: makePassingAiOutput(),
      missingOrUnreadableImages: [],
      submittedExpiryDates: [],
      todayIso: "2026-12-20",
      submissionHash: sub!.submissionHash,
    });
    assert.equal(cleanReport.decision, "AUTO_APPROVE");
    assert.equal(cleanReport.humanReviewReasons.length, 0);

    // Plate mismatch -> AI NEVER rejects; escalates with exact flagged issue
    const mismatchOutput = makePassingAiOutput({
      decision: "REJECT", // even if model tries to reject, guardrail forces ESCALATE_TO_HUMAN
      humanReviewReasons: ["Plate number mismatch: typed LSD456XY vs photo KJA999AA"],
    });
    mismatchOutput.checks!.vehicleAndPlateMatch = {
      passed: false,
      confidence: 0.92,
      note: "Manual plate LSD456XY does not match front/back plate KJA999AA",
    };
    const escalatedReport = enforceAiVerificationGuardrails({
      config: DEFAULT_AI_VERIFICATION_CONFIG,
      submissionKind: "initial_kyc",
      isDriver: true,
      hasVehicleEvidence: true,
      modelOutput: mismatchOutput,
      missingOrUnreadableImages: [],
      submittedExpiryDates: [],
      todayIso: "2026-12-20",
      submissionHash: sub!.submissionHash,
    });
    assert.equal(escalatedReport.decision, "ESCALATE_TO_HUMAN");
    assert.ok(
      escalatedReport.humanReviewReasons.some((r) => r.includes("Plate number mismatch"))
    );

    // Non-pending grace/escalated/rejected statuses must NOT re-trigger AI loop
    for (const status of [
      "unverified_grace",
      "under_review_grace",
      "human_review_pending",
      "rejected_awaiting_approval",
    ]) {
      const skipped = detectPendingSubmission("drivers", "drv_loop_guard", {
        verificationStatus: status,
        firstName: "Chidi",
        lastName: "Okafor",
        selfieUrl: "https://example.com/selfie.jpg",
        idFrontUrl: "https://example.com/nin.jpg",
      });
      assert.equal(skipped, null, `Status '${status}' must not re-trigger AI loop`);
    }
  });

  it("allows verified drivers full access with no grace restrictions", () => {
    const verifiedDriver = {
      verificationStatus: "verified",
      isProfileVerified: true,
      initialGraceExpiresAt: null,
      reviewGraceExpiresAt: null,
    };
    const res = evaluateDriverOrderAcceptanceEligibility(verifiedDriver, Date.now());
    assert.equal(res.allowed, true);
    assert.equal(res.isVerified, true);
    assert.equal(res.isInGrace, false);
    assert.equal(res.shouldStartInitialGraceClock, false);
  });
});
