import { describe, it } from "node:test";
import assert from "node:assert/strict";
import {
  DEFAULT_WELCOME_BONUS_CONFIG,
  computeSignupBonusAmounts,
  parseWelcomeBonusConfig,
} from "../welcomeBonuses";
import { computeCustomerCreditDiscount } from "../tripSettlement";
import { MIN_WALLET_TO_ONLINE } from "../supportBrain";

describe("Min Driver Balance (0), Welcome/Referral Bonuses & Atomic Customer Discount", () => {
  it("lowers default minimum driver balance to 0 (0 allowed, -1 blocked)", () => {
    assert.equal(MIN_WALLET_TO_ONLINE, 0);
    const minBalance = MIN_WALLET_TO_ONLINE;
    assert.equal(0 < minBalance, false, "Driver at ₦0.00 must be allowed to accept trips");
    assert.equal(-1 < minBalance, true, "Driver at -₦1.00 must be blocked until top-up");
  });

  it("computes Hub-configurable first-time welcome and instant referral bonuses without double-stacking", () => {
    const cfg = parseWelcomeBonusConfig({});
    assert.deepEqual(cfg, DEFAULT_WELCOME_BONUS_CONFIG);
    assert.equal(cfg.welcomeBonusDriver, 1000);
    assert.equal(cfg.welcomeBonusCustomer, 500);
    assert.equal(cfg.referralInstantBonusReferrer, 500);
    assert.equal(cfg.referralInstantBonusCustomer, 500);
    assert.equal(cfg.referralInstantBonusDriver, 500);
    assert.equal(cfg.referralBonusReplacesWelcome, true);

    // Direct driver signup -> ₦1,000 welcome bonus
    const directDriver = computeSignupBonusAmounts({
      role: "driver",
      hasReferrer: false,
      config: cfg,
    });
    assert.equal(directDriver.recipientAmountNaira, 1000);
    assert.equal(directDriver.referrerAmountNaira, 0);

    // Direct customer signup -> ₦500 welcome bonus
    const directCust = computeSignupBonusAmounts({
      role: "customer",
      hasReferrer: false,
      config: cfg,
    });
    assert.equal(directCust.recipientAmountNaira, 500);
    assert.equal(directCust.referrerAmountNaira, 0);

    // Referred driver (replace default = true) -> ₦500 to referred driver, ₦500 to referrer (no double-stack)
    const refDriver = computeSignupBonusAmounts({
      role: "driver",
      hasReferrer: true,
      config: cfg,
    });
    assert.equal(refDriver.recipientAmountNaira, 500);
    assert.equal(refDriver.referrerAmountNaira, 500);

    // Referred driver with stacking enabled -> ₦1,500 to driver, ₦500 to referrer
    const refDriverStack = computeSignupBonusAmounts({
      role: "driver",
      hasReferrer: true,
      config: { ...cfg, referralBonusReplacesWelcome: false },
    });
    assert.equal(refDriverStack.recipientAmountNaira, 1500);
    assert.equal(refDriverStack.referrerAmountNaira, 500);
  });

  it("computes accurate customer checkout discount (₦2,500 fare - ₦500 bonus = ₦2,000 to pay, driver reimbursed ₦500)", () => {
    const checkout = computeCustomerCreditDiscount({
      baseFare: 2500,
      availableSeseCredits: 500,
      applyCredits: true,
    });
    assert.equal(checkout.originalFare, 2500);
    assert.equal(checkout.discountAmount, 500);
    assert.equal(checkout.amountToPay, 2000);
    // Driver receives customer's ₦2,000 + platform reimbursement ₦500 = full ₦2,500
    assert.equal(checkout.amountToPay + checkout.discountAmount, 2500);

    // Caps discount at fare when credits > fare
    const capped = computeCustomerCreditDiscount({
      baseFare: 1200,
      availableSeseCredits: 2000,
      applyCredits: true,
    });
    assert.equal(capped.discountAmount, 1200);
    assert.equal(capped.amountToPay, 0);

    // Negative credits never produce negative discount
    const negCredits = computeCustomerCreditDiscount({
      baseFare: 2500,
      availableSeseCredits: -300,
      applyCredits: true,
    });
    assert.equal(negCredits.discountAmount, 0);
    assert.equal(negCredits.amountToPay, 2500);
  });
});
