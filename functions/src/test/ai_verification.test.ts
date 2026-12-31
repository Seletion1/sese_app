import { describe, it } from "node:test";
import assert from "node:assert/strict";
import {
  DEFAULT_AI_VERIFICATION_CONFIG,
  detectPendingSubmission,
  detectPendingVehicleSubmission,
  enforceAiVerificationGuardrails,
  extractFirebaseStorageRef,
  formatVerifierTag,
  AiModelRawOutput,
} from "../aiVerification";
import { DEFAULT_DRIVER_ONBOARDING_CONFIG } from "../driverOnboardingConfig";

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
    assert.equal(formatVerifierTag(report.model), "ai_gemini_2_5_flash_lite");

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

  it("auto-approves Driver Profile personal-only front ID submission (no selfie, no vehicle) and respects Hub switches", () => {
    const personalOnly = detectPendingSubmission(
      "drivers",
      "drv_personal_only",
      {
        verificationStatus: "pending_review",
        firstName: "Amina",
        lastName: "Yusuf",
        dateOfBirth: "1995-01-01",
        idType: "NIN",
        idNumber: "12345678901",
        idFrontUrl: "https://example.com/id_front.jpg",
      },
      [],
      DEFAULT_DRIVER_ONBOARDING_CONFIG
    );
    assert.ok(personalOnly);
    assert.equal(personalOnly!.hasSelfieImage, false);
    assert.equal(personalOnly!.hasVehicleEvidence, false);
    assert.equal(
      personalOnly!.imageEntries.some((i) => i.required && !i.url),
      false
    );

    const modelNoSelfie = makePassingModelOutput();
    modelNoSelfie.checks!.faceMatch = { passed: false, confidence: 0, note: "No selfie" };
    const autoApproved = enforceAiVerificationGuardrails({
      config: DEFAULT_AI_VERIFICATION_CONFIG,
      submissionKind: "initial_kyc",
      isDriver: true,
      hasVehicleEvidence: false,
      hasSelfieImage: false,
      modelOutput: modelNoSelfie,
      missingOrUnreadableImages: [],
      submittedExpiryDates: [],
      todayIso: "2026-12-31",
      submissionHash: personalOnly!.submissionHash,
    });
    assert.equal(autoApproved.decision, "AUTO_APPROVE");

    // Turning requireIdBackPhoto ON flags missing back photo
    const withBackRequired = detectPendingSubmission(
      "drivers",
      "drv_personal_only",
      {
        verificationStatus: "pending_review",
        firstName: "Amina",
        lastName: "Yusuf",
        dateOfBirth: "1995-01-01",
        idType: "NIN",
        idNumber: "12345678901",
        idFrontUrl: "https://example.com/id_front.jpg",
      },
      [],
      { ...DEFAULT_DRIVER_ONBOARDING_CONFIG, requireIdBackPhoto: true }
    );
    assert.ok(
      withBackRequired!.imageEntries.some(
        (i) => i.label === "Government ID Back" && i.required && !i.url
      )
    );
  });

  it("auto-approves Motorcycle with Side+Rear Photos, Bicycle with 1 Side Profile (no plate OCR), and respects Hub switches", () => {
    // Motorcycle: Side View + Rear Plate (2 photos) when requireFullInspectionPhotos is false
    const motoSub = detectPendingVehicleSubmission(
      "drv_1",
      "veh_moto",
      {
        category: "motorcycle",
        make: "Bajaj",
        model: "Boxer",
        year: 2024,
        color: "Black",
        licensePlate: "LSD-456 XY",
        verificationStatus: "PENDING",
        documents: {
          inspection_side_view: "https://example.com/moto_side.jpg",
          inspection_rear_plate: "https://example.com/moto_back.jpg",
        },
      },
      undefined,
      DEFAULT_DRIVER_ONBOARDING_CONFIG
    );
    assert.ok(motoSub);
    assert.equal(
      motoSub!.imageEntries.some((i) => i.required && !i.url),
      false
    );

    // Normalized plate comparison ("LSD-456 XY" vs OCR "lsd456xy") passes
    const plateOnlyModel = makePassingModelOutput({
      mismatchSeverity: "none",
      extractedFields: {
        plateNumber: "lsd456xy",
        detectedVehicleCategory: "motorcycle",
        imageQuality: "clear",
      },
    });
    plateOnlyModel.checks!.notExpired = { passed: false, note: "No expiry printed on plate" };
    const motoReport = enforceAiVerificationGuardrails({
      config: DEFAULT_AI_VERIFICATION_CONFIG,
      submissionKind: "vehicle_registration",
      isDriver: true,
      hasVehicleEvidence: true,
      skipExpiryWhenNoneSubmitted: true,
      submittedFields: motoSub!.fields,
      vehicleCategory: "motorcycle",
      modelOutput: plateOnlyModel,
      missingOrUnreadableImages: [],
      submittedExpiryDates: [],
      todayIso: "2026-12-31",
      submissionHash: motoSub!.submissionHash,
    });
    assert.equal(motoReport.decision, "AUTO_APPROVE");
    assert.equal(motoReport.reasonCode, "approved");

    // Bicycle: 1 Side Profile photo only, skips plate OCR
    const bikeSub = detectPendingVehicleSubmission(
      "drv_1",
      "veh_bike",
      {
        category: "bicycle",
        make: "Giant",
        model: "Escape",
        year: 2024,
        color: "Blue",
        licensePlate: "",
        verificationStatus: "PENDING",
        documents: {
          inspection_side_profile: "https://example.com/bike_side.jpg",
        },
      },
      undefined,
      DEFAULT_DRIVER_ONBOARDING_CONFIG
    );
    assert.ok(bikeSub);
    assert.equal(
      bikeSub!.imageEntries.some((i) => i.required && !i.url),
      false
    );
    const bikeReport = enforceAiVerificationGuardrails({
      config: DEFAULT_AI_VERIFICATION_CONFIG,
      submissionKind: "vehicle_registration",
      isDriver: true,
      hasVehicleEvidence: true,
      skipExpiryWhenNoneSubmitted: true,
      submittedFields: bikeSub!.fields,
      vehicleCategory: "bicycle",
      modelOutput: makePassingModelOutput({
        mismatchSeverity: "none",
        extractedFields: { detectedVehicleCategory: "bicycle", imageQuality: "clear" },
      }),
      missingOrUnreadableImages: [],
      submittedExpiryDates: [],
      todayIso: "2026-12-31",
      submissionHash: bikeSub!.submissionHash,
    });
    assert.equal(bikeReport.decision, "AUTO_APPROVE");

    // Turning requireVehicleLicense ON flags missing Vehicle License
    const motoWithLicenseSwitch = detectPendingVehicleSubmission(
      "drv_1",
      "veh_moto",
      {
        category: "motorcycle",
        licensePlate: "LSD456XY",
        verificationStatus: "PENDING",
        documents: {
          inspection_side_view: "https://example.com/moto_side.jpg",
          inspection_rear_plate: "https://example.com/moto_back.jpg",
        },
      },
      undefined,
      { ...DEFAULT_DRIVER_ONBOARDING_CONFIG, requireVehicleLicense: true }
    );
    assert.ok(
      motoWithLicenseSwitch!.imageEntries.some(
        (i) => i.label === "Vehicle License" && i.required && !i.url
      )
    );
  });

  it("rejects unambiguous plate mismatch, selfie mismatch, unreadable photo, and duplicate identifier with clear reason codes", () => {
    // 1. Plate mismatch
    const plateMismatch = enforceAiVerificationGuardrails({
      config: DEFAULT_AI_VERIFICATION_CONFIG,
      submissionKind: "vehicle_registration",
      isDriver: true,
      hasVehicleEvidence: true,
      skipExpiryWhenNoneSubmitted: true,
      submittedFields: { licensePlate: "LAG-123-AB" },
      vehicleCategory: "car",
      modelOutput: makePassingModelOutput({
        mismatchSeverity: "clear_mismatch",
        extractedFields: { plateNumber: "KJA999XX", imageQuality: "clear" },
      }),
      missingOrUnreadableImages: [],
      submittedExpiryDates: [],
      todayIso: "2026-12-31",
      submissionHash: "hash_plate_mm",
    });
    assert.equal(plateMismatch.decision, "REJECTED");
    assert.equal(plateMismatch.reasonCode, "plate_mismatch");
    assert.ok(plateMismatch.rejectionReason?.includes("Plate number"));

    // 2. Selfie mismatch
    const selfieFailModel = makePassingModelOutput({ mismatchSeverity: "clear_mismatch" });
    selfieFailModel.checks!.faceMatch = {
      passed: false,
      confidence: 0.96,
      note: "Different person in selfie vs ID",
    };
    const selfieReject = enforceAiVerificationGuardrails({
      config: DEFAULT_AI_VERIFICATION_CONFIG,
      submissionKind: "initial_kyc",
      isDriver: true,
      hasVehicleEvidence: false,
      hasSelfieImage: true,
      modelOutput: selfieFailModel,
      missingOrUnreadableImages: [],
      submittedExpiryDates: [],
      todayIso: "2026-12-31",
      submissionHash: "hash_selfie_mm",
    });
    assert.equal(selfieReject.decision, "REJECTED");
    assert.equal(selfieReject.reasonCode, "selfie_mismatch");

    // 3. Blurry / unreadable image
    const blurryReject = enforceAiVerificationGuardrails({
      config: DEFAULT_AI_VERIFICATION_CONFIG,
      submissionKind: "initial_kyc",
      isDriver: true,
      hasVehicleEvidence: false,
      modelOutput: makePassingModelOutput({
        extractedFields: { imageQuality: "blurry" },
      }),
      missingOrUnreadableImages: [],
      submittedExpiryDates: [],
      todayIso: "2026-12-31",
      submissionHash: "hash_blurry",
    });
    assert.equal(blurryReject.decision, "REJECTED");
    assert.equal(blurryReject.reasonCode, "unreadable_image");

    // 4. Duplicate identifier
    const dupReject = enforceAiVerificationGuardrails({
      config: DEFAULT_AI_VERIFICATION_CONFIG,
      submissionKind: "vehicle_registration",
      isDriver: true,
      duplicateIdentifierMessage:
        "This plate number is already registered to another driver account.",
      modelOutput: null,
      missingOrUnreadableImages: [],
      submittedExpiryDates: [],
      todayIso: "2026-12-31",
      submissionHash: "hash_dup",
    });
    assert.equal(dupReject.decision, "REJECTED");
    assert.equal(dupReject.reasonCode, "duplicate_identifier");
  });
});
