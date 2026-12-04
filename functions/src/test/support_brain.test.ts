import { describe, it } from "node:test";
import * as assert from "node:assert";
import { respondTo, isSafetyIssue } from "../supportBrain";
import {
  DEFAULT_TOPUP_POLICY,
  validateTopUpAgainstPolicy,
} from "../payments";

describe("SeSe Support Brain — Active AI Assistant & Knowledge Base Tests", () => {
  it("1. Responds directly to wallet top-up & crediting questions without escalating", async () => {
    const res = await respondTo("how do I credit my account", {
      userId: "test_user_123",
      userRole: "driver",
    });

    assert.strictEqual(res.kind, "reply");
    if (res.kind === "reply") {
      assert.strictEqual(res.topic, "topup");
      assert.ok(res.reply.includes("To top up your Driver Sese Credits"));
      assert.ok(res.reply.includes("Paystack or OPay"));
    }
  });

  it("2. Responds directly to Terms of Service & platform rules queries", async () => {
    const res = await respondTo("what are your rules and terms of service", {
      userId: "test_user_123",
      userRole: "customer",
    });

    assert.strictEqual(res.kind, "reply");
    if (res.kind === "reply") {
      assert.strictEqual(res.topic, "terms_of_service");
      assert.ok(res.reply.includes("Terms of Service Highlights"));
      assert.ok(res.reply.includes("https://sesetech.com/terms"));
    }
  });

  it("3. Responds directly to Privacy Policy & data protection queries", async () => {
    const res = await respondTo("what is your privacy policy and how is my data protected", {
      userId: "test_user_123",
      userRole: "customer",
    });

    assert.strictEqual(res.kind, "reply");
    if (res.kind === "reply") {
      assert.strictEqual(res.topic, "privacy_policy");
      assert.ok(res.reply.includes("Privacy & Data Protection Policy"));
      assert.ok(res.reply.includes("https://sesetech.com/PrivacyPolicy"));
    }
  });

  it("4. Responds directly to fare calculation and pricing queries", async () => {
    const res = await respondTo("how much is car fare and base price", {
      userId: "test_user_123",
      userRole: "customer",
    });

    assert.strictEqual(res.kind, "reply");
    if (res.kind === "reply") {
      assert.strictEqual(res.topic, "fare");
      assert.ok(res.reply.includes("Fares are calculated automatically"));
      assert.ok(res.reply.includes("Car, the base fare is"));
    }
  });

  it("5. Only escalates on explicit human requests", async () => {
    const res = await respondTo("I want to speak to a human support agent", {
      userId: "test_user_123",
      userRole: "customer",
    });

    assert.strictEqual(res.kind, "escalate");
    if (res.kind === "escalate") {
      assert.strictEqual(res.reason, "user-requested");
    }
  });

  it("6. Only escalates on safety & emergency issues", async () => {
    const isSafety = isSafetyIssue("there was an accident during the trip");
    assert.strictEqual(isSafety, true);

    const res = await respondTo("there was an accident during the trip", {
      userId: "test_user_123",
      userRole: "customer",
    });

    assert.strictEqual(res.kind, "escalate");
    if (res.kind === "escalate") {
      assert.strictEqual(res.reason, "safety");
    }
  });

  it("7. Answers capability questions directly without asking to rephrase", async () => {
    const res = await respondTo("what can you do", {
      userId: "test_user_123",
      userRole: "customer",
    });

    assert.strictEqual(res.kind, "reply");
    if (res.kind === "reply") {
      assert.strictEqual(res.topic, "capabilities");
      assert.ok(!res.reply.toLowerCase().includes("rephrase"));
    }
  });

  it("8. Handles short acknowledgments like okay and alright naturally", async () => {
    for (const phrase of ["okay", "alright", "got it"]) {
      const res = await respondTo(phrase, {
        userId: "test_user_123",
        userRole: "customer",
      });

      assert.strictEqual(res.kind, "reply");
      if (res.kind === "reply") {
        assert.strictEqual(res.topic, "acknowledgment");
        assert.ok(!res.reply.toLowerCase().includes("rephrase"));
      }
    }
  });

  it("9. Handles farewells politely", async () => {
    const res = await respondTo("goodbye", {
      userId: "test_user_123",
      userRole: "customer",
    });

    assert.strictEqual(res.kind, "reply");
    if (res.kind === "reply") {
      assert.strictEqual(res.topic, "farewell");
    }
  });

  it("10. Quotes accurate live top-up limits (₦1,300–₦20,000, 3/day, 1-hour interval) and never ₦500,000", async () => {
    const driverRes = await respondTo("how do I credit my wallet", {
      userId: "driver_123",
      userRole: "driver",
    });

    assert.strictEqual(driverRes.kind, "reply");
    if (driverRes.kind === "reply") {
      assert.strictEqual(driverRes.topic, "topup");
      assert.ok(driverRes.reply.includes("₦1,300.00"));
      assert.ok(driverRes.reply.includes("₦20,000.00"));
      assert.ok(driverRes.reply.includes("3 top-ups per day"));
      assert.ok(driverRes.reply.includes("1 hour (60 minutes)"));
      assert.ok(!driverRes.reply.includes("500,000"));
    }

    const customerRes = await respondTo("how do I credit my wallet", {
      userId: "cust_123",
      userRole: "customer",
    });
    assert.strictEqual(customerRes.kind, "reply");
    if (customerRes.kind === "reply") {
      assert.strictEqual(customerRes.topic, "topup");
      assert.ok(customerRes.reply.includes("Customer Mode"));
      assert.ok(customerRes.reply.includes("Driver Mode (Sese Credits)"));
      assert.ok(!customerRes.reply.includes("500,000"));
    }
  });

  it("11. Enforces all 4 top-up policy rules (min, max, 3/day cap, 60-min spacing interval)", () => {
    const baseNow = Date.UTC(2026, 11, 4, 12, 0, 0); // 13:00 WAT

    // Below minimum (₦1,200 < ₦1,300)
    const tooLow = validateTopUpAgainstPolicy({
      amountKobo: 120_000,
      policy: DEFAULT_TOPUP_POLICY,
      recentSuccessTopUpMs: [],
      nowMs: baseNow,
    });
    assert.strictEqual(tooLow.ok, false);
    if (!tooLow.ok) assert.strictEqual(tooLow.code, "invalid-argument");

    // Above maximum (₦25,000 > ₦20,000)
    const tooHigh = validateTopUpAgainstPolicy({
      amountKobo: 2_500_000,
      policy: DEFAULT_TOPUP_POLICY,
      recentSuccessTopUpMs: [],
      nowMs: baseNow,
    });
    assert.strictEqual(tooHigh.ok, false);
    if (!tooHigh.ok) assert.strictEqual(tooHigh.code, "invalid-argument");

    // Cooldown active: last top-up was 25 minutes ago (< 60 minutes)
    const cooldownHit = validateTopUpAgainstPolicy({
      amountKobo: 200_000,
      policy: DEFAULT_TOPUP_POLICY,
      recentSuccessTopUpMs: [baseNow - 25 * 60_000],
      nowMs: baseNow,
    });
    assert.strictEqual(cooldownHit.ok, false);
    if (!cooldownHit.ok) {
      assert.strictEqual(cooldownHit.code, "resource-exhausted");
      assert.ok(cooldownHit.message.includes("35 minutes"));
    }

    // Cooldown elapsed: 2 top-ups today, last one was 65 minutes ago → allowed
    const allowedThird = validateTopUpAgainstPolicy({
      amountKobo: 2_000_000, // ₦20,000 exact max
      policy: DEFAULT_TOPUP_POLICY,
      recentSuccessTopUpMs: [baseNow - 65 * 60_000, baseNow - 140 * 60_000],
      nowMs: baseNow,
    });
    assert.strictEqual(allowedThird.ok, true);

    // Daily cap hit: 3 top-ups today, even if last one was 90 minutes ago → blocked
    const dailyCapHit = validateTopUpAgainstPolicy({
      amountKobo: 200_000,
      policy: DEFAULT_TOPUP_POLICY,
      recentSuccessTopUpMs: [
        baseNow - 90 * 60_000,
        baseNow - 180 * 60_000,
        baseNow - 270 * 60_000,
      ],
      nowMs: baseNow,
    });
    assert.strictEqual(dailyCapHit.ok, false);
    if (!dailyCapHit.ok) {
      assert.strictEqual(dailyCapHit.code, "resource-exhausted");
      assert.ok(dailyCapHit.message.includes("3/3"));
    }

    // Toggle off frequency limits → allowed even after 3 top-ups
    const toggleOff = validateTopUpAgainstPolicy({
      amountKobo: 200_000,
      policy: { ...DEFAULT_TOPUP_POLICY, enforceTopUpFrequencyLimits: false },
      recentSuccessTopUpMs: [baseNow - 5 * 60_000, baseNow - 10 * 60_000, baseNow - 15 * 60_000],
      nowMs: baseNow,
    });
    assert.strictEqual(toggleOff.ok, true);
  });
});
