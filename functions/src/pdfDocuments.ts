import PDFDocument from "pdfkit";

/**
 * Branded 1-Page A4 PDF Generator Suite for SESE TECHNOLOGY LTD.
 *
 * Replicates the corporate letterhead of `SESE_TECHNOLOGY_LTD_Board_Resolution_OPay.pdf`:
 * - Warm cream-gold header band (#FFFBEB) with vector circular SeSe emblem
 * - Gold (#D4A017 / #D97706) + deep charcoal (#111827) typography
 * - RC Number badge pill (#FEF3C7 / #F59E0B)
 * - Strictly NO street address and NO phone number on any corporate header/footer
 * - Centered clearly visible (~13%) circular SeSe watermark behind body content
 * - Guaranteed single A4 page (`size: "A4"`, `bufferPages: true`, zero page spillover)
 */

export interface EmailDocumentTemplateConfig {
  // Global Sender & Branding
  senderName: string;
  senderEmail: string;
  replyToEmail: string;
  companyName: string;
  rcNumber: string;
  website: string;
  tagline: string;

  // 1. Customer Instant Trip Receipt
  tripReceiptEnabled: boolean;
  tripReceiptTitle: string;
  tripReceiptBadge: string;
  tripReceiptSubject: string;
  tripReceiptEmailBody: string;
  tripReceiptFooterNote: string;

  // 2. Driver Weekly Statement (Monday-Sunday)
  driverWeeklyEnabled: boolean;
  driverWeeklyTitle: string;
  driverWeeklySubject: string;
  driverWeeklyEmailBody: string;
  driverWeeklyFooterNote: string;

  // 3. Customer Weekly Summary (Monday-Sunday)
  customerWeeklyEnabled: boolean;
  customerWeeklyTitle: string;
  customerWeeklySubject: string;
  customerWeeklyEmailBody: string;
  customerWeeklyFooterNote: string;
}

export const DEFAULT_EMAIL_DOCUMENT_CONFIG: EmailDocumentTemplateConfig = {
  senderName: "SESE TECHNOLOGY LTD",
  senderEmail: "noreply@sesetech.com",
  replyToEmail: "support@sesetech.com",
  companyName: "SESE TECHNOLOGY LTD",
  rcNumber: "RC Number: 9991126",
  website: "www.sesetech.com",
  tagline: "Connect. Simply. Seamlessly.",

  tripReceiptEnabled: true,
  tripReceiptTitle: "OFFICIAL TRIP RECEIPT & VERIFICATION CERTIFICATE",
  tripReceiptBadge: "VERIFIED COMPLETED TRIP",
  tripReceiptSubject:
    "Your SeSe Ride Trip Receipt — {{tripRef}} (Verified Completed)",
  tripReceiptEmailBody:
    "Thank you for riding with SeSe Ride. Your official completed trip receipt and verification certificate is displayed below, and a downloadable 1-page PDF copy is also attached for your records.",
  tripReceiptFooterNote:
    "This receipt certifies that the trip above was completed on the SeSe Ride platform. For billing inquiries, reply to support@sesetech.com.",

  driverWeeklyEnabled: true,
  driverWeeklyTitle: "WEEKLY DRIVER EARNINGS & PERFORMANCE STATEMENT",
  driverWeeklySubject:
    "Your Weekly SeSe Driver Statement ({{weekRange}}) — Net Earned: {{netEarnings}}",
  driverWeeklyEmailBody:
    "Here is your weekly SeSe Ride driver earnings, platform commission, and performance statement for {{weekRange}}. Your full statement is displayed below, with a 1-page PDF copy attached.",
  driverWeeklyFooterNote:
    "Figures reflect completed trips in your local Monday–Sunday cycle. Commission rates follow active SeSe Hub regional settings.",

  customerWeeklyEnabled: true,
  customerWeeklyTitle: "WEEKLY CUSTOMER RIDE & ACTIVITY SUMMARY",
  customerWeeklySubject:
    "Your Weekly SeSe Ride Summary ({{weekRange}}) — {{completedTrips}} Completed Trips",
  customerWeeklyEmailBody:
    "Here is your weekly SeSe Ride trip and spend summary for {{weekRange}}. Your full statement is shown below, and a 1-page branded PDF copy is attached.",
  customerWeeklyFooterNote:
    "Summary covers your completed and cancelled trips during your local Monday–Sunday cycle. Reply to support@sesetech.com for assistance.",
};

export interface GeneratedPdfResult {
  buffer: Buffer;
  pageCount: number;
}

export interface TripReceiptPdfData {
  tripId: string;
  tripRef: string;
  completedAtLabel: string;
  startedAtLabel?: string;
  timezoneLabel: string;
  currencyCode: string;
  currencySymbol: string;
  // Customer full details
  customerFirstName: string;
  customerMiddleName?: string;
  customerLastName: string;
  customerId: string;
  customerPhoneNumber: string;
  customerEmail: string;
  // Driver PRIVACY-SAFE details ONLY (First Name + Driver ID — NEVER last name, phone, email, NIN)
  driverFirstName: string;
  driverId: string;
  // Trip route & fare
  serviceType: string;
  vehicleCategory: string;
  pickupAddress: string;
  dropoffAddress: string;
  distanceKm?: number;
  durationMin?: number;
  baseFare?: number;
  totalFare: number;
  paymentMethod: string;
  // Optional cross-border FX breakdown when buyerCurrencyCode != tripCurrencyCode
  buyerCurrencyCode?: string;
  buyerCurrencySymbol?: string;
  buyerChargedAmount?: number;
  appliedFxRate?: number;
}

export interface DailyDriverStat {
  dayLabel: string; // Monday .. Sunday
  completedTrips: number;
  cancelledTrips: number;
  grossEarnings: number;
  commission: number;
  netEarnings: number;
}

export interface DriverWeeklyPdfData {
  statementRef: string;
  generatedDateLabel: string;
  weekRangeLabel: string;
  timezoneLabel: string;
  currencyCode: string;
  currencySymbol: string;
  driverFullName: string;
  driverId: string;
  vehicleType: string;
  plateNumber: string;
  currentRating: number;
  ratingTrendNote: string;
  totalAssignedTrips: number;
  completedTrips: number;
  cancelledByDriver: number;
  grossEarnings: number;
  totalCommission: number;
  netEarnings: number;
  dailyBreakdown: DailyDriverStat[]; // 7 rows Monday..Sunday
}

export interface DailyCustomerStat {
  dayLabel: string; // Monday .. Sunday
  completedTrips: number;
  cancelledTrips: number;
  totalSpent: number;
}

export interface CustomerWeeklyPdfData {
  statementRef: string;
  generatedDateLabel: string;
  weekRangeLabel: string;
  timezoneLabel: string;
  currencyCode: string;
  currencySymbol: string;
  customerFullName: string;
  customerId: string;
  customerEmail: string;
  totalRequestedTrips: number;
  completedTrips: number;
  cancelledTrips: number;
  totalSpent: number;
  dailyBreakdown: DailyCustomerStat[]; // 7 rows Monday..Sunday
}

// ── Brand Palette (matched to SESE_TECHNOLOGY_LTD_Board_Resolution_OPay.pdf) ─
const COLORS = {
  gold: "#D4A017",
  goldDeep: "#C2850A",
  amber: "#F59E0B",
  headerBg: "#FFFBEB",
  pillBg: "#FEF3C7",
  tintBg: "#FEFCE8",
  charcoal: "#111827",
  bodyText: "#1F2937",
  muted: "#4B5563",
  border: "#E5E7EB",
  goldBorder: "#F3D37A",
  greenBg: "#ECFDF5",
  greenText: "#065F46",
  white: "#FFFFFF",
};

const PAGE_W = 595.28; // A4 width in pt
const PAGE_H = 841.89; // A4 height in pt
const MARGIN_X = 40;
const CONTENT_W = PAGE_W - MARGIN_X * 2;

/**
 * Formats currency cleanly using ASCII-safe prefixes/symbols that render cleanly
 * in PDFKit's standard Helvetica fonts (Helvetica lacks the Naira glyph ₦, so
 * NGN is rendered cleanly as "NGN 4,500" while USD/GBP/EUR use $/£/€ or code).
 */
export function formatPdfMoney(
  amount: number,
  currencyCode: string,
  currencySymbol?: string
): string {
  const safeAmt = Number.isFinite(amount) ? amount : 0;
  const formatted = safeAmt.toLocaleString("en-US", {
    minimumFractionDigits: 2,
    maximumFractionDigits: 2,
  });
  const code = (currencyCode || "NGN").trim().toUpperCase();
  // Standard PDF Helvetica supports $, £, €; for NGN/GHS/KES/etc. use crisp ISO code
  if (code === "USD" || currencySymbol === "$") return `$${formatted}`;
  if (code === "GBP" || currencySymbol === "£") return `£${formatted}`;
  if (code === "EUR" || currencySymbol === "€") return `€${formatted}`;
  return `${code} ${formatted}`;
}

export function formatEmailMoney(
  amount: number,
  currencyCode: string,
  currencySymbol?: string
): string {
  const safeAmt = Number.isFinite(amount) ? amount : 0;
  const formatted = safeAmt.toLocaleString("en-US", {
    minimumFractionDigits: 2,
    maximumFractionDigits: 2,
  });
  const sym = (currencySymbol ?? "").trim();
  if (sym) return `${sym}${formatted}`;
  const code = (currencyCode || "NGN").trim().toUpperCase();
  if (code === "NGN") return `₦${formatted}`;
  if (code === "USD") return `$${formatted}`;
  if (code === "GBP") return `£${formatted}`;
  if (code === "EUR") return `€${formatted}`;
  return `${code} ${formatted}`;
}

function truncateText(text: string, maxLen: number): string {
  const clean = String(text ?? "").replace(/\s+/g, " ").trim();
  if (clean.length <= maxLen) return clean;
  return `${clean.slice(0, maxLen - 1)}…`;
}

/**
 * Draws the vector circular SeSe emblem (outer faint ring, inner gold ring, bold SeSe text).
 */
function drawSeSeEmblem(
  doc: PDFKit.PDFDocument,
  cx: number,
  cy: number,
  radius: number,
  opacity = 1.0
) {
  doc.save();
  doc.fillOpacity(opacity).strokeOpacity(opacity);

  // Outer light gold halo ring
  doc
    .circle(cx, cy, radius)
    .lineWidth(Math.max(0.8, radius * 0.04))
    .strokeColor(COLORS.goldBorder)
    .stroke();

  // Inner primary gold ring
  doc
    .circle(cx, cy, radius * 0.82)
    .lineWidth(Math.max(1.2, radius * 0.075))
    .strokeColor(COLORS.gold)
    .stroke();

  // Centered "SeSe" wordmark
  const fontSize = Math.max(9, radius * 0.5);
  doc
    .font("Helvetica-Bold")
    .fontSize(fontSize)
    .fillColor(COLORS.goldDeep)
    .text("SeSe", cx - radius, cy - fontSize * 0.48, {
      width: radius * 2,
      align: "center",
      lineBreak: false,
    });

  doc.restore();
}

/**
 * Draws the centered circular SeSe watermark (~13% opacity) behind body content
 * so it is clearly recognizable while keeping all text and figures sharp.
 */
function drawSeseWatermark(doc: PDFKit.PDFDocument) {
  drawSeSeEmblem(doc, PAGE_W / 2, PAGE_H * 0.54, 155, 0.13);
}

/**
 * Draws the unified SESE TECHNOLOGY LTD corporate header (NO street address, NO phone number).
 * Returns the Y coordinate right below the header gold rule.
 */
function drawSeseLetterhead(
  doc: PDFKit.PDFDocument,
  tpl: EmailDocumentTemplateConfig
): number {
  const headerH = 92;

  // Warm cream header band
  doc.save();
  doc.rect(0, 0, PAGE_W, headerH).fill(COLORS.headerBg);

  // Top-left circular SeSe emblem
  drawSeSeEmblem(doc, MARGIN_X + 26, 46, 26, 1.0);

  // Company Title: "SESE" in gold + "TECHNOLOGY LTD" in charcoal
  const titleX = MARGIN_X + 64;
  const companyParts = (tpl.companyName || "SESE TECHNOLOGY LTD").trim();
  if (companyParts.toUpperCase().startsWith("SESE ")) {
    const rest = companyParts.slice(5);
    doc.font("Helvetica-Bold").fontSize(17).fillColor(COLORS.goldDeep);
    const seseW = doc.widthOfString("SESE ");
    doc.text("SESE ", titleX, 20, { lineBreak: false });
    doc
      .fillColor(COLORS.charcoal)
      .text(rest, titleX + seseW, 20, { lineBreak: false });
  } else {
    doc
      .font("Helvetica-Bold")
      .fontSize(17)
      .fillColor(COLORS.charcoal)
      .text(companyParts, titleX, 20, { lineBreak: false });
  }

  // RC Number badge pill on top right
  const rcLabel = tpl.rcNumber || "RC Number: 9991126";
  const pillW = 128;
  const pillH = 20;
  const pillX = PAGE_W - MARGIN_X - pillW;
  const pillY = 19;
  doc
    .roundedRect(pillX, pillY, pillW, pillH, 10)
    .fillAndStroke(COLORS.pillBg, COLORS.goldBorder);
  doc
    .font("Helvetica-Bold")
    .fontSize(8.5)
    .fillColor(COLORS.goldDeep)
    .text(rcLabel, pillX, pillY + 6, {
      width: pillW,
      align: "center",
      lineBreak: false,
    });

  // CAMA incorporation line
  doc
    .font("Helvetica-Bold")
    .fontSize(8.5)
    .fillColor(COLORS.bodyText)
    .text(
      "Incorporated under the Companies and Allied Matters Act (CAMA), 2020",
      titleX,
      43,
      { width: CONTENT_W - 64, lineBreak: false }
    );

  // Strict privacy contact line: business email & web ONLY (never street address or phone)
  const contactLine = `Email: ${tpl.senderEmail}  |  Support: ${tpl.replyToEmail}  |  Web: ${tpl.website}`;
  doc
    .font("Helvetica")
    .fontSize(8)
    .fillColor(COLORS.muted)
    .text(contactLine, titleX, 58, { width: CONTENT_W - 64, lineBreak: false });

  // Bottom solid gold divider rule
  doc
    .moveTo(0, headerH)
    .lineTo(PAGE_W, headerH)
    .lineWidth(2.2)
    .strokeColor(COLORS.amber)
    .stroke();

  doc.restore();
  return headerH + 14;
}

/**
 * Draws the unified corporate footer pinned cleanly to the bottom of Page 1.
 */
function drawSeseFooter(
  doc: PDFKit.PDFDocument,
  tpl: EmailDocumentTemplateConfig,
  footerNote?: string
) {
  const footerRuleY = PAGE_H - 42;

  doc.save();
  if (footerNote && footerNote.trim()) {
    doc
      .font("Helvetica")
      .fontSize(7.8)
      .fillColor(COLORS.muted)
      .text(truncateText(footerNote, 210), MARGIN_X, footerRuleY - 26, {
        width: CONTENT_W,
        align: "center",
      });
  }

  doc
    .moveTo(0, footerRuleY)
    .lineTo(PAGE_W, footerRuleY)
    .lineWidth(1.5)
    .strokeColor(COLORS.amber)
    .stroke();

  const rcShort = (tpl.rcNumber || "RC: 9991126").replace("RC Number:", "RC:");
  doc
    .font("Helvetica-Bold")
    .fontSize(7.5)
    .fillColor(COLORS.goldDeep)
    .text(
      `${tpl.companyName}  •  ${rcShort}  •  Official Automated Statement`,
      MARGIN_X,
      footerRuleY + 11,
      { width: CONTENT_W * 0.62, lineBreak: false }
    );

  doc
    .font("Helvetica")
    .fontSize(7.5)
    .fillColor(COLORS.muted)
    .text(
      `${tpl.tagline}  •  ${tpl.website}`,
      MARGIN_X + CONTENT_W * 0.5,
      footerRuleY + 11,
      { width: CONTENT_W * 0.5, align: "right", lineBreak: false }
    );

  doc.restore();
}

function drawSectionHeading(doc: PDFKit.PDFDocument, title: string, y: number): number {
  doc.save();
  doc.rect(MARGIN_X, y + 1, 3, 12).fill(COLORS.amber);
  doc
    .font("Helvetica-Bold")
    .fontSize(10.5)
    .fillColor(COLORS.charcoal)
    .text(title, MARGIN_X + 9, y + 1, { lineBreak: false });
  doc.restore();
  return y + 19;
}

function drawKeyValueTable(
  doc: PDFKit.PDFDocument,
  rows: Array<[string, string]>,
  startY: number,
  rowH = 22
): number {
  const labelW = 165;
  const valW = CONTENT_W - labelW;
  let y = startY;

  doc.save();
  for (const [label, value] of rows) {
    // Label cell
    doc
      .rect(MARGIN_X, y, labelW, rowH)
      .fillAndStroke(COLORS.tintBg, COLORS.border);
    // Value cell
    doc
      .rect(MARGIN_X + labelW, y, valW, rowH)
      .fillAndStroke(COLORS.white, COLORS.border);

    doc
      .font("Helvetica-Bold")
      .fontSize(8.8)
      .fillColor(COLORS.bodyText)
      .text(label, MARGIN_X + 8, y + 6.5, {
        width: labelW - 14,
        lineBreak: false,
      });

    doc
      .font("Helvetica")
      .fontSize(8.8)
      .fillColor(COLORS.charcoal)
      .text(truncateText(value || "—", 78), MARGIN_X + labelW + 8, y + 6.5, {
        width: valW - 14,
        lineBreak: false,
      });

    y += rowH;
  }
  doc.restore();
  return y;
}

function drawKpiRow(
  doc: PDFKit.PDFDocument,
  items: Array<{ label: string; value: string; accent?: boolean }>,
  y: number
): number {
  const gap = 8;
  const cardW = (CONTENT_W - gap * (items.length - 1)) / items.length;
  const cardH = 44;

  doc.save();
  items.forEach((item, idx) => {
    const x = MARGIN_X + idx * (cardW + gap);
    doc
      .roundedRect(x, y, cardW, cardH, 6)
      .fillAndStroke(
        item.accent ? COLORS.pillBg : COLORS.tintBg,
        item.accent ? COLORS.amber : COLORS.border
      );

    doc
      .font("Helvetica")
      .fontSize(7.5)
      .fillColor(COLORS.muted)
      .text(item.label, x + 7, y + 8, {
        width: cardW - 14,
        lineBreak: false,
      });

    doc
      .font("Helvetica-Bold")
      .fontSize(11)
      .fillColor(item.accent ? COLORS.goldDeep : COLORS.charcoal)
      .text(truncateText(item.value, 22), x + 7, y + 22, {
        width: cardW - 14,
        lineBreak: false,
      });
  });
  doc.restore();
  return y + cardH;
}

async function renderPdfToBuffer(
  drawFn: (doc: PDFKit.PDFDocument) => void
): Promise<GeneratedPdfResult> {
  return new Promise((resolve, reject) => {
    const doc = new PDFDocument({
      size: "A4",
      margins: { top: 0, bottom: 0, left: 0, right: 0 },
      autoFirstPage: true,
      bufferPages: true,
      compress: false, // keep streams inspectable & lightweight for tests/validation
    });

    const chunks: Buffer[] = [];
    let pageCount = 0;
    doc.on("data", (chunk: Buffer) => chunks.push(chunk));
    doc.on("end", () => {
      resolve({
        buffer: Buffer.concat(chunks),
        pageCount,
      });
    });
    doc.on("error", reject);

    try {
      drawFn(doc);
      // Capture buffered page count BEFORE doc.end() flushes the buffer
      pageCount = doc.bufferedPageRange().count;
      doc.end();
    } catch (err) {
      reject(err);
    }
  });
}

// ── 1. Customer Instant Completed-Trip Receipt & Verification Certificate ────

export async function generateTripReceiptPdf(
  data: TripReceiptPdfData,
  template: Partial<EmailDocumentTemplateConfig> = {}
): Promise<GeneratedPdfResult> {
  const tpl: EmailDocumentTemplateConfig = {
    ...DEFAULT_EMAIL_DOCUMENT_CONFIG,
    ...template,
  };

  return renderPdfToBuffer((doc) => {
    drawSeseWatermark(doc);
    let y = drawSeseLetterhead(doc, tpl);

    // Reference & Completed Date bar
    doc
      .font("Helvetica-Bold")
      .fontSize(8.8)
      .fillColor(COLORS.bodyText)
      .text(`REF: ${data.tripRef}`, MARGIN_X, y, { lineBreak: false });
    doc
      .font("Helvetica-Bold")
      .fontSize(8.8)
      .fillColor(COLORS.bodyText)
      .text(
        `Completed: ${data.completedAtLabel} (${data.timezoneLabel})`,
        MARGIN_X,
        y,
        { width: CONTENT_W, align: "right", lineBreak: false }
      );
    y += 16;
    doc
      .moveTo(MARGIN_X, y)
      .lineTo(PAGE_W - MARGIN_X, y)
      .lineWidth(0.75)
      .strokeColor(COLORS.border)
      .stroke();
    y += 14;

    // Centered Title & Verified Badge
    doc
      .font("Helvetica-Bold")
      .fontSize(13.5)
      .fillColor(COLORS.charcoal)
      .text(tpl.tripReceiptTitle, MARGIN_X, y, {
        width: CONTENT_W,
        align: "center",
      });
    y += 20;

    const badgeText = tpl.tripReceiptBadge || "VERIFIED COMPLETED TRIP";
    const badgeW = 190;
    const badgeX = (PAGE_W - badgeW) / 2;
    doc
      .roundedRect(badgeX, y, badgeW, 19, 9)
      .fillAndStroke(COLORS.greenBg, "#A7F3D0");
    doc
      .font("Helvetica-Bold")
      .fontSize(8.5)
      .fillColor(COLORS.greenText)
      .text(`✓  ${badgeText}`, badgeX, y + 5.5, {
        width: badgeW,
        align: "center",
        lineBreak: false,
      });
    y += 30;

    // Prominent Fare Highlight Banner (left gold accent bar)
    const boxH = 48;
    doc
      .rect(MARGIN_X, y, CONTENT_W, boxH)
      .fillAndStroke(COLORS.tintBg, COLORS.goldBorder);
    doc.rect(MARGIN_X, y, 4, boxH).fill(COLORS.amber);

    doc
      .font("Helvetica-Bold")
      .fontSize(8.5)
      .fillColor(COLORS.goldDeep)
      .text("TOTAL AMOUNT PAID", MARGIN_X + 14, y + 10, { lineBreak: false });
    doc
      .font("Helvetica-Bold")
      .fontSize(18)
      .fillColor(COLORS.charcoal)
      .text(
        formatPdfMoney(data.totalFare, data.currencyCode, data.currencySymbol),
        MARGIN_X + 14,
        y + 22,
        { lineBreak: false }
      );
    doc
      .font("Helvetica")
      .fontSize(8.8)
      .fillColor(COLORS.muted)
      .text(
        `Payment Method: ${data.paymentMethod || "Wallet / Cash"}\nService: ${data.serviceType} (${data.vehicleCategory})`,
        MARGIN_X + 240,
        y + 12,
        { width: CONTENT_W - 254, align: "right" }
      );
    y += boxH + 18;

    // Customer Details Section
    y = drawSectionHeading(doc, "Customer Information", y);
    const customerFullName = [
      data.customerFirstName,
      data.customerMiddleName ?? "",
      data.customerLastName,
    ]
      .map((s) => s.trim())
      .filter(Boolean)
      .join(" ");

    y = drawKeyValueTable(
      doc,
      [
        ["Customer Full Name", customerFullName || "SeSe Customer"],
        ["Customer ID", data.customerId || "—"],
        ["Phone Number", data.customerPhoneNumber || "—"],
        ["Email Address", data.customerEmail || "—"],
      ],
      y,
      21
    );
    y += 16;

    // Trip Route & Driver Verification Section (STRICT DRIVER PRIVACY RULE)
    y = drawSectionHeading(doc, "Trip & Verification Details", y);
    const safeDriverFirst =
      String(data.driverFirstName ?? "").trim().split(/\s+/)[0] || "Driver";
    const safeDriverId = String(data.driverId ?? "").trim() || "N/A";
    const completedByDriverLabel = `${safeDriverFirst} (ID: ${safeDriverId})`;

    const routeRows: Array<[string, string]> = [
      ["Trip Reference", data.tripRef],
      ["Completed by Driver", completedByDriverLabel],
      ["Pickup Location", data.pickupAddress || "—"],
      ["Drop-off Location", data.dropoffAddress || "—"],
      [
        "Distance & Duration",
        `${data.distanceKm != null ? `${data.distanceKm.toFixed(1)} km` : "—"}  •  ${
          data.durationMin != null ? `${Math.round(data.durationMin)} mins` : "—"
        }`,
      ],
      [
        "Completed Timestamp",
        `${data.completedAtLabel} (${data.timezoneLabel})`,
      ],
    ];
    y = drawKeyValueTable(doc, routeRows, y, 22);
    y += 16;

    // Verification Certificate Note
    doc
      .roundedRect(MARGIN_X, y, CONTENT_W, 44, 6)
      .fillAndStroke(COLORS.headerBg, COLORS.goldBorder);
    doc
      .font("Helvetica-Bold")
      .fontSize(8.5)
      .fillColor(COLORS.goldDeep)
      .text("OFFICIAL VERIFICATION CERTIFICATE", MARGIN_X + 12, y + 9, {
        lineBreak: false,
      });
    doc
      .font("Helvetica")
      .fontSize(8.2)
      .fillColor(COLORS.bodyText)
      .text(
        `This document verifies that Trip ${data.tripRef} was completed in full on the SeSe Ride platform by driver ${completedByDriverLabel}. Driver private contact records are withheld per SESE TECHNOLOGY LTD privacy policy.`,
        MARGIN_X + 12,
        y + 21,
        { width: CONTENT_W - 24 }
      );

    drawSeseFooter(doc, tpl, tpl.tripReceiptFooterNote);
  });
}

// ── 2. Driver Weekly Earnings, Commission & Performance Statement ────────────

export async function generateDriverWeeklyPdf(
  data: DriverWeeklyPdfData,
  template: Partial<EmailDocumentTemplateConfig> = {}
): Promise<GeneratedPdfResult> {
  const tpl: EmailDocumentTemplateConfig = {
    ...DEFAULT_EMAIL_DOCUMENT_CONFIG,
    ...template,
  };

  return renderPdfToBuffer((doc) => {
    drawSeseWatermark(doc);
    let y = drawSeseLetterhead(doc, tpl);

    // Ref & Date row
    doc
      .font("Helvetica-Bold")
      .fontSize(8.5)
      .fillColor(COLORS.bodyText)
      .text(`REF: ${data.statementRef}`, MARGIN_X, y, { lineBreak: false });
    doc
      .font("Helvetica-Bold")
      .fontSize(8.5)
      .fillColor(COLORS.bodyText)
      .text(`Statement Date: ${data.generatedDateLabel}`, MARGIN_X, y, {
        width: CONTENT_W,
        align: "right",
        lineBreak: false,
      });
    y += 15;
    doc
      .moveTo(MARGIN_X, y)
      .lineTo(PAGE_W - MARGIN_X, y)
      .lineWidth(0.75)
      .strokeColor(COLORS.border)
      .stroke();
    y += 12;

    // Title & Week Range
    doc
      .font("Helvetica-Bold")
      .fontSize(13)
      .fillColor(COLORS.charcoal)
      .text(tpl.driverWeeklyTitle, MARGIN_X, y, {
        width: CONTENT_W,
        align: "center",
      });
    y += 18;
    doc
      .font("Helvetica-Bold")
      .fontSize(9)
      .fillColor(COLORS.goldDeep)
      .text(
        `Cycle: ${data.weekRangeLabel}  •  Timezone: ${data.timezoneLabel}`,
        MARGIN_X,
        y,
        { width: CONTENT_W, align: "center" }
      );
    y += 20;

    // Driver Identity & Rating Card
    const cancelRate =
      data.totalAssignedTrips > 0
        ? ((data.cancelledByDriver / data.totalAssignedTrips) * 100).toFixed(1)
        : "0.0";

    y = drawKeyValueTable(
      doc,
      [
        ["Driver Full Name", data.driverFullName || "SeSe Driver"],
        ["Driver ID", data.driverId || "—"],
        [
          "Vehicle & Plate",
          `${data.vehicleType || "—"}  •  ${data.plateNumber || "—"}`,
        ],
        [
          "Current Rating & Trend",
          `${data.currentRating.toFixed(2)} / 5.00  —  ${data.ratingTrendNote}`,
        ],
      ],
      y,
      20
    );
    y += 14;

    // Weekly Summary KPI Cards (2 compact rows of 3)
    y = drawSectionHeading(doc, "Weekly Performance & Earnings Summary", y);
    y = drawKpiRow(
      doc,
      [
        { label: "TRIPS ASSIGNED", value: `${data.totalAssignedTrips}` },
        { label: "COMPLETED TRIPS", value: `${data.completedTrips}` },
        {
          label: "DRIVER CANCELLED",
          value: `${data.cancelledByDriver} (${cancelRate}%)`,
        },
      ],
      y
    );
    y += 8;
    y = drawKpiRow(
      doc,
      [
        {
          label: "GROSS EARNINGS",
          value: formatPdfMoney(
            data.grossEarnings,
            data.currencyCode,
            data.currencySymbol
          ),
        },
        {
          label: "PLATFORM COMMISSION",
          value: formatPdfMoney(
            data.totalCommission,
            data.currencyCode,
            data.currencySymbol
          ),
        },
        {
          label: "NET TAKE-HOME EARNINGS",
          value: formatPdfMoney(
            data.netEarnings,
            data.currencyCode,
            data.currencySymbol
          ),
          accent: true,
        },
      ],
      y
    );
    y += 16;

    // Compact Monday–Sunday Daily Breakdown Table
    y = drawSectionHeading(doc, "Monday – Sunday Daily Breakdown", y);

    const cols = [
      { label: "Day", w: 92, align: "left" as const },
      { label: "Completed", w: 68, align: "center" as const },
      { label: "Cancelled", w: 65, align: "center" as const },
      { label: "Gross Earned", w: 96, align: "right" as const },
      { label: "Commission", w: 92, align: "right" as const },
      { label: "Net Left Over", w: CONTENT_W - 413, align: "right" as const },
    ];

    const headerRowH = 22;
    let cx = MARGIN_X;
    for (const col of cols) {
      doc
        .rect(cx, y, col.w, headerRowH)
        .fillAndStroke(COLORS.pillBg, COLORS.goldBorder);
      doc
        .font("Helvetica-Bold")
        .fontSize(8)
        .fillColor(COLORS.charcoal)
        .text(col.label, cx + 5, y + 7, {
          width: col.w - 10,
          align: col.align,
          lineBreak: false,
        });
      cx += col.w;
    }
    y += headerRowH;

    const rowH = 21;
    for (let i = 0; i < data.dailyBreakdown.length; i++) {
      const row = data.dailyBreakdown[i];
      const bg = i % 2 === 0 ? COLORS.white : "#FAFAFA";
      const cells = [
        row.dayLabel,
        `${row.completedTrips}`,
        `${row.cancelledTrips}`,
        formatPdfMoney(row.grossEarnings, data.currencyCode, data.currencySymbol),
        formatPdfMoney(row.commission, data.currencyCode, data.currencySymbol),
        formatPdfMoney(row.netEarnings, data.currencyCode, data.currencySymbol),
      ];
      cx = MARGIN_X;
      cols.forEach((col, cIdx) => {
        doc.rect(cx, y, col.w, rowH).fillAndStroke(bg, COLORS.border);
        doc
          .font(cIdx === 0 || cIdx === 5 ? "Helvetica-Bold" : "Helvetica")
          .fontSize(8)
          .fillColor(COLORS.charcoal)
          .text(cells[cIdx], cx + 5, y + 6.5, {
            width: col.w - 10,
            align: col.align,
            lineBreak: false,
          });
        cx += col.w;
      });
      y += rowH;
    }

    // Bold Weekly Total Row
    const totalCells = [
      "WEEKLY TOTAL",
      `${data.completedTrips}`,
      `${data.cancelledByDriver}`,
      formatPdfMoney(data.grossEarnings, data.currencyCode, data.currencySymbol),
      formatPdfMoney(
        data.totalCommission,
        data.currencyCode,
        data.currencySymbol
      ),
      formatPdfMoney(data.netEarnings, data.currencyCode, data.currencySymbol),
    ];
    cx = MARGIN_X;
    cols.forEach((col, cIdx) => {
      doc
        .rect(cx, y, col.w, 24)
        .fillAndStroke(COLORS.tintBg, COLORS.goldBorder);
      doc
        .font("Helvetica-Bold")
        .fontSize(8.2)
        .fillColor(cIdx === 5 ? COLORS.goldDeep : COLORS.charcoal)
        .text(totalCells[cIdx], cx + 5, y + 8, {
          width: col.w - 10,
          align: col.align,
          lineBreak: false,
        });
      cx += col.w;
    });

    drawSeseFooter(doc, tpl, tpl.driverWeeklyFooterNote);
  });
}

// ── 3. Customer Weekly Ride & Spend Summary (Monday-Sunday) ──────────────────

export async function generateCustomerWeeklyPdf(
  data: CustomerWeeklyPdfData,
  template: Partial<EmailDocumentTemplateConfig> = {}
): Promise<GeneratedPdfResult> {
  const tpl: EmailDocumentTemplateConfig = {
    ...DEFAULT_EMAIL_DOCUMENT_CONFIG,
    ...template,
  };

  return renderPdfToBuffer((doc) => {
    drawSeseWatermark(doc);
    let y = drawSeseLetterhead(doc, tpl);

    // Ref & Date row
    doc
      .font("Helvetica-Bold")
      .fontSize(8.5)
      .fillColor(COLORS.bodyText)
      .text(`REF: ${data.statementRef}`, MARGIN_X, y, { lineBreak: false });
    doc
      .font("Helvetica-Bold")
      .fontSize(8.5)
      .fillColor(COLORS.bodyText)
      .text(`Statement Date: ${data.generatedDateLabel}`, MARGIN_X, y, {
        width: CONTENT_W,
        align: "right",
        lineBreak: false,
      });
    y += 15;
    doc
      .moveTo(MARGIN_X, y)
      .lineTo(PAGE_W - MARGIN_X, y)
      .lineWidth(0.75)
      .strokeColor(COLORS.border)
      .stroke();
    y += 12;

    // Title & Week Range
    doc
      .font("Helvetica-Bold")
      .fontSize(13)
      .fillColor(COLORS.charcoal)
      .text(tpl.customerWeeklyTitle, MARGIN_X, y, {
        width: CONTENT_W,
        align: "center",
      });
    y += 18;
    doc
      .font("Helvetica-Bold")
      .fontSize(9)
      .fillColor(COLORS.goldDeep)
      .text(
        `Cycle: ${data.weekRangeLabel}  •  Timezone: ${data.timezoneLabel}`,
        MARGIN_X,
        y,
        { width: CONTENT_W, align: "center" }
      );
    y += 22;

    // Customer Identity Table
    y = drawKeyValueTable(
      doc,
      [
        ["Customer Full Name", data.customerFullName || "SeSe Customer"],
        ["Customer ID", data.customerId || "—"],
        ["Email Address", data.customerEmail || "—"],
      ],
      y,
      22
    );
    y += 18;

    // Weekly KPIs
    y = drawSectionHeading(doc, "Weekly Ride & Spend Overview", y);
    y = drawKpiRow(
      doc,
      [
        { label: "TRIPS REQUESTED", value: `${data.totalRequestedTrips}` },
        { label: "COMPLETED TRIPS", value: `${data.completedTrips}` },
        { label: "CANCELLED TRIPS", value: `${data.cancelledTrips}` },
        {
          label: "TOTAL SPENT",
          value: formatPdfMoney(
            data.totalSpent,
            data.currencyCode,
            data.currencySymbol
          ),
          accent: true,
        },
      ],
      y
    );
    y += 20;

    // Compact Monday–Sunday Daily Breakdown Table
    y = drawSectionHeading(doc, "Monday – Sunday Daily Activity Breakdown", y);

    const cols = [
      { label: "Day", w: 145, align: "left" as const },
      { label: "Completed Trips", w: 115, align: "center" as const },
      { label: "Cancelled Trips", w: 115, align: "center" as const },
      { label: "Total Spent", w: CONTENT_W - 375, align: "right" as const },
    ];

    const headerRowH = 24;
    let cx = MARGIN_X;
    for (const col of cols) {
      doc
        .rect(cx, y, col.w, headerRowH)
        .fillAndStroke(COLORS.pillBg, COLORS.goldBorder);
      doc
        .font("Helvetica-Bold")
        .fontSize(8.5)
        .fillColor(COLORS.charcoal)
        .text(col.label, cx + 8, y + 8, {
          width: col.w - 16,
          align: col.align,
          lineBreak: false,
        });
      cx += col.w;
    }
    y += headerRowH;

    const rowH = 23;
    for (let i = 0; i < data.dailyBreakdown.length; i++) {
      const row = data.dailyBreakdown[i];
      const bg = i % 2 === 0 ? COLORS.white : "#FAFAFA";
      const cells = [
        row.dayLabel,
        `${row.completedTrips}`,
        `${row.cancelledTrips}`,
        formatPdfMoney(row.totalSpent, data.currencyCode, data.currencySymbol),
      ];
      cx = MARGIN_X;
      cols.forEach((col, cIdx) => {
        doc.rect(cx, y, col.w, rowH).fillAndStroke(bg, COLORS.border);
        doc
          .font(cIdx === 0 || cIdx === 3 ? "Helvetica-Bold" : "Helvetica")
          .fontSize(8.5)
          .fillColor(COLORS.charcoal)
          .text(cells[cIdx], cx + 8, y + 7.5, {
            width: col.w - 16,
            align: col.align,
            lineBreak: false,
          });
        cx += col.w;
      });
      y += rowH;
    }

    // Bold Weekly Total Row
    const totalCells = [
      "WEEKLY TOTAL",
      `${data.completedTrips}`,
      `${data.cancelledTrips}`,
      formatPdfMoney(data.totalSpent, data.currencyCode, data.currencySymbol),
    ];
    cx = MARGIN_X;
    cols.forEach((col, cIdx) => {
      doc
        .rect(cx, y, col.w, 26)
        .fillAndStroke(COLORS.tintBg, COLORS.goldBorder);
      doc
        .font("Helvetica-Bold")
        .fontSize(8.8)
        .fillColor(cIdx === 3 ? COLORS.goldDeep : COLORS.charcoal)
        .text(totalCells[cIdx], cx + 8, y + 8.5, {
          width: col.w - 16,
          align: col.align,
          lineBreak: false,
        });
      cx += col.w;
    });

    drawSeseFooter(doc, tpl, tpl.customerWeeklyFooterNote);
  });
}
