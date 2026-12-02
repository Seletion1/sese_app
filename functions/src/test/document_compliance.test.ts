import assert from "node:assert";
import { describe, it } from "node:test";
import { evaluateDriverDocumentCompliance } from "../documentCompliance";

describe("Driver & Vehicle Document Compliance Evaluator", () => {
  const nowMs = Date.UTC(2026, 5, 10, 12, 0, 0);
  const dayMs = 24 * 60 * 60 * 1000;

  it("flags 7-day and 3-day upcoming expiries without pausing dispatch", () => {
    const res = evaluateDriverDocumentCompliance(
      {
        licenseExpiry: new Date(nowMs + 5 * dayMs).toISOString(),
        idType: "Driver's License",
      },
      [
        {
          id: "veh_1",
          data: {
            licensePlate: "AGL874QM",
            documentExpiries: {
              vehicle_license: new Date(nowMs + 2 * dayMs).toISOString(),
            },
          },
        },
      ],
      nowMs
    );

    assert.strictEqual(res.items.length, 2);
    assert.strictEqual(res.expiredItems.length, 0);
    assert.strictEqual(res.expiring7dItems.length, 2);
    assert.strictEqual(res.expiring3dItems.length, 1);
    assert.strictEqual(res.isOrderPaused, false);
  });

  it("pauses dispatch automatically when any required document hits zero unless Hub admin override is active", () => {
    const expiredVehicle = [
      {
        id: "veh_1",
        data: {
          licensePlate: "KJA123AB",
          documentExpiries: {
            insurance_certificate: new Date(nowMs - 60 * 1000).toISOString(),
          },
        },
      },
    ];

    const paused = evaluateDriverDocumentCompliance({}, expiredVehicle, nowMs);
    assert.strictEqual(paused.expiredItems.length, 1);
    assert.strictEqual(paused.isOrderPaused, true);
    assert.ok(paused.pausedReason.includes("Insurance Certificate"));

    const overridden = evaluateDriverDocumentCompliance(
      {
        adminDocumentOverride: {
          enabled: true,
          reason: "Verified physical receipt in Hub",
          expiresAt: new Date(nowMs + 12 * 3600 * 1000).toISOString(),
        },
      },
      expiredVehicle,
      nowMs
    );
    assert.strictEqual(overridden.expiredItems.length, 1);
    assert.strictEqual(overridden.adminOverrideActive, true);
    assert.strictEqual(overridden.isOrderPaused, false);

    const expiredOverride = evaluateDriverDocumentCompliance(
      {
        adminDocumentOverride: {
          enabled: true,
          reason: "Expired temporary waiver",
          expiresAt: new Date(nowMs - 1000).toISOString(),
        },
      },
      expiredVehicle,
      nowMs
    );
    assert.strictEqual(expiredOverride.adminOverrideActive, false);
    assert.strictEqual(expiredOverride.isOrderPaused, true);
  });
});
