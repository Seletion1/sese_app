import { describe, it } from "node:test";
import assert from "node:assert/strict";
import {
  generateTripReceiptPdf,
  generateDriverWeeklyPdf,
  generateCustomerWeeklyPdf,
  resolvePositiveFare,
  formatServiceType,
  formatVehicleCategory,
  formatPaymentMethod,
  formatDistanceAndDuration,
} from "../pdfDocuments";
import {
  renderTripReceiptHtml,
  renderDriverWeeklyHtml,
  renderCustomerWeeklyHtml,
  getSeseInlineLogoAttachment,
  SESE_WATERMARK_URL,
  SESE_LOGO_CID,
} from "../emailHtmlDocuments";
import {
  getCompletedWeekWindowUtc,
  isWeeklyDispatchWindow,
  aggregateDriverWeeklyTrips,
  aggregateCustomerWeeklyTrips,
} from "../emailDocuments";
import { maskFirst4Last4 } from "../email";
import { maskKeyPreview } from "../payments";

/** Decodes PDFKit hex-encoded text runs (`<4a6f686e...>`) back into plain UTF-8/ASCII for assertion. */
function extractPdfPlainText(buf: Buffer): string {
  const raw = buf.toString("latin1");
  const decodedHex: string[] = [];
  const hexRegex = /<([0-9a-fA-F]{2,})>/g;
  let m: RegExpExecArray | null;
  while ((m = hexRegex.exec(raw)) !== null) {
    if (m[1].length % 2 === 0) {
      decodedHex.push(Buffer.from(m[1], "hex").toString("latin1"));
    }
  }
  return `${raw}\n${decodedHex.join("")}`;
}

describe("Automated Branded 1-Page PDF Suite & Multi-Timezone Weekly Math", () => {
  it("generates a strictly 1-page Customer Trip Receipt PDF honoring driver & corporate privacy", async () => {
    const result = await generateTripReceiptPdf({
      tripId: "TRIP99887766",
      tripRef: "SESE-TRIP9988",
      completedAtLabel: "05 Dec 2026, 02:15 pm",
      timezoneLabel: "Africa/Lagos",
      currencyCode: "NGN",
      currencySymbol: "₦",
      customerFirstName: "Micheal",
      customerMiddleName: "Yemalen",
      customerLastName: "Bamiduro",
      customerId: "SC0001",
      customerPhoneNumber: "+2348161561595",
      customerEmail: "customer@example.com",
      // Even if a caller accidentally passes a multi-word name, only First Name is rendered
      driverFirstName: "John SecretLastName",
      driverId: "SD0042",
      serviceType: "Ride",
      vehicleCategory: "Comfort Car",
      pickupAddress: "Ikorodu Roundabout, Lagos",
      dropoffAddress: "Victoria Island, Lagos",
      distanceKm: 22.4,
      durationMin: 38,
      totalFare: 5500,
      paymentMethod: "Wallet",
    });

    assert.equal(result.pageCount, 1, "Trip receipt PDF MUST be strictly 1 page");
    assert.ok(result.buffer.length > 1000, "PDF buffer must be non-empty");

    const pdfText = extractPdfPlainText(result.buffer);
    // Driver privacy: First Name + Driver ID present; last name & private info absent
    assert.ok(pdfText.includes("John (ID: SD0042)"), "Must show driver first name + ID");
    assert.ok(!pdfText.includes("SecretLastName"), "Must NEVER expose driver last name");
    // Corporate privacy & clean header/footer: NO street address, NO phone, NO RC Number, NO CAMA, NO internal policy box
    assert.ok(!pdfText.includes("Isiaka Jimoh"), "Must NEVER include office street address");
    assert.ok(!pdfText.includes("Tel:"), "Must NEVER include corporate phone number");
    assert.ok(!pdfText.includes("9991126"), "Must NEVER include RC number");
    assert.ok(!pdfText.includes("CAMA"), "Must NEVER include CAMA legal text");
    assert.ok(!pdfText.includes("privacy policy"), "Must NEVER include internal privacy policy box");
    assert.ok(pdfText.includes("SeSe"), "Must include SeSe emblem/watermark wordmark");
  });

  it("resolves non-zero fares across canonical fields and sanitizes raw enums and missing duration", async () => {
    assert.equal(resolvePositiveFare({ finalFare: 0, acceptedBidAmount: 4200, fare: 3800 }), 4200);
    assert.equal(resolvePositiveFare({ finalFare: 0, agreedFare: 0, estimatedFare: 2500 }), 2500);
    assert.equal(resolvePositiveFare({ amountPaid: 1850 }), 1850);
    assert.equal(resolvePositiveFare({ finalFare: 0, fare: 0 }), 0);

    assert.equal(formatServiceType("send_item"), "Send Item");
    assert.equal(formatServiceType("receive_item"), "Receive Item");
    assert.equal(formatServiceType("book_ride"), "Ride");
    assert.equal(formatVehicleCategory("motorcycle"), "Motorcycle");
    assert.equal(formatVehicleCategory("tricycle"), "Tricycle");
    assert.equal(formatPaymentMethod("cash"), "Cash");
    assert.equal(formatPaymentMethod("wallet"), "Wallet");
    assert.equal(formatDistanceAndDuration(19.2, undefined), "19.2 km");
    assert.equal(formatDistanceAndDuration(19.2, 0), "19.2 km");
    assert.equal(formatDistanceAndDuration(19.2, 27), "19.2 km • 27 mins");

    const pdf = await generateTripReceiptPdf({
      tripId: "TRIP00001",
      tripRef: "SESE-LTSJGXPM",
      completedAtLabel: "07 Dec 2026, 12:44 am",
      timezoneLabel: "Africa/Lagos",
      currencyCode: "NGN",
      currencySymbol: "₦",
      customerFirstName: "Micheal",
      customerLastName: "Bamiduro",
      customerId: "SC0001",
      customerPhoneNumber: "+2348161561592",
      customerEmail: "customer@example.com",
      driverFirstName: "SeSe",
      driverId: "SD0002",
      serviceType: "send_item",
      vehicleCategory: "motorcycle",
      pickupAddress: "Ikorodu, Lagos",
      dropoffAddress: "Ojota, Lagos",
      distanceKm: 19.2,
      durationMin: undefined,
      totalFare: 4500,
      paymentMethod: "cash",
    });
    const pdfText = extractPdfPlainText(pdf.buffer);
    assert.ok(pdfText.includes("NGN 4,500.00"), "Must render real non-zero fare");
    assert.ok(pdfText.includes("Send Item (Motorcycle)"), "Must humanize service & vehicle");
    assert.ok(pdfText.includes("Payment Method: Cash"), "Must humanize payment method");
    assert.ok(!pdfText.includes("send_item"), "Must NEVER leak raw send_item");
    assert.ok(!pdfText.includes("19.2 km  •  —"), "Must NEVER render trailing dash");
    assert.ok(pdfText.includes("19.2 km"), "Must render clean distance only when duration missing");
  });

  it("generates a strictly 1-page Driver Weekly Statement PDF with 7-day Monday-Sunday breakdown", async () => {
    const result = await generateDriverWeeklyPdf({
      statementRef: "SESE-DRV-2026-12-01-SD0042",
      generatedDateLabel: "07 Dec 2026, 12:05 am",
      weekRangeLabel: "Mon 30 Nov – Sun 06 Dec 2026",
      timezoneLabel: "Europe/London",
      currencyCode: "GBP",
      currencySymbol: "£",
      driverFullName: "John Adeyemi",
      driverId: "SD0042",
      vehicleType: "Comfort Car",
      plateNumber: "LDN-24-XYZ",
      currentRating: 4.95,
      ratingTrendNote: "Improved (+0.05 this week)",
      totalAssignedTrips: 15,
      completedTrips: 14,
      cancelledByDriver: 1,
      grossEarnings: 420.0,
      totalCommission: 63.0,
      netEarnings: 357.0,
      dailyBreakdown: [
        { dayLabel: "Monday", completedTrips: 2, cancelledTrips: 0, grossEarnings: 60, commission: 9, netEarnings: 51 },
        { dayLabel: "Tuesday", completedTrips: 2, cancelledTrips: 0, grossEarnings: 60, commission: 9, netEarnings: 51 },
        { dayLabel: "Wednesday", completedTrips: 2, cancelledTrips: 1, grossEarnings: 60, commission: 9, netEarnings: 51 },
        { dayLabel: "Thursday", completedTrips: 2, cancelledTrips: 0, grossEarnings: 60, commission: 9, netEarnings: 51 },
        { dayLabel: "Friday", completedTrips: 3, cancelledTrips: 0, grossEarnings: 90, commission: 13.5, netEarnings: 76.5 },
        { dayLabel: "Saturday", completedTrips: 2, cancelledTrips: 0, grossEarnings: 60, commission: 9, netEarnings: 51 },
        { dayLabel: "Sunday", completedTrips: 1, cancelledTrips: 0, grossEarnings: 30, commission: 4.5, netEarnings: 25.5 },
      ],
    });

    assert.equal(result.pageCount, 1, "Driver weekly PDF MUST be strictly 1 page");
    const pdfText = extractPdfPlainText(result.buffer);
    assert.ok(pdfText.includes("WEEKLY TOTAL"), "Must include Weekly Total row");
    assert.ok(!pdfText.includes("Isiaka Jimoh"), "Must NEVER include office street address");
  });

  it("generates a strictly 1-page Customer Weekly Summary PDF", async () => {
    const result = await generateCustomerWeeklyPdf({
      statementRef: "SESE-CUS-2026-12-01-SC0001",
      generatedDateLabel: "07 Dec 2026, 12:05 am",
      weekRangeLabel: "Mon 30 Nov – Sun 06 Dec 2026",
      timezoneLabel: "America/New_York",
      currencyCode: "USD",
      currencySymbol: "$",
      customerFullName: "Micheal Bamiduro",
      customerId: "SC0001",
      customerEmail: "customer@example.com",
      totalRequestedTrips: 5,
      completedTrips: 4,
      cancelledTrips: 1,
      totalSpent: 98.5,
      dailyBreakdown: [
        { dayLabel: "Monday", completedTrips: 1, cancelledTrips: 0, totalSpent: 25.0 },
        { dayLabel: "Tuesday", completedTrips: 0, cancelledTrips: 1, totalSpent: 0 },
        { dayLabel: "Wednesday", completedTrips: 1, cancelledTrips: 0, totalSpent: 22.5 },
        { dayLabel: "Thursday", completedTrips: 1, cancelledTrips: 0, totalSpent: 26.0 },
        { dayLabel: "Friday", completedTrips: 1, cancelledTrips: 0, totalSpent: 25.0 },
        { dayLabel: "Saturday", completedTrips: 0, cancelledTrips: 0, totalSpent: 0 },
        { dayLabel: "Sunday", completedTrips: 0, cancelledTrips: 0, totalSpent: 0 },
      ],
    });

    assert.equal(result.pageCount, 1, "Customer weekly PDF MUST be strictly 1 page");
  });

  it("enforces zero-activity skip math and accurate Monday–Sunday multi-timezone windows", () => {
    // Monday 2026-12-07 00:15 WAT (Africa/Lagos = UTC+1) => 2026-12-06T23:15:00Z
    const lagosMonday = new Date("2026-12-06T23:15:00Z");
    assert.equal(isWeeklyDispatchWindow(lagosMonday, "Africa/Lagos"), true);
    assert.equal(isWeeklyDispatchWindow(lagosMonday, "Europe/London"), false); // Sunday 23:15 GMT

    const window = getCompletedWeekWindowUtc(lagosMonday, "Africa/Lagos");
    assert.equal(window.weekKey, "2026-11-30_to_2026-12-06");
    // Mon 30 Nov 00:00 WAT == 2026-11-29T23:00:00Z
    assert.equal(window.startUtc.toISOString(), "2026-11-29T23:00:00.000Z");
    // Sun 06 Dec 23:59:59.999 WAT == 2026-12-06T22:59:59.999Z
    assert.equal(window.endUtc.toISOString(), "2026-12-06T22:59:59.999Z");

    // Zero-activity driver (only cancelled trips, 0 completed)
    const emptyDriverAgg = aggregateDriverWeeklyTrips(
      [
        {
          status: "cancelled_by_driver",
          createdAt: new Date("2026-12-02T10:00:00Z"),
          fare: 3000,
          commission: 0,
          netEarnings: 0,
          cancelledBy: "driver",
        },
      ],
      "Africa/Lagos"
    );
    assert.equal(emptyDriverAgg.completedTrips, 0);
    assert.equal(emptyDriverAgg.cancelledByDriver, 1);

    // Active customer math
    const custAgg = aggregateCustomerWeeklyTrips(
      [
        {
          status: "completed",
          completedAt: new Date("2026-12-01T12:00:00Z"), // Tuesday
          fare: 4500,
          commission: 0,
          netEarnings: 0,
        },
        {
          status: "cancelled_by_customer",
          createdAt: new Date("2026-12-03T12:00:00Z"), // Thursday
          fare: 3000,
          commission: 0,
          netEarnings: 0,
        },
      ],
      "Africa/Lagos"
    );
    assert.equal(custAgg.completedTrips, 1);
    assert.equal(custAgg.cancelledTrips, 1);
    assert.equal(custAgg.totalSpent, 4500);
    assert.equal(custAgg.dailyBreakdown[1].completedTrips, 1); // Tuesday
    assert.equal(custAgg.dailyBreakdown[3].cancelledTrips, 1); // Thursday
  });

  it("enforces strict First-4 / Last-4 API key masking across email and payment vaults", () => {
    assert.equal(
      maskFirst4Last4("re_AbCdEfGhIjKlMnOpQrStUvWx1234"),
      "re_A••••••••1234"
    );
    assert.equal(
      maskKeyPreview("OPAYPUB1234567890ABCD"),
      "OPAY••••••••ABCD"
    );
    assert.equal(
      maskKeyPreview("sk_live_9876543210fedcba"),
      "sk_l••••••••dcba"
    );
    // Normalizes legacy longer-prefix masks down to strict First-4 / Last-4
    assert.equal(
      maskFirst4Last4("sk_live_••••dcba"),
      "sk_l••••••••dcba"
    );
    assert.equal(maskFirst4Last4(""), "");
  });

  it("renders full branded inline HTML for all 3 email documents with watermark and strict privacy", () => {
    const tripHtml = renderTripReceiptHtml(
      {
        tripId: "TRIP99887766",
        tripRef: "SESE-TRIP9988",
        completedAtLabel: "05 Dec 2026, 02:15 pm",
        startedAtLabel: "05 Dec 2026, 01:37 pm",
        timezoneLabel: "Africa/Lagos",
        currencyCode: "NGN",
        currencySymbol: "₦",
        customerFirstName: "Micheal",
        customerMiddleName: "Yemalen",
        customerLastName: "Bamiduro",
        customerId: "SC0001",
        customerPhoneNumber: "+2348161561595",
        customerEmail: "customer@example.com",
        driverFirstName: "John SecretLastName",
        driverId: "SD0042",
        serviceType: "Ride",
        vehicleCategory: "Comfort Car",
        pickupAddress: "Ikorodu Roundabout, Lagos",
        dropoffAddress: "Victoria Island, Lagos",
        distanceKm: 22.4,
        durationMin: 38,
        totalFare: 5500,
        paymentMethod: "Wallet",
      },
      undefined,
      "Your receipt is shown below and attached as a 1-page PDF."
    );

    const logoAtt = getSeseInlineLogoAttachment();
    assert.ok(logoAtt !== null, "Inline CID logo attachment must be loadable");
    assert.equal(logoAtt?.contentId, SESE_LOGO_CID);

    assert.ok(tripHtml.includes("SESE"), "Must include brand lead");
    assert.ok(tripHtml.includes("TECHNOLOGY LTD"), "Must include company name");
    assert.ok(!tripHtml.includes("9991126"), "Must NEVER include RC number in HTML");
    assert.ok(!tripHtml.includes("CAMA"), "Must NEVER include CAMA legal line in HTML");
    assert.ok(!tripHtml.includes("Your receipt is shown below"), "Must NEVER render top intro paragraph");
    assert.ok(!tripHtml.includes("1-page official A4 PDF copy"), "Must NEVER include bottom PDF explanation");
    assert.ok(tripHtml.includes(SESE_WATERMARK_URL), "Must include centered watermark URL");
    assert.ok(tripHtml.includes(`cid:${SESE_LOGO_CID}`), "Must embed header emblem via inline CID");
    assert.ok(tripHtml.includes("VERIFIED COMPLETED TRIP"), "Must include verified badge");
    assert.ok(tripHtml.includes("John (ID: SD0042)"), "Must show driver first name + ID");
    assert.ok(!tripHtml.includes("SecretLastName"), "Must NEVER expose driver last name in HTML");
    assert.ok(!tripHtml.includes("Isiaka Jimoh"), "Must NEVER include corporate street address");
    assert.ok(!tripHtml.includes("Tel:"), "Must NEVER include corporate phone number");
    // Ensure document renders strictly ONCE
    const titleMatches = tripHtml.match(/OFFICIAL TRIP RECEIPT &amp; VERIFICATION CERTIFICATE/g) ?? [];
    assert.equal(titleMatches.length, 1, "HTML receipt MUST render strictly once");

    const driverHtml = renderDriverWeeklyHtml({
      statementRef: "SESE-DRV-2026-12-01-SD0042",
      generatedDateLabel: "07 Dec 2026, 12:05 am",
      weekRangeLabel: "Mon 30 Nov – Sun 06 Dec 2026",
      timezoneLabel: "Africa/Lagos",
      currencyCode: "NGN",
      currencySymbol: "₦",
      driverFullName: "John Adeyemi",
      driverId: "SD0042",
      vehicleType: "Comfort Car",
      plateNumber: "LAG-482-KY",
      currentRating: 4.95,
      ratingTrendNote: "Improved (+0.05 this week)",
      totalAssignedTrips: 15,
      completedTrips: 14,
      cancelledByDriver: 1,
      grossEarnings: 140000,
      totalCommission: 21000,
      netEarnings: 119000,
      dailyBreakdown: [
        { dayLabel: "Monday", completedTrips: 2, cancelledTrips: 0, grossEarnings: 20000, commission: 3000, netEarnings: 17000 },
        { dayLabel: "Tuesday", completedTrips: 2, cancelledTrips: 0, grossEarnings: 20000, commission: 3000, netEarnings: 17000 },
        { dayLabel: "Wednesday", completedTrips: 2, cancelledTrips: 1, grossEarnings: 20000, commission: 3000, netEarnings: 17000 },
        { dayLabel: "Thursday", completedTrips: 2, cancelledTrips: 0, grossEarnings: 20000, commission: 3000, netEarnings: 17000 },
        { dayLabel: "Friday", completedTrips: 3, cancelledTrips: 0, grossEarnings: 30000, commission: 4500, netEarnings: 25500 },
        { dayLabel: "Saturday", completedTrips: 2, cancelledTrips: 0, grossEarnings: 20000, commission: 3000, netEarnings: 17000 },
        { dayLabel: "Sunday", completedTrips: 1, cancelledTrips: 0, grossEarnings: 10000, commission: 1500, netEarnings: 8500 },
      ],
    });
    assert.ok(driverHtml.includes(SESE_WATERMARK_URL), "Driver HTML must include watermark");
    assert.ok(driverHtml.includes("WEEKLY TOTAL"), "Driver HTML must include WEEKLY TOTAL row");
    assert.ok(driverHtml.includes("Gross Trip Fares"), "Driver HTML must include Gross Trip Fares KPI");
    assert.ok(driverHtml.includes("Platform Fee (SeSe)"), "Driver HTML must include Platform Fee KPI");
    assert.ok(driverHtml.includes("Net Earnings (Pocket)"), "Driver HTML must include Net Earnings (Pocket) KPI");
    assert.ok(driverHtml.includes("Monday") && driverHtml.includes("Sunday"), "Driver HTML must include Mon–Sun rows");
    assert.ok(!driverHtml.includes("noreply@sesetech.com"), "Driver HTML must NEVER display noreply@sesetech.com");
    assert.ok(!driverHtml.includes("9991126"), "Driver HTML must NEVER display RC Number");
    assert.ok(!driverHtml.includes("Isiaka Jimoh"), "Driver HTML must NEVER include corporate street address");

    const customerHtml = renderCustomerWeeklyHtml({
      statementRef: "SESE-CUS-2026-12-01-SC0003",
      generatedDateLabel: "06 Dec 2026, 02:18 pm",
      weekRangeLabel: "Mon 30 Nov – Sun 06 Dec 2026",
      timezoneLabel: "Africa/Lagos",
      currencyCode: "NGN",
      currencySymbol: "₦",
      customerFullName: "SeSe Testing",
      customerId: "SC0003",
      customerEmail: "sesetesting3@gmail.com",
      totalRequestedTrips: 3,
      completedTrips: 2,
      cancelledTrips: 1,
      totalSpent: 9000,
      dailyBreakdown: [
        { dayLabel: "Monday", completedTrips: 0, cancelledTrips: 0, totalSpent: 0 },
        { dayLabel: "Tuesday", completedTrips: 0, cancelledTrips: 0, totalSpent: 0 },
        { dayLabel: "Wednesday", completedTrips: 0, cancelledTrips: 0, totalSpent: 0 },
        { dayLabel: "Thursday", completedTrips: 0, cancelledTrips: 0, totalSpent: 0 },
        { dayLabel: "Friday", completedTrips: 0, cancelledTrips: 0, totalSpent: 0 },
        { dayLabel: "Saturday", completedTrips: 1, cancelledTrips: 0, totalSpent: 4500 },
        { dayLabel: "Sunday", completedTrips: 1, cancelledTrips: 1, totalSpent: 4500 },
      ],
    });
    assert.ok(customerHtml.includes(SESE_WATERMARK_URL), "Customer HTML must include watermark");
    assert.ok(customerHtml.includes("WEEKLY CUSTOMER RIDE &amp; ACTIVITY SUMMARY"), "Customer HTML must include title");
    assert.ok(customerHtml.includes("WEEKLY TOTAL"), "Customer HTML must include WEEKLY TOTAL row");
    assert.ok(customerHtml.includes("₦9,000.00"), "Customer HTML must include formatted total spent");
    assert.ok(!customerHtml.includes("Isiaka Jimoh"), "Customer HTML must NEVER include corporate street address");
  });
});
