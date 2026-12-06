import { describe, it } from "node:test";
import assert from "node:assert/strict";
import {
  resolveCountryFromCoordinates,
  convertCurrencyAmount,
  buildCalibratedCountryPricingMap,
  getCountryMeta,
} from "../exchangeRates";

describe("Borderless Country/Currency & Daily Exchange Rate Engine", () => {
  it("resolves pickup country and local currency from coordinates worldwide", () => {
    assert.equal(resolveCountryFromCoordinates(6.5244, 3.3792), "NG"); // Lagos
    assert.equal(resolveCountryFromCoordinates(6.3703, 2.3912), "BJ"); // Cotonou
    assert.equal(resolveCountryFromCoordinates(5.6037, -0.187), "GH"); // Accra
    assert.equal(resolveCountryFromCoordinates(40.7128, -74.006), "US"); // New York
    assert.equal(resolveCountryFromCoordinates(51.5074, -0.1278), "GB"); // London
    assert.equal(resolveCountryFromCoordinates(25.2048, 55.2708), "AE"); // Dubai

    assert.equal(getCountryMeta("NG").currencyCode, "NGN");
    assert.equal(getCountryMeta("BJ").currencyCode, "XOF");
    assert.equal(getCountryMeta("GH").currencySymbol, "GH₵");
    assert.equal(getCountryMeta("US").currencySymbol, "$");
  });

  it("enforces 1:1 local currency conversion and accurate cross-border FX conversion", () => {
    const usdRates = {
      USD: 1,
      NGN: 1500,
      GBP: 0.78,
      XOF: 600,
      GHS: 15,
    };

    // Local booking (1:1 Sese Credit = 1 local unit)
    const local = convertCurrencyAmount(3000, "NGN", "NGN", usdRates);
    assert.equal(local.convertedAmount, 3000);
    assert.equal(local.appliedFxRate, 1);

    // Cross-border booking: New York buyer (USD) booking Lagos pickup (NGN 3,000)
    const cross = convertCurrencyAmount(3000, "NGN", "USD", usdRates);
    assert.equal(cross.convertedAmount, 2.0);
    assert.ok(cross.appliedFxRate > 0 && cross.appliedFxRate < 0.001);

    // Cross-border booking: UK buyer (GBP) booking Ghana pickup (GH₵150)
    const gbp = convertCurrencyAmount(150, "GHS", "GBP", usdRates);
    assert.equal(gbp.convertedAmount, 7.8);
  });

  it("calibrates weekly country pricing from USD rates while preserving admin-locked overrides", () => {
    const usdRates = {
      USD: 1,
      NGN: 1500,
      XOF: 600,
      GHS: 15,
      GBP: 0.78,
      CAD: 1.38,
      KES: 130,
      ZAR: 18,
      AED: 3.67,
      EUR: 0.92,
    };

    const calibrated = buildCalibratedCountryPricingMap(usdRates, {
      NG: {
        countryCode: "NG",
        countryName: "Nigeria",
        currencyCode: "NGN",
        currencySymbol: "₦",
        baseFare: 800,
        perKmRate: 200,
        perMinuteRate: 30,
        minimumRideFare: 1500,
        minimumCourierFare: 1200,
        minimumTopUp: 1000,
        minimumReferralWithdrawal: 2000,
        autoCalibrateWeekly: false, // Admin locked!
      },
    });

    // Admin-locked NG must remain untouched
    assert.equal(calibrated.NG.baseFare, 800);
    assert.equal(calibrated.NG.autoCalibrateWeekly, false);

    // Auto-calibrated countries scale cleanly from USD baseline
    assert.equal(calibrated.US.minimumRideFare, 2.5);
    assert.equal(calibrated.BJ.currencyCode, "XOF");
    assert.ok(calibrated.BJ.minimumRideFare >= 1000);
    assert.equal(calibrated.GH.currencyCode, "GHS");
    assert.ok(calibrated.GH.minimumRideFare > 20);
    assert.equal(calibrated.DEFAULT.currencyCode, "USD");
  });
});
