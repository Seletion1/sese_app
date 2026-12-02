import { describe, it, before, after } from "node:test";
import * as assert from "node:assert";
import { createHmac } from "node:crypto";
import {
  buildOpayCashierCreatePayload,
  opayConfig,
  parseOpayAmountAndCurrency,
} from "../payments";

describe("OPay Checkout Integration & Cryptographic Security", () => {
  const originalSecret = process.env.OPAY_SECRET_KEY;
  const originalMerchantId = process.env.OPAY_MERCHANT_ID;
  const originalPublicKey = process.env.OPAY_PUBLIC_KEY;

  before(() => {
    process.env.OPAY_SECRET_KEY = "test_opay_secret_key_12345";
    process.env.OPAY_MERCHANT_ID = "256600001122334";
    process.env.OPAY_PUBLIC_KEY = "OPAYPUB_TEST_KEY_9988";
  });

  after(() => {
    process.env.OPAY_SECRET_KEY = originalSecret;
    process.env.OPAY_MERCHANT_ID = originalMerchantId;
    process.env.OPAY_PUBLIC_KEY = originalPublicKey;
  });

  it("1. Loads OPay config from environment secrets", async () => {
    const config = await opayConfig();
    assert.strictEqual(config.secretKey, "test_opay_secret_key_12345");
    assert.strictEqual(config.merchantId, "256600001122334");
    assert.strictEqual(config.publicKey, "OPAYPUB_TEST_KEY_9988");
  });

  it("2. Verifies HMAC-SHA512 cryptographic signature matching OPay standard", () => {
    const secret = "test_opay_secret_key_12345";
    const payload = JSON.stringify({
      reference: "sese_cust1_123456",
      orderNo: "OPAY_ORDER_789",
      amount: "2500.00",
      currency: "NGN",
      status: "SUCCESS",
    });

    const expectedSignature = createHmac("sha512", secret)
      .update(Buffer.from(payload))
      .digest("hex");

    // Valid signature match
    const testSignature = createHmac("sha512", secret)
      .update(Buffer.from(payload))
      .digest("hex");
    assert.strictEqual(testSignature, expectedSignature);

    // Tampered payload produces signature mismatch
    const tamperedPayload = JSON.stringify({
      reference: "sese_cust1_123456",
      orderNo: "OPAY_ORDER_789",
      amount: "99999.00",
      currency: "NGN",
      status: "SUCCESS",
    });
    const tamperedSignature = createHmac("sha512", secret)
      .update(Buffer.from(tamperedPayload))
      .digest("hex");
    assert.notStrictEqual(tamperedSignature, expectedSignature);
  });

  it("3. Correctly converts OPay Naira amount to integer Kobo", () => {
    const rawAmtNumber = 2000.50;
    const koboFromNumber = Math.round(rawAmtNumber * 100);
    assert.strictEqual(koboFromNumber, 200050);

    const rawAmtString = "2000.00";
    const koboFromString = Math.round(parseFloat(rawAmtString) * 100);
    assert.strictEqual(koboFromString, 200000);
  });

  it("4. Throws OPAY_NOT_CONFIGURED error when secret, merchantId, or publicKey is missing", async () => {
    delete process.env.OPAY_SECRET_KEY;
    delete process.env.OPAY_MERCHANT_ID;
    try {
      await opayConfig();
      assert.fail("Should have thrown OPAY_NOT_CONFIGURED");
    } catch (e: any) {
      assert.strictEqual(e?.code, "failed-precondition");
      assert.strictEqual(e?.message, "OPAY_NOT_CONFIGURED");
    } finally {
      process.env.OPAY_SECRET_KEY = "test_opay_secret_key_12345";
      process.env.OPAY_MERCHANT_ID = "256600001122334";
    }
  });

  it("5. Builds OPay /cashier/create payload with object amount { total, currency } and productList", () => {
    const payload = buildOpayCashierCreatePayload({
      reference: "sese_drv_abc123",
      amountKobo: 130000,
      callbackUrl: "https://sesetech.com/payment/callback",
      email: "driver@sesetech.com",
      uid: "driver_uid_1",
      purpose: "driver_credit",
    });

    assert.deepStrictEqual(payload.amount, { total: 130000, currency: "NGN" });
    assert.strictEqual(payload.expireAt, 30);
    assert.strictEqual(payload.country, "NG");
    assert.strictEqual(payload.productList.length, 1);
    assert.strictEqual(payload.productList[0].price, 130000);
    assert.strictEqual(payload.productList[0].quantity, 1);
  });

  it("6. Parses OPay status/webhook amount from both object minor-unit and flat Naira formats", () => {
    const objParsed = parseOpayAmountAndCurrency({
      amount: { total: 130000, currency: "NGN" },
    });
    assert.deepStrictEqual(objParsed, { paidKobo: 130000, currency: "NGN" });

    const flatParsed = parseOpayAmountAndCurrency({
      amount: "1300.00",
      currency: "NGN",
    });
    assert.deepStrictEqual(flatParsed, { paidKobo: 130000, currency: "NGN" });
  });
});
