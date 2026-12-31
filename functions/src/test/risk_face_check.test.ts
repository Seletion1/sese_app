import { describe, it } from "node:test";
import assert from "node:assert/strict";
import { DEFAULT_DRIVER_ONBOARDING_CONFIG } from "../driverOnboardingConfig";
import { evaluateRiskFaceCheckTriggers } from "../riskFaceCheck";

const NOW = Date.parse("2026-12-31T12:00:00.000Z");

describe("Risk-Based Instant Face Verification Triggers", () => {
  it("triggers on device switch (allowing legitimate phone swaps) and stays silent on same device within shift", () => {
    const swapped = evaluateRiskFaceCheckTriggers({
      config: DEFAULT_DRIVER_ONBOARDING_CONFIG,
      nowMs: NOW,
      deviceId: "phone_b",
      lastVerifiedDeviceId: "phone_a",
      lastActivityMs: NOW - 60_000,
      lastFaceCheckPassedMs: NOW - 60_000,
      faceCheckEscalated: false,
      failedAttempts: 0,
    });
    assert.equal(swapped.required, true);
    assert.equal(swapped.triggerCode, "device_switch");
    assert.equal(swapped.reasonMessage, "New device detected");

    const sameDevice = evaluateRiskFaceCheckTriggers({
      config: DEFAULT_DRIVER_ONBOARDING_CONFIG,
      nowMs: NOW,
      deviceId: "phone_a",
      lastVerifiedDeviceId: "phone_a",
      lastActivityMs: NOW - 60_000,
      lastFaceCheckPassedMs: NOW - 2 * 60 * 60 * 1000,
      faceCheckEscalated: false,
      failedAttempts: 0,
    });
    assert.equal(sameDevice.required, false);
    assert.equal(sameDevice.cooldownActive, true);
  });

  it("triggers after 3+ inactive days, unusual zone, high unpaid balance, and unusual delivery delay", () => {
    const inactive = evaluateRiskFaceCheckTriggers({
      config: DEFAULT_DRIVER_ONBOARDING_CONFIG,
      nowMs: NOW,
      deviceId: "phone_a",
      lastVerifiedDeviceId: "phone_a",
      lastActivityMs: NOW - 4 * 24 * 60 * 60 * 1000,
      lastFaceCheckPassedMs: null,
      faceCheckEscalated: false,
      failedAttempts: 0,
    });
    assert.equal(inactive.required, true);
    assert.equal(inactive.triggerCode, "inactivity");
    assert.ok(inactive.reasonMessage.includes("4 days"));

    // Lagos (6.5244, 3.3792) -> Ibadan (7.3775, 3.9470) ~ 115 km > 40 km
    const farZone = evaluateRiskFaceCheckTriggers({
      config: DEFAULT_DRIVER_ONBOARDING_CONFIG,
      nowMs: NOW,
      deviceId: "phone_a",
      lastVerifiedDeviceId: "phone_a",
      lastActivityMs: NOW - 3600_000,
      lastFaceCheckPassedMs: null,
      faceCheckEscalated: false,
      failedAttempts: 0,
      currentLat: 7.3775,
      currentLng: 3.947,
      typicalZoneLat: 6.5244,
      typicalZoneLng: 3.3792,
    });
    assert.equal(farZone.required, true);
    assert.equal(farZone.triggerCode, "unusual_zone");

    const highUnpaid = evaluateRiskFaceCheckTriggers({
      config: DEFAULT_DRIVER_ONBOARDING_CONFIG,
      nowMs: NOW,
      deviceId: "phone_a",
      lastVerifiedDeviceId: "phone_a",
      lastActivityMs: NOW - 3600_000,
      lastFaceCheckPassedMs: null,
      faceCheckEscalated: false,
      failedAttempts: 0,
      unpaidBalance: 20000,
    });
    assert.equal(highUnpaid.required, true);
    assert.equal(highUnpaid.triggerCode, "high_unpaid_balance");

    const delayed = evaluateRiskFaceCheckTriggers({
      config: DEFAULT_DRIVER_ONBOARDING_CONFIG,
      nowMs: NOW,
      deviceId: "phone_a",
      lastVerifiedDeviceId: "phone_a",
      lastActivityMs: NOW - 3600_000,
      lastFaceCheckPassedMs: null,
      faceCheckEscalated: false,
      failedAttempts: 0,
      activeDeliveryDelayMinutes: 120,
    });
    assert.equal(delayed.required, true);
    assert.equal(delayed.triggerCode, "unusual_delivery_delay");
  });

  it("respects cooldownHours for non-device triggers and master kill switch enableRiskFaceCheck", () => {
    const cooledDown = evaluateRiskFaceCheckTriggers({
      config: DEFAULT_DRIVER_ONBOARDING_CONFIG,
      nowMs: NOW,
      deviceId: "phone_a",
      lastVerifiedDeviceId: "phone_a",
      lastActivityMs: NOW - 3600_000,
      lastFaceCheckPassedMs: NOW - 6 * 60 * 60 * 1000, // 6h < 12h cooldown
      faceCheckEscalated: false,
      failedAttempts: 0,
      unpaidBalance: 25000,
    });
    assert.equal(cooledDown.required, false);
    assert.equal(cooledDown.cooldownActive, true);

    const disabled = evaluateRiskFaceCheckTriggers({
      config: { ...DEFAULT_DRIVER_ONBOARDING_CONFIG, enableRiskFaceCheck: false },
      nowMs: NOW,
      deviceId: "phone_b",
      lastVerifiedDeviceId: "phone_a",
      lastActivityMs: NOW - 10 * 24 * 60 * 60 * 1000,
      lastFaceCheckPassedMs: null,
      faceCheckEscalated: false,
      failedAttempts: 0,
    });
    assert.equal(disabled.required, false);
  });
});
