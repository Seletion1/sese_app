import { describe, it } from "node:test";
import assert from "node:assert/strict";
import {
  computeCommissionSplit,
  canDriverAcceptTripsByBalance,
} from "../tripSettlement";

describe("Unified Referral / Bonus Balance & Hub-Configurable Commission Split", () => {
  it("Case 1: ₦1,000 commission at 50/50 with both balances funded -> -₦500 Referral/Bonus, -₦500 Sese Credits", () => {
    const res = computeCommissionSplit({
      commissionAmount: 1000,
      referralBonusBalance: 2000,
      seseCredits: 2000,
      bonusReferralCommissionSplitPercent: 50,
    });
    assert.equal(res.bonusShare, 500);
    assert.equal(res.creditShare, 500);
    assert.equal(res.newReferralBonusBalance, 1500);
    assert.equal(res.newSeseCredits, 1500);
    assert.equal(res.spilloverOccurred, false);
    assert.equal(
      canDriverAcceptTripsByBalance({
        seseCredits: res.newSeseCredits,
        referralBonusBalance: res.newReferralBonusBalance,
      }),
      true
    );
  });

  it("Case 2: ₦1,000 at 50/50 with Sese Credits = ₦0 and Referral/Bonus = ₦2,000 -> -₦500 Referral/Bonus, Sese Credits = -₦500, driver CAN still accept trips", () => {
    const res = computeCommissionSplit({
      commissionAmount: 1000,
      referralBonusBalance: 2000,
      seseCredits: 0,
      bonusReferralCommissionSplitPercent: 50,
    });
    assert.equal(res.bonusShare, 500);
    assert.equal(res.creditShare, 500);
    assert.equal(res.newReferralBonusBalance, 1500);
    assert.equal(res.newSeseCredits, -500);
    assert.equal(res.spilloverOccurred, false);
    // Allowed because referralBonusBalance (1500) > 0 even though seseCredits (-500) < 0
    assert.equal(
      canDriverAcceptTripsByBalance({
        seseCredits: res.newSeseCredits,
        referralBonusBalance: res.newReferralBonusBalance,
      }),
      true
    );
  });

  it("Case 3: ₦1,000 at 50/50 with Referral/Bonus = ₦400 -> -₦400 Referral/Bonus (0, never negative), -₦600 Sese Credits (spillover), blocked when Sese Credits < 0", () => {
    const res = computeCommissionSplit({
      commissionAmount: 1000,
      referralBonusBalance: 400,
      seseCredits: 0,
      bonusReferralCommissionSplitPercent: 50,
    });
    assert.equal(res.bonusShare, 400);
    assert.equal(res.creditShare, 600);
    assert.equal(res.newReferralBonusBalance, 0);
    assert.equal(res.newSeseCredits, -600);
    assert.equal(res.spilloverOccurred, true);
    // Blocked because referralBonusBalance <= 0 AND seseCredits < 0
    assert.equal(
      canDriverAcceptTripsByBalance({
        seseCredits: res.newSeseCredits,
        referralBonusBalance: res.newReferralBonusBalance,
      }),
      false
    );
  });

  it("Case 4: ₦1,000 with Referral/Bonus = ₦0 -> -₦1,000 Sese Credits (100%), blocked once Sese Credits < 0", () => {
    const res = computeCommissionSplit({
      commissionAmount: 1000,
      referralBonusBalance: 0,
      seseCredits: 0,
      bonusReferralCommissionSplitPercent: 50,
    });
    assert.equal(res.bonusShare, 0);
    assert.equal(res.creditShare, 1000);
    assert.equal(res.newReferralBonusBalance, 0);
    assert.equal(res.newSeseCredits, -1000);
    assert.equal(res.spilloverOccurred, false);
    assert.equal(
      canDriverAcceptTripsByBalance({
        seseCredits: res.newSeseCredits,
        referralBonusBalance: res.newReferralBonusBalance,
      }),
      false
    );
  });

  it("respects custom Hub split percentages (e.g. 30% / 70% and 0% / 100%)", () => {
    const split30 = computeCommissionSplit({
      commissionAmount: 1000,
      referralBonusBalance: 500,
      seseCredits: 1000,
      bonusReferralCommissionSplitPercent: 30,
    });
    assert.equal(split30.bonusShare, 300);
    assert.equal(split30.creditShare, 700);
    assert.equal(split30.seseCreditSplitPercent, 70);

    const split0 = computeCommissionSplit({
      commissionAmount: 1000,
      referralBonusBalance: 500,
      seseCredits: 1000,
      bonusReferralCommissionSplitPercent: 0,
    });
    assert.equal(split0.bonusShare, 0);
    assert.equal(split0.creditShare, 1000);
  });
});
