import {
  CustomerWeeklyPdfData,
  DEFAULT_EMAIL_DOCUMENT_CONFIG,
  DriverWeeklyPdfData,
  EmailDocumentTemplateConfig,
  TripReceiptPdfData,
  formatEmailMoney,
} from "./pdfDocuments";

/**
 * Email-safe responsive HTML document renderers matching the 1-page A4 PDF
 * suite (`pdfDocuments.ts`) for SESE TECHNOLOGY LTD.
 *
 * Design guarantees:
 * - Table-based layout (`max-width: 640px`) with inline CSS for Gmail, Apple Mail, and Outlook
 * - Unified corporate cream-gold header (#FFFBEB), RC Number pill, gold divider rule
 * - Strict Privacy: NEVER includes any physical street address or corporate phone number
 * - Centered circular SeSe logo watermark (~13% opacity pre-composited PNG over HTTPS + VML fallback)
 * - Customer Trip Receipt displays ONLY Driver First Name + Driver ID (never last name/phone/email/NIN)
 * - Paired with the attached 1-page A4 PDF so recipients can read inline immediately OR download/print
 */

export const SESE_WATERMARK_URL =
  "https://sesetech.com/assets/sese-watermark.png";
export const SESE_EMBLEM_URL =
  "https://sesetech.com/assets/sese-emblem.png";

function escapeHtml(raw: unknown): string {
  return String(raw ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

function mergeConfig(
  override?: Partial<EmailDocumentTemplateConfig>
): EmailDocumentTemplateConfig {
  return { ...DEFAULT_EMAIL_DOCUMENT_CONFIG, ...(override ?? {}) };
}

function splitCompanyBrand(companyName: string): {
  lead: string;
  rest: string;
} {
  const clean = (companyName || "SESE TECHNOLOGY LTD").trim();
  const upper = clean.toUpperCase();
  if (upper.startsWith("SESE ")) {
    return { lead: clean.slice(0, 4), rest: clean.slice(4) };
  }
  const parts = clean.split(/\s+/);
  return {
    lead: parts[0] || "SESE",
    rest: parts.length > 1 ? ` ${parts.slice(1).join(" ")}` : "",
  };
}

function renderCorporateHeaderHtml(tpl: EmailDocumentTemplateConfig): string {
  const { lead, rest } = splitCompanyBrand(tpl.companyName);
  const rcText = escapeHtml(tpl.rcNumber || "RC Number: 9991126");
  const senderEmail = escapeHtml(tpl.senderEmail || "noreply@sesetech.com");
  const replyToEmail = escapeHtml(tpl.replyToEmail || "support@sesetech.com");
  const website = escapeHtml(tpl.website || "www.sesetech.com");

  return `
  <tr>
    <td style="background-color:#FFFBEB;padding:18px 22px 14px 22px;border-bottom:3px solid #D4A017;">
      <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;">
        <tr>
          <td width="60" valign="middle" style="padding-right:12px;">
            <table role="presentation" width="52" height="52" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;border-radius:50%;border:2px solid #D4A017;background-color:#FFFDF5;">
              <tr>
                <td align="center" valign="middle" style="text-align:center;vertical-align:middle;font-family:Arial,Helvetica,sans-serif;font-size:13px;font-weight:800;color:#C2850A;line-height:1;">
                  <img src="${SESE_EMBLEM_URL}" width="48" height="48" alt="SeSe" style="display:block;border:0;outline:none;text-decoration:none;border-radius:50%;font-family:Arial,Helvetica,sans-serif;font-size:13px;font-weight:800;color:#C2850A;line-height:48px;text-align:center;" />
                </td>
              </tr>
            </table>
          </td>
          <td valign="middle" style="font-family:Arial,Helvetica,sans-serif;">
            <div style="font-size:18px;font-weight:800;letter-spacing:0.3px;line-height:1.2;color:#111827;">
              <span style="color:#D4A017;">${escapeHtml(lead)}</span>${escapeHtml(rest)}
            </div>
            <div style="font-size:11px;font-weight:700;color:#374151;margin-top:3px;line-height:1.3;">
              Incorporated under the Companies and Allied Matters Act (CAMA), 2020
            </div>
            <div style="font-size:10.5px;color:#4B5563;margin-top:4px;line-height:1.4;">
              Email: ${senderEmail} &nbsp;|&nbsp; Support: ${replyToEmail} &nbsp;|&nbsp; Web: ${website}
            </div>
          </td>
          <td align="right" valign="top" style="padding-left:8px;white-space:nowrap;">
            <span style="display:inline-block;background-color:#FEF3C7;border:1px solid #F3D37A;border-radius:999px;padding:5px 12px;font-family:Arial,Helvetica,sans-serif;font-size:11px;font-weight:700;color:#C2850A;white-space:nowrap;">
              ${rcText}
            </span>
          </td>
        </tr>
      </table>
    </td>
  </tr>`;
}

function renderCorporateFooterHtml(
  tpl: EmailDocumentTemplateConfig,
  footerNote: string
): string {
  const company = escapeHtml(tpl.companyName || "SESE TECHNOLOGY LTD");
  const rcShort = escapeHtml(
    (tpl.rcNumber || "RC Number: 9991126").replace(/^RC\s*Number:\s*/i, "RC: ")
  );
  const tagline = escapeHtml(tpl.tagline || "Connect. Simply. Seamlessly.");
  const website = escapeHtml(tpl.website || "www.sesetech.com");

  return `
  <tr>
    <td style="padding:14px 22px 12px 22px;background-color:#FFFFFF;border-top:1px solid #E5E7EB;">
      <p style="margin:0 0 8px 0;font-family:Arial,Helvetica,sans-serif;font-size:11px;line-height:1.5;color:#4B5563;text-align:center;">
        ${escapeHtml(footerNote)}
      </p>
      <p style="margin:0;font-family:Arial,Helvetica,sans-serif;font-size:10.5px;line-height:1.4;color:#6B7280;text-align:center;">
        A 1-page official A4 PDF copy of this statement is also attached for downloading, printing, or forwarding.
      </p>
    </td>
  </tr>
  <tr>
    <td style="background-color:#FFFBEB;padding:10px 22px;border-top:2px solid #D4A017;">
      <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;">
        <tr>
          <td align="left" style="font-family:Arial,Helvetica,sans-serif;font-size:10.5px;font-weight:700;color:#C2850A;">
            ${company} &bull; ${rcShort} &bull; Official Automated Statement
          </td>
          <td align="right" style="font-family:Arial,Helvetica,sans-serif;font-size:10.5px;color:#4B5563;">
            ${tagline} &bull; ${website}
          </td>
        </tr>
      </table>
    </td>
  </tr>`;
}

function wrapDocumentShell(params: {
  tpl: EmailDocumentTemplateConfig;
  preheader: string;
  introText?: string;
  bodyInnerHtml: string;
  footerNote: string;
}): string {
  const { tpl, preheader, introText, bodyInnerHtml, footerNote } = params;
  const introBlock =
    introText && introText.trim().length > 0
      ? `
      <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="max-width:640px;margin:0 auto 12px auto;">
        <tr>
          <td style="font-family:Arial,Helvetica,sans-serif;font-size:13.5px;line-height:1.55;color:#374151;padding:0 4px;">
            ${escapeHtml(introText.trim())}
          </td>
        </tr>
      </table>`
      : "";

  return `<!DOCTYPE html>
<html lang="en" xmlns:v="urn:schemas-microsoft-com:vml" xmlns:o="urn:schemas-microsoft-com:office:office">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width,initial-scale=1.0" />
  <title>${escapeHtml(tpl.companyName)}</title>
</head>
<body style="margin:0;padding:0;background-color:#F3F4F6;font-family:Arial,Helvetica,sans-serif;-webkit-font-smoothing:antialiased;">
  <div style="display:none;max-height:0;overflow:hidden;opacity:0;mso-hide:all;">
    ${escapeHtml(preheader)}
  </div>
  <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="background-color:#F3F4F6;padding:18px 10px;">
    <tr>
      <td align="center">
        ${introBlock}
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="max-width:640px;width:100%;background-color:#FFFFFF;border:1px solid #F3D37A;border-radius:12px;overflow:hidden;border-collapse:separate;">
          ${renderCorporateHeaderHtml(tpl)}
          <tr>
            <td background="${SESE_WATERMARK_URL}" style="padding:18px 22px 20px 22px;background-color:#FFFFFF;background-image:url('${SESE_WATERMARK_URL}');background-repeat:no-repeat;background-position:center center;background-size:280px 280px;">
              <!--[if gte mso 9]>
              <v:rect xmlns:v="urn:schemas-microsoft-com:vml" fill="true" stroke="false" style="width:596px;">
                <v:fill type="frame" src="${SESE_WATERMARK_URL}" color="#FFFFFF" />
                <v:textbox style="mso-fit-shape-to-text:true" inset="0,0,0,0">
              <![endif]-->
              ${bodyInnerHtml}
              <!--[if gte mso 9]>
                </v:textbox>
              </v:rect>
              <![endif]-->
            </td>
          </tr>
          ${renderCorporateFooterHtml(tpl, footerNote)}
        </table>
      </td>
    </tr>
  </table>
</body>
</html>`;
}

function renderSectionHeading(title: string): string {
  return `
  <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="margin:14px 0 8px 0;border-collapse:collapse;">
    <tr>
      <td width="4" style="background-color:#D4A017;border-radius:2px;">&nbsp;</td>
      <td style="padding-left:8px;font-family:Arial,Helvetica,sans-serif;font-size:12.5px;font-weight:700;color:#111827;">
        ${escapeHtml(title)}
      </td>
    </tr>
  </table>`;
}

function renderKeyValueRows(rows: Array<[string, string]>): string {
  const trs = rows
    .map(
      ([label, value]) => `
    <tr>
      <td width="34%" style="padding:7px 10px;background-color:rgba(255,251,235,0.78);border-bottom:1px solid #E5E7EB;font-family:Arial,Helvetica,sans-serif;font-size:11.5px;font-weight:700;color:#1F2937;">
        ${escapeHtml(label)}
      </td>
      <td width="66%" style="padding:7px 10px;background-color:transparent;border-bottom:1px solid #E5E7EB;font-family:Arial,Helvetica,sans-serif;font-size:11.5px;color:#111827;">
        ${escapeHtml(value)}
      </td>
    </tr>`
    )
    .join("");

  return `
  <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;border:1px solid #E5E7EB;border-radius:6px;">
    ${trs}
  </table>`;
}

// =============================================================================
// 1. CUSTOMER INSTANT COMPLETED-TRIP RECEIPT & VERIFICATION CERTIFICATE (HTML)
// =============================================================================
export function renderTripReceiptHtml(
  data: TripReceiptPdfData,
  configOverride?: Partial<EmailDocumentTemplateConfig>,
  introText?: string
): string {
  const tpl = mergeConfig(configOverride);

  const customerFullName = [
    data.customerFirstName,
    data.customerMiddleName,
    data.customerLastName,
  ]
    .map((s) => (s ?? "").trim())
    .filter(Boolean)
    .join(" ");

  // STRICT PRIVACY: ONLY Driver First Name + Driver ID — NEVER last name, phone, email, or NIN
  const safeDriverFirstName =
    (data.driverFirstName || "Driver").trim().split(/\s+/)[0] || "Driver";
  const driverAttribution = `${safeDriverFirstName} (ID: ${data.driverId || "N/A"})`;

  const totalFareFormatted = formatEmailMoney(
    data.totalFare,
    data.currencyCode,
    data.currencySymbol
  );
  const crossBorderSubtitle =
    data.buyerCurrencyCode &&
    data.buyerCurrencyCode.toUpperCase() !== data.currencyCode.toUpperCase() &&
    typeof data.buyerChargedAmount === "number" &&
    data.buyerChargedAmount > 0
      ? `≈ ${formatEmailMoney(
          data.buyerChargedAmount,
          data.buyerCurrencyCode,
          data.buyerCurrencySymbol
        )} ${data.buyerCurrencyCode.toUpperCase()}`
      : "";

  const routeRows: Array<[string, string]> = [
    ["Pickup Location", data.pickupAddress || "—"],
    ["Drop-off Location", data.dropoffAddress || "—"],
  ];
  if (data.startedAtLabel) {
    routeRows.push(["Booking / Pickup Time", data.startedAtLabel]);
  }
  routeRows.push([
    "Completion Time",
    `${data.completedAtLabel} (${data.timezoneLabel})`,
  ]);
  if (typeof data.distanceKm === "number" || typeof data.durationMin === "number") {
    const parts: string[] = [];
    if (typeof data.distanceKm === "number") {
      parts.push(`${data.distanceKm.toFixed(1)} km`);
    }
    if (typeof data.durationMin === "number") {
      parts.push(`${Math.round(data.durationMin)} mins`);
    }
    routeRows.push(["Distance & Duration", parts.join(" • ")]);
  }

  const bodyInnerHtml = `
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;margin-bottom:10px;">
      <tr>
        <td align="left" style="font-family:Arial,Helvetica,sans-serif;font-size:10.5px;font-weight:700;color:#374151;">
          REF: ${escapeHtml(data.tripRef)}
        </td>
        <td align="right" style="font-family:Arial,Helvetica,sans-serif;font-size:10.5px;color:#4B5563;">
          Completed: ${escapeHtml(data.completedAtLabel)} (${escapeHtml(data.timezoneLabel)})
        </td>
      </tr>
    </table>

    <div style="text-align:center;margin:6px 0 14px 0;">
      <div style="font-family:Arial,Helvetica,sans-serif;font-size:15px;font-weight:800;color:#111827;letter-spacing:0.2px;">
        ${escapeHtml(tpl.tripReceiptTitle)}
      </div>
      <div style="margin-top:6px;">
        <span style="display:inline-block;background-color:#ECFDF5;border:1px solid #A7F3D0;border-radius:999px;padding:4px 12px;font-family:Arial,Helvetica,sans-serif;font-size:10.5px;font-weight:800;color:#065F46;letter-spacing:0.3px;">
          &#10003; ${escapeHtml(tpl.tripReceiptBadge || "VERIFIED COMPLETED TRIP")}
        </span>
      </div>
    </div>

    ${renderSectionHeading("Customer Details")}
    ${renderKeyValueRows([
      ["Customer Full Name", customerFullName || "SeSe Customer"],
      ["Customer ID", data.customerId || "N/A"],
      ["Phone Number", data.customerPhoneNumber || "—"],
      ["Email Address", data.customerEmail || "—"],
    ])}

    ${renderSectionHeading("Trip & Fare Summary")}
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="border-collapse:separate;border-spacing:6px 0;margin:0 -6px;">
      <tr>
        <td width="32%" valign="top" style="background-color:rgba(255,251,235,0.82);border:1px solid #E5E7EB;border-radius:8px;padding:10px 10px;">
          <div style="font-family:Arial,Helvetica,sans-serif;font-size:9.5px;font-weight:700;color:#4B5563;text-transform:uppercase;">Service Type</div>
          <div style="font-family:Arial,Helvetica,sans-serif;font-size:13px;font-weight:800;color:#111827;margin-top:4px;">${escapeHtml(data.serviceType || "Ride")}</div>
          <div style="font-family:Arial,Helvetica,sans-serif;font-size:10.5px;color:#4B5563;margin-top:2px;">${escapeHtml(data.vehicleCategory || "Standard")}</div>
        </td>
        <td width="32%" valign="top" style="background-color:rgba(255,251,235,0.82);border:1px solid #E5E7EB;border-radius:8px;padding:10px 10px;">
          <div style="font-family:Arial,Helvetica,sans-serif;font-size:9.5px;font-weight:700;color:#4B5563;text-transform:uppercase;">Payment Method</div>
          <div style="font-family:Arial,Helvetica,sans-serif;font-size:13px;font-weight:800;color:#111827;margin-top:4px;">${escapeHtml(data.paymentMethod || "Wallet / Cash")}</div>
          <div style="font-family:Arial,Helvetica,sans-serif;font-size:10.5px;color:#065F46;font-weight:700;margin-top:2px;">Paid &amp; Verified</div>
        </td>
        <td width="36%" valign="top" style="background-color:rgba(254,243,199,0.9);border:1.5px solid #D4A017;border-radius:8px;padding:10px 10px;">
          <div style="font-family:Arial,Helvetica,sans-serif;font-size:9.5px;font-weight:700;color:#92400E;text-transform:uppercase;">Total Fare Paid</div>
          <div style="font-family:Arial,Helvetica,sans-serif;font-size:16px;font-weight:800;color:#C2850A;margin-top:4px;">${escapeHtml(totalFareFormatted)}</div>
          ${crossBorderSubtitle ? `<div style="font-family:Arial,Helvetica,sans-serif;font-size:10px;font-weight:700;color:#78350F;margin-top:3px;">(${escapeHtml(crossBorderSubtitle)})</div>` : ""}
        </td>
      </tr>
    </table>

    ${renderSectionHeading("Route & Timestamps")}
    ${renderKeyValueRows(routeRows)}

    ${renderSectionHeading("Driver Attribution")}
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;background-color:rgba(255,251,235,0.82);border:1px solid #F3D37A;border-radius:8px;">
      <tr>
        <td style="padding:10px 12px;font-family:Arial,Helvetica,sans-serif;font-size:12px;color:#111827;">
          <strong>Completed by Driver:</strong> ${escapeHtml(driverAttribution)}
        </td>
      </tr>
    </table>
  `;

  return wrapDocumentShell({
    tpl,
    preheader: `Official SeSe Trip Receipt (${data.tripRef}) — Total Paid: ${totalFareFormatted}`,
    introText,
    bodyInnerHtml,
    footerNote: tpl.tripReceiptFooterNote,
  });
}

// =============================================================================
// 2. DRIVER WEEKLY EARNINGS, COMMISSION & PERFORMANCE STATEMENT (HTML)
// =============================================================================
export function renderDriverWeeklyHtml(
  data: DriverWeeklyPdfData,
  configOverride?: Partial<EmailDocumentTemplateConfig>,
  introText?: string
): string {
  const tpl = mergeConfig(configOverride);
  const fmt = (n: number) =>
    formatEmailMoney(n, data.currencyCode, data.currencySymbol);

  const ratingLabel = `${(data.currentRating ?? 5.0).toFixed(2)} ★ — ${data.ratingTrendNote || "Steady performance this week"}`;

  const dailyRowsHtml = (data.dailyBreakdown ?? [])
    .map(
      (d) => `
    <tr>
      <td style="padding:7px 8px;border-bottom:1px solid #E5E7EB;font-family:Arial,Helvetica,sans-serif;font-size:11px;font-weight:700;color:#111827;">${escapeHtml(d.dayLabel)}</td>
      <td align="center" style="padding:7px 6px;border-bottom:1px solid #E5E7EB;font-family:Arial,Helvetica,sans-serif;font-size:11px;color:#1F2937;">${d.completedTrips}</td>
      <td align="center" style="padding:7px 6px;border-bottom:1px solid #E5E7EB;font-family:Arial,Helvetica,sans-serif;font-size:11px;color:#1F2937;">${d.cancelledTrips}</td>
      <td align="right" style="padding:7px 6px;border-bottom:1px solid #E5E7EB;font-family:Arial,Helvetica,sans-serif;font-size:11px;color:#1F2937;">${escapeHtml(fmt(d.grossEarnings))}</td>
      <td align="right" style="padding:7px 6px;border-bottom:1px solid #E5E7EB;font-family:Arial,Helvetica,sans-serif;font-size:11px;color:#6B7280;">${escapeHtml(fmt(d.commission))}</td>
      <td align="right" style="padding:7px 8px;border-bottom:1px solid #E5E7EB;font-family:Arial,Helvetica,sans-serif;font-size:11px;font-weight:700;color:#111827;">${escapeHtml(fmt(d.netEarnings))}</td>
    </tr>`
    )
    .join("");

  const bodyInnerHtml = `
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;margin-bottom:10px;">
      <tr>
        <td align="left" style="font-family:Arial,Helvetica,sans-serif;font-size:10.5px;font-weight:700;color:#374151;">
          REF: ${escapeHtml(data.statementRef)}
        </td>
        <td align="right" style="font-family:Arial,Helvetica,sans-serif;font-size:10.5px;color:#4B5563;">
          Statement Date: ${escapeHtml(data.generatedDateLabel)}
        </td>
      </tr>
    </table>

    <div style="text-align:center;margin:6px 0 14px 0;">
      <div style="font-family:Arial,Helvetica,sans-serif;font-size:15px;font-weight:800;color:#111827;letter-spacing:0.2px;">
        ${escapeHtml(tpl.driverWeeklyTitle)}
      </div>
      <div style="font-family:Arial,Helvetica,sans-serif;font-size:11.5px;font-weight:700;color:#C2850A;margin-top:4px;">
        Cycle: ${escapeHtml(data.weekRangeLabel)} &bull; Timezone: ${escapeHtml(data.timezoneLabel)}
      </div>
    </div>

    ${renderKeyValueRows([
      ["Driver Full Name", data.driverFullName || "SeSe Driver"],
      ["Driver ID", data.driverId || "N/A"],
      ["Vehicle / Plate", `${data.vehicleType || "Vehicle"} (${data.plateNumber || "—"})`],
      ["Current Rating & Status", ratingLabel],
    ])}

    ${renderSectionHeading("Weekly Earnings & Trip Overview")}
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="border-collapse:separate;border-spacing:6px 0;margin:0 -6px;">
      <tr>
        <td width="23%" valign="top" style="background-color:rgba(255,251,235,0.82);border:1px solid #E5E7EB;border-radius:8px;padding:9px 8px;">
          <div style="font-family:Arial,Helvetica,sans-serif;font-size:9px;font-weight:700;color:#4B5563;text-transform:uppercase;">Trips Received</div>
          <div style="font-family:Arial,Helvetica,sans-serif;font-size:15px;font-weight:800;color:#111827;margin-top:4px;">${data.totalAssignedTrips}</div>
        </td>
        <td width="23%" valign="top" style="background-color:rgba(255,251,235,0.82);border:1px solid #E5E7EB;border-radius:8px;padding:9px 8px;">
          <div style="font-family:Arial,Helvetica,sans-serif;font-size:9px;font-weight:700;color:#4B5563;text-transform:uppercase;">Completed Trips</div>
          <div style="font-family:Arial,Helvetica,sans-serif;font-size:15px;font-weight:800;color:#065F46;margin-top:4px;">${data.completedTrips}</div>
        </td>
        <td width="23%" valign="top" style="background-color:rgba(255,251,235,0.82);border:1px solid #E5E7EB;border-radius:8px;padding:9px 8px;">
          <div style="font-family:Arial,Helvetica,sans-serif;font-size:9px;font-weight:700;color:#4B5563;text-transform:uppercase;">Cancelled Trips</div>
          <div style="font-family:Arial,Helvetica,sans-serif;font-size:15px;font-weight:800;color:#111827;margin-top:4px;">${data.cancelledByDriver}</div>
        </td>
        <td width="31%" valign="top" style="background-color:rgba(254,243,199,0.9);border:1.5px solid #D4A017;border-radius:8px;padding:9px 8px;">
          <div style="font-family:Arial,Helvetica,sans-serif;font-size:9px;font-weight:700;color:#92400E;text-transform:uppercase;">Net Take-Home Left Over</div>
          <div style="font-family:Arial,Helvetica,sans-serif;font-size:14.5px;font-weight:800;color:#C2850A;margin-top:4px;">${escapeHtml(fmt(data.netEarnings))}</div>
        </td>
      </tr>
    </table>

    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="margin-top:8px;border-collapse:collapse;background-color:rgba(255,251,235,0.82);border:1px solid #E5E7EB;border-radius:6px;">
      <tr>
        <td align="left" style="padding:7px 10px;font-family:Arial,Helvetica,sans-serif;font-size:11px;color:#374151;">
          <strong>Gross Earnings:</strong> ${escapeHtml(fmt(data.grossEarnings))}
        </td>
        <td align="right" style="padding:7px 10px;font-family:Arial,Helvetica,sans-serif;font-size:11px;color:#374151;">
          <strong>Platform Commission:</strong> ${escapeHtml(fmt(data.totalCommission))}
        </td>
      </tr>
    </table>

    ${renderSectionHeading("Monday – Sunday Daily Breakdown")}
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;border:1px solid #F3D37A;">
      <thead>
        <tr style="background-color:rgba(254,243,199,0.92);">
          <th align="left" style="padding:8px 8px;border-bottom:1.5px solid #D4A017;font-family:Arial,Helvetica,sans-serif;font-size:10.5px;font-weight:700;color:#111827;">Day</th>
          <th align="center" style="padding:8px 6px;border-bottom:1.5px solid #D4A017;font-family:Arial,Helvetica,sans-serif;font-size:10.5px;font-weight:700;color:#111827;">Completed</th>
          <th align="center" style="padding:8px 6px;border-bottom:1.5px solid #D4A017;font-family:Arial,Helvetica,sans-serif;font-size:10.5px;font-weight:700;color:#111827;">Cancelled</th>
          <th align="right" style="padding:8px 6px;border-bottom:1.5px solid #D4A017;font-family:Arial,Helvetica,sans-serif;font-size:10.5px;font-weight:700;color:#111827;">Gross Earned</th>
          <th align="right" style="padding:8px 6px;border-bottom:1.5px solid #D4A017;font-family:Arial,Helvetica,sans-serif;font-size:10.5px;font-weight:700;color:#111827;">Commission</th>
          <th align="right" style="padding:8px 8px;border-bottom:1.5px solid #D4A017;font-family:Arial,Helvetica,sans-serif;font-size:10.5px;font-weight:700;color:#111827;">Net Left Over</th>
        </tr>
      </thead>
      <tbody>
        ${dailyRowsHtml}
        <tr style="background-color:rgba(255,251,235,0.92);">
          <td style="padding:8px 8px;border-top:1.5px solid #D4A017;font-family:Arial,Helvetica,sans-serif;font-size:11.5px;font-weight:800;color:#111827;">WEEKLY TOTAL</td>
          <td align="center" style="padding:8px 6px;border-top:1.5px solid #D4A017;font-family:Arial,Helvetica,sans-serif;font-size:11.5px;font-weight:800;color:#111827;">${data.completedTrips}</td>
          <td align="center" style="padding:8px 6px;border-top:1.5px solid #D4A017;font-family:Arial,Helvetica,sans-serif;font-size:11.5px;font-weight:800;color:#111827;">${data.cancelledByDriver}</td>
          <td align="right" style="padding:8px 6px;border-top:1.5px solid #D4A017;font-family:Arial,Helvetica,sans-serif;font-size:11.5px;font-weight:800;color:#111827;">${escapeHtml(fmt(data.grossEarnings))}</td>
          <td align="right" style="padding:8px 6px;border-top:1.5px solid #D4A017;font-family:Arial,Helvetica,sans-serif;font-size:11.5px;font-weight:800;color:#4B5563;">${escapeHtml(fmt(data.totalCommission))}</td>
          <td align="right" style="padding:8px 8px;border-top:1.5px solid #D4A017;font-family:Arial,Helvetica,sans-serif;font-size:11.5px;font-weight:800;color:#C2850A;">${escapeHtml(fmt(data.netEarnings))}</td>
        </tr>
      </tbody>
    </table>
  `;

  return wrapDocumentShell({
    tpl,
    preheader: `Weekly SeSe Driver Statement (${data.weekRangeLabel}) — Net Take-Home: ${fmt(data.netEarnings)}`,
    introText,
    bodyInnerHtml,
    footerNote: tpl.driverWeeklyFooterNote,
  });
}

// =============================================================================
// 3. CUSTOMER WEEKLY RIDE & ACTIVITY SUMMARY (HTML)
// =============================================================================
export function renderCustomerWeeklyHtml(
  data: CustomerWeeklyPdfData,
  configOverride?: Partial<EmailDocumentTemplateConfig>,
  introText?: string
): string {
  const tpl = mergeConfig(configOverride);
  const fmt = (n: number) =>
    formatEmailMoney(n, data.currencyCode, data.currencySymbol);

  const dailyRowsHtml = (data.dailyBreakdown ?? [])
    .map(
      (d) => `
    <tr>
      <td style="padding:8px 10px;border-bottom:1px solid #E5E7EB;font-family:Arial,Helvetica,sans-serif;font-size:11.5px;font-weight:700;color:#111827;">${escapeHtml(d.dayLabel)}</td>
      <td align="center" style="padding:8px 8px;border-bottom:1px solid #E5E7EB;font-family:Arial,Helvetica,sans-serif;font-size:11.5px;color:#1F2937;">${d.completedTrips}</td>
      <td align="center" style="padding:8px 8px;border-bottom:1px solid #E5E7EB;font-family:Arial,Helvetica,sans-serif;font-size:11.5px;color:#1F2937;">${d.cancelledTrips}</td>
      <td align="right" style="padding:8px 10px;border-bottom:1px solid #E5E7EB;font-family:Arial,Helvetica,sans-serif;font-size:11.5px;font-weight:700;color:#111827;">${escapeHtml(fmt(d.totalSpent))}</td>
    </tr>`
    )
    .join("");

  const bodyInnerHtml = `
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;margin-bottom:10px;">
      <tr>
        <td align="left" style="font-family:Arial,Helvetica,sans-serif;font-size:10.5px;font-weight:700;color:#374151;">
          REF: ${escapeHtml(data.statementRef)}
        </td>
        <td align="right" style="font-family:Arial,Helvetica,sans-serif;font-size:10.5px;color:#4B5563;">
          Statement Date: ${escapeHtml(data.generatedDateLabel)}
        </td>
      </tr>
    </table>

    <div style="text-align:center;margin:6px 0 14px 0;">
      <div style="font-family:Arial,Helvetica,sans-serif;font-size:15px;font-weight:800;color:#111827;letter-spacing:0.2px;">
        ${escapeHtml(tpl.customerWeeklyTitle)}
      </div>
      <div style="font-family:Arial,Helvetica,sans-serif;font-size:11.5px;font-weight:700;color:#C2850A;margin-top:4px;">
        Cycle: ${escapeHtml(data.weekRangeLabel)} &bull; Timezone: ${escapeHtml(data.timezoneLabel)}
      </div>
    </div>

    ${renderKeyValueRows([
      ["Customer Full Name", data.customerFullName || "SeSe Customer"],
      ["Customer ID", data.customerId || "N/A"],
      ["Email Address", data.customerEmail || "—"],
    ])}

    ${renderSectionHeading("Weekly Ride & Spend Overview")}
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="border-collapse:separate;border-spacing:6px 0;margin:0 -6px;">
      <tr>
        <td width="24%" valign="top" style="background-color:rgba(255,251,235,0.82);border:1px solid #E5E7EB;border-radius:8px;padding:9px 8px;">
          <div style="font-family:Arial,Helvetica,sans-serif;font-size:9px;font-weight:700;color:#4B5563;text-transform:uppercase;">Trips Requested</div>
          <div style="font-family:Arial,Helvetica,sans-serif;font-size:15px;font-weight:800;color:#111827;margin-top:4px;">${data.totalRequestedTrips}</div>
        </td>
        <td width="24%" valign="top" style="background-color:rgba(255,251,235,0.82);border:1px solid #E5E7EB;border-radius:8px;padding:9px 8px;">
          <div style="font-family:Arial,Helvetica,sans-serif;font-size:9px;font-weight:700;color:#4B5563;text-transform:uppercase;">Completed Trips</div>
          <div style="font-family:Arial,Helvetica,sans-serif;font-size:15px;font-weight:800;color:#065F46;margin-top:4px;">${data.completedTrips}</div>
        </td>
        <td width="24%" valign="top" style="background-color:rgba(255,251,235,0.82);border:1px solid #E5E7EB;border-radius:8px;padding:9px 8px;">
          <div style="font-family:Arial,Helvetica,sans-serif;font-size:9px;font-weight:700;color:#4B5563;text-transform:uppercase;">Cancelled Trips</div>
          <div style="font-family:Arial,Helvetica,sans-serif;font-size:15px;font-weight:800;color:#111827;margin-top:4px;">${data.cancelledTrips}</div>
        </td>
        <td width="28%" valign="top" style="background-color:rgba(254,243,199,0.9);border:1.5px solid #D4A017;border-radius:8px;padding:9px 8px;">
          <div style="font-family:Arial,Helvetica,sans-serif;font-size:9px;font-weight:700;color:#92400E;text-transform:uppercase;">Total Spent</div>
          <div style="font-family:Arial,Helvetica,sans-serif;font-size:14.5px;font-weight:800;color:#C2850A;margin-top:4px;">${escapeHtml(fmt(data.totalSpent))}</div>
        </td>
      </tr>
    </table>

    ${renderSectionHeading("Monday – Sunday Daily Activity Breakdown")}
    <table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="border-collapse:collapse;border:1px solid #F3D37A;">
      <thead>
        <tr style="background-color:rgba(254,243,199,0.92);">
          <th align="left" style="padding:8px 10px;border-bottom:1.5px solid #D4A017;font-family:Arial,Helvetica,sans-serif;font-size:11px;font-weight:700;color:#111827;">Day</th>
          <th align="center" style="padding:8px 8px;border-bottom:1.5px solid #D4A017;font-family:Arial,Helvetica,sans-serif;font-size:11px;font-weight:700;color:#111827;">Completed Trips</th>
          <th align="center" style="padding:8px 8px;border-bottom:1.5px solid #D4A017;font-family:Arial,Helvetica,sans-serif;font-size:11px;font-weight:700;color:#111827;">Cancelled Trips</th>
          <th align="right" style="padding:8px 10px;border-bottom:1.5px solid #D4A017;font-family:Arial,Helvetica,sans-serif;font-size:11px;font-weight:700;color:#111827;">Total Spent</th>
        </tr>
      </thead>
      <tbody>
        ${dailyRowsHtml}
        <tr style="background-color:rgba(255,251,235,0.92);">
          <td style="padding:9px 10px;border-top:1.5px solid #D4A017;font-family:Arial,Helvetica,sans-serif;font-size:11.5px;font-weight:800;color:#111827;">WEEKLY TOTAL</td>
          <td align="center" style="padding:9px 8px;border-top:1.5px solid #D4A017;font-family:Arial,Helvetica,sans-serif;font-size:11.5px;font-weight:800;color:#111827;">${data.completedTrips}</td>
          <td align="center" style="padding:9px 8px;border-top:1.5px solid #D4A017;font-family:Arial,Helvetica,sans-serif;font-size:11.5px;font-weight:800;color:#111827;">${data.cancelledTrips}</td>
          <td align="right" style="padding:9px 10px;border-top:1.5px solid #D4A017;font-family:Arial,Helvetica,sans-serif;font-size:11.5px;font-weight:800;color:#C2850A;">${escapeHtml(fmt(data.totalSpent))}</td>
        </tr>
      </tbody>
    </table>
  `;

  return wrapDocumentShell({
    tpl,
    preheader: `Weekly SeSe Ride Summary (${data.weekRangeLabel}) — ${data.completedTrips} Completed Trips • ${fmt(data.totalSpent)}`,
    introText,
    bodyInnerHtml,
    footerNote: tpl.customerWeeklyFooterNote,
  });
}
