import { describe, it } from "node:test";
import assert from "node:assert/strict";
import {
  DEFAULT_AI_VERIFICATION_CONFIG,
  detectPendingSubmission,
  enforceAiVerificationGuardrails,
  extractFirebaseStorageRef,
  formatVerifierTag,
  AiModelRawOutput,
} from "../aiVerification";

function makePassingModelOutput(overrides?: Partial<AiModelRawOutput>): AiModelRawOutput {
  return {
    decision: "AUTO_APPROVE",
    overallConfidence: 0.96,
    checks: {
      faceMatch: { passed: true, confidence: 0.95, note: "Clear face match" },
      nameMatch: { passed: true, confidence: 0.98, note: "Exact name match" },
      dobAndNinMatch: { passed: true, confidence: 0.97, note: "DOB & NIN match" },
      vehicleAndPlateMatch: { passed: true, confidence: 0.94, note: "Plate matches" },
      documentLegibilityAndAuthenticity: {
        passed: true,
        confidence: 0.96,
        note: "Sharp authentic document",
      },
      notExpired: {
        passed: true,
        detectedExpiryDate: "2028-05-10",
        note: "Valid until 2028",
      },
    },
    humanReviewReasons: [],
    ...(overrides ?? {}),
  };
}

describe("AI First-Pass KYC Verification Pipeline (Approve-or-Escalate, Never Auto-Reject)", () => {
  it("auto-approves when all checks pass above confidence thresholds and documents are valid", () => {
    const report = enforceAiVerificationGuardrails({
      config: DEFAULT_AI_VERIFICATION_CONFIG,
      submissionKind: "initial_kyc",
      isDriver: true,
      modelOutput: makePassingModelOutput(),
      missingOrUnreadableImages: [],
      submittedExpiryDates: [{ label: "Driver License", isoDate: "2028-05-10" }],
      todayIso: "2026-12-06",
      submissionHash: "hash_pass_1",
    });

    assert.equal(report.decision, "AUTO_APPROVE");
    assert.equal(report.status, "auto_approved");
    assert.equal(report.humanReviewReasons.length, 0);
  });

  it("NEVER auto-rejects: coerces model REJECT or low confidence to ESCALATE_TO_HUMAN", () => {
    const report = enforceAiVerificationGuardrails({
      config: DEFAULT_AI_VERIFICATION_CONFIG,
      submissionKind: "initial_kyc",
      isDriver: true,
      modelOutput: makePassingModelOutput({
        decision: "REJECT",
        overallConfidence: 0.82,
        humanReviewReasons: ["Name mismatch: form says 'Micheal', ID says 'Michael'"],
      }),
      missingOrUnreadableImages: [],
      submittedExpiryDates: [],
      todayIso: "2026-12-06",
      submissionHash: "hash_esc_1",
    });

    assert.equal(report.decision, "ESCALATE_TO_HUMAN");
    assert.equal(report.status, "needs_human_review");
    assert.ok(
      report.humanReviewReasons.some((r) => r.includes("Name mismatch")),
      "Must preserve human review reason"
    );
  });

  it("forces ESCALATE_TO_HUMAN when kill-switch autoApproveEnabled is false", () => {
    const report = enforceAiVerificationGuardrails({
      config: { ...DEFAULT_AI_VERIFICATION_CONFIG, autoApproveEnabled: false },
      submissionKind: "initial_kyc",
      isDriver: false,
      modelOutput: makePassingModelOutput(),
      missingOrUnreadableImages: [],
      submittedExpiryDates: [],
      todayIso: "2026-12-06",
      submissionHash: "hash_killswitch",
    });

    assert.equal(report.decision, "ESCALATE_TO_HUMAN");
    assert.equal(report.status, "needs_human_review");
    assert.ok(
      report.humanReviewReasons.some((r) => r.toLowerCase().includes("disabled"))
    );
  });

  it("forces ESCALATE_TO_HUMAN when any single check is below 0.85 or fails", () => {
    const output = makePassingModelOutput();
    output.checks!.faceMatch = {
      passed: true,
      confidence: 0.78,
      note: "Slightly dim selfie",
    };

    const report = enforceAiVerificationGuardrails({
      config: DEFAULT_AI_VERIFICATION_CONFIG,
      submissionKind: "initial_kyc",
      isDriver: true,
      modelOutput: output,
      missingOrUnreadableImages: [],
      submittedExpiryDates: [],
      todayIso: "2026-12-06",
      submissionHash: "hash_low_check",
    });

    assert.equal(report.decision, "ESCALATE_TO_HUMAN");
    assert.ok(report.humanReviewReasons.some((r) => r.includes("faceMatch")));
  });

  it("forces ESCALATE_TO_HUMAN when detected or submitted expiry date is <= today", () => {
    const output = makePassingModelOutput();
    output.checks!.notExpired = {
      passed: true,
      detectedExpiryDate: "2026-12-06", // expires today!
      note: "Expires today",
    };

    const report = enforceAiVerificationGuardrails({
      config: DEFAULT_AI_VERIFICATION_CONFIG,
      submissionKind: "document_renewal",
      isDriver: true,
      modelOutput: output,
      missingOrUnreadableImages: [],
      submittedExpiryDates: [],
      todayIso: "2026-12-06",
      submissionHash: "hash_expired",
    });

    assert.equal(report.decision, "ESCALATE_TO_HUMAN");
    assert.ok(report.humanReviewReasons.some((r) => r.includes("2026-12-06")));
  });

  it("detects initial_kyc, profile_update, and document_renewal with deterministic deduplication hashes", () => {
    const kycSub = detectPendingSubmission("drivers", "drv1", {
      verificationStatus: "pending_review",
      firstName: "John",
      lastName: "Doe",
      selfieUrl: "https://example.com/selfie.jpg",
      idFrontUrl: "https://example.com/id.jpg",
    });
    assert.ok(kycSub);
    assert.equal(kycSub!.kind, "initial_kyc");

    // Identical input produces identical hash (loop guard)
    const kycSub2 = detectPendingSubmission("drivers", "drv1", {
      verificationStatus: "pending_review",
      firstName: "John",
      lastName: "Doe",
      selfieUrl: "https://example.com/selfie.jpg",
      idFrontUrl: "https://example.com/id.jpg",
    });
    assert.equal(kycSub!.submissionHash, kycSub2!.submissionHash);

    const profileSub = detectPendingSubmission("users", "usr1", {
      verificationStatus: "approved",
      isPendingProfileUpdate: true,
      pendingProfileUpdates: { fullName: "Micheal Bamiduro" },
      photoUrl: "https://example.com/selfie.jpg",
    });
    assert.ok(profileSub);
    assert.equal(profileSub!.kind, "profile_update");

    const renewalSub = detectPendingSubmission("drivers", "drv1", {
      verificationStatus: "approved",
      pendingDocumentRenewals: {
        driver_license: {
          status: "pending_review",
          slotLabel: "Driver License",
          documentUrl: "https://example.com/license.jpg",
          proposedExpiresAt: "2028-01-01",
        },
      },
    });
    assert.ok(renewalSub);
    assert.equal(renewalSub!.kind, "document_renewal");
    assert.deepEqual(renewalSub!.renewalKeys, ["driver_license"]);

    // Escalated pending_human_review must NOT re-trigger AI pipeline
    const escalatedDriver = detectPendingSubmission("drivers", "drv_esc", {
      verificationStatus: "pending_human_review",
      profileStatus: "pending_human_review",
      firstName: "John",
      lastName: "Doe",
      selfieUrl: "https://example.com/selfie.jpg",
      idFrontUrl: "https://example.com/id.jpg",
    });
    assert.equal(escalatedDriver, null);
  });

  it("handles fresh driver Step 2 identity submission without vehicle docs, extracts Storage URLs, and formats verifiedBy tag", () => {
    const driverStep2 = detectPendingSubmission("drivers", "drv_fresh", {
      verificationStatus: "pending",
      firstName: "Tunde",
      lastName: "Bakare",
      dateOfBirth: "1994-03-15",
      selfieUrl: "gs://sese-ride.firebasestorage.app/driver_kyc/drv_fresh/selfie.jpg",
      idFrontUrl:
        "https://firebasestorage.googleapis.com/v0/b/sese-ride.firebasestorage.app/o/driver_kyc%2Fdrv_fresh%2Fid.jpg?alt=media&token=abc",
    });
    assert.ok(driverStep2);
    assert.equal(driverStep2!.hasVehicleEvidence, false);

    // Driver Step 2 without a vehicle should AUTO_APPROVE identity even if vehicleAndPlateMatch wasn't evaluated
    const modelNoVehicle = makePassingModelOutput();
    modelNoVehicle.checks!.vehicleAndPlateMatch = {
      passed: false,
      confidence: 0,
      note: "No vehicle registered yet",
    };
    const report = enforceAiVerificationGuardrails({
      config: DEFAULT_AI_VERIFICATION_CONFIG,
      submissionKind: "initial_kyc",
      isDriver: true,
      hasVehicleEvidence: false,
      modelOutput: modelNoVehicle,
      missingOrUnreadableImages: [],
      submittedExpiryDates: [],
      todayIso: "2026-12-08",
      submissionHash: driverStep2!.submissionHash,
    });
    assert.equal(report.decision, "AUTO_APPROVE");
    assert.equal(formatVerifierTag(report.model), "ai_gemini_3_5_flash_lite");

    assert.deepEqual(
      extractFirebaseStorageRef(
        "gs://sese-ride.firebasestorage.app/driver_kyc/drv_fresh/selfie.jpg"
      ),
      { bucket: "sese-ride.firebasestorage.app", path: "driver_kyc/drv_fresh/selfie.jpg" }
    );
    assert.deepEqual(
      extractFirebaseStorageRef(
        "https://firebasestorage.googleapis.com/v0/b/sese-ride.firebasestorage.app/o/driver_kyc%2Fdrv_fresh%2Fid.jpg?alt=media&token=abc"
      ),
      { bucket: "sese-ride.firebasestorage.app", path: "driver_kyc/drv_fresh/id.jpg" }
    );
  });
});
