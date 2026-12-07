import * as admin from "firebase-admin";
import * as crypto from "crypto";
import { HttpsError } from "firebase-functions/v2/https";
import { Resend } from "resend";
import { requireAccountActive, guardedOnCall } from "./accountGuard";
import { isPlatformOwnerEmail } from "./hubBootstrap";

const db = () => admin.firestore();

/** Sender address strictly set to Seletion Tech domain */
const SENDER_EMAIL = "Seletion Tech <noreply@sesetech.com>";

/** 5 wrong OTP tries lock the OTP verification for 15 minutes. */
const OTP_MAX_FAILS = 5;
const OTP_LOCK_MS = 15 * 60 * 1000;
const OTP_TTL_MS = 10 * 60 * 1000; // 10 minutes

function sha256Hex(data: string): string {
  return crypto.createHash("sha256").update(data, "utf8").digest("hex");
}

function randomSaltHex(): string {
  return crypto.randomBytes(16).toString("hex");
}

function hashOtp(otp: string, salt: string): string {
  return sha256Hex(`${salt}:${otp}`);
}

export function maskFirst4Last4(raw: string): string {
  const trimmed = String(raw ?? "").trim();
  if (!trimmed) return "";
  if (trimmed.includes("•")) {
    if (trimmed === "••••••••••••") return trimmed;
    const firstB = trimmed.indexOf("•");
    const lastB = trimmed.lastIndexOf("•");
    const head = trimmed.slice(0, firstB);
    const tail = trimmed.slice(lastB + 1);
    if (head && tail) {
      return `${head.slice(0, 4)}••••••••${tail.slice(-4)}`;
    }
    return "••••••••••••";
  }
  if (trimmed.length > 8) {
    return `${trimmed.slice(0, 4)}••••••••${trimmed.slice(-4)}`;
  }
  if (trimmed.length > 4) {
    return `${trimmed.slice(0, 2)}••••••••${trimmed.slice(-2)}`;
  }
  return "••••••••";
}

function isValidRawResendKey(val: unknown): val is string {
  return (
    typeof val === "string" &&
    val.trim().length >= 10 &&
    !val.includes("•")
  );
}

/**
 * Dynamically fetches the Resend API key from locked server vault
 * (`secure_secrets/resend_config`), migrating any legacy raw key from
 * `system_config/remote_keys`, and falling back to `process.env.RESEND_API_KEY`.
 */
export async function getResendApiKey(): Promise<string> {
  // 1. Primary locked server-only secret store (`secure_secrets/resend_config`)
  try {
    const secretSnap = await db().doc("secure_secrets/resend_config").get();
    if (secretSnap.exists) {
      const data = secretSnap.data();
      const raw = data?.resendApiKey ?? data?.apiKey;
      if (isValidRawResendKey(raw)) {
        return raw.trim();
      }
    }
  } catch (e) {
    console.error("getResendApiKey: Error reading secure_secrets/resend_config:", e);
  }

  // 2. Legacy Firestore fallback paths (auto-migrates raw key to secure_secrets/resend_config)
  const docPaths = [
    "system_config/remote_keys",
    "system_config/global_default",
    "system_configs/global_default",
    "system_config/system_secrets",
    "system_config/insurance_secrets",
    "system_config/email",
  ];

  for (const path of docPaths) {
    try {
      const snap = await db().doc(path).get();
      if (snap.exists) {
        const data = snap.data();
        if (data) {
          const raw = data.resendApiKey ?? data.resend_api_key ?? data.resendKey;
          if (isValidRawResendKey(raw)) {
            const cleanKey = raw.trim();
            const masked = maskFirst4Last4(cleanKey);
            // Auto-migrate into locked secure_secrets/resend_config & scrub remote_keys
            try {
              await db().doc("secure_secrets/resend_config").set(
                {
                  resendApiKey: cleanKey,
                  resendApiKeyMasked: masked,
                  configured: true,
                  migratedFrom: path,
                  updatedAt: admin.firestore.FieldValue.serverTimestamp(),
                },
                { merge: true }
              );
              if (path === "system_config/remote_keys") {
                await db().doc(path).set(
                  {
                    resendApiKey: admin.firestore.FieldValue.delete(),
                    resend_api_key: admin.firestore.FieldValue.delete(),
                    resendKey: admin.firestore.FieldValue.delete(),
                    resendApiKeyConfigured: true,
                    resendApiKeyMasked: masked,
                  },
                  { merge: true }
                );
              }
            } catch (migErr) {
              console.warn("getResendApiKey auto-migration warning:", migErr);
            }
            return cleanKey;
          }
        }
      }
    } catch (e) {
      console.error(`getResendApiKey: Error reading ${path}:`, e);
    }
  }

  // 3. Environment variable fallback
  const envKey = process.env.RESEND_API_KEY;
  if (isValidRawResendKey(envKey)) {
    return envKey.trim();
  }

  throw new HttpsError(
    "failed-precondition",
    "RESEND_NOT_CONFIGURED: No Resend API key found in System Config or environment."
  );
}

export interface SendEmailAttachment {
  filename: string;
  content: Buffer | string;
  contentType?: string;
  contentId?: string;
}

export interface SendEmailOptions {
  to: string | string[];
  subject: string;
  html?: string;
  text?: string;
  from?: string;
  replyTo?: string;
  attachments?: SendEmailAttachment[];
}

/**
 * Core reusable email dispatch helper using official Resend SDK / API.
 */
export async function sendEmailViaResend(options: SendEmailOptions) {
  const apiKey = await getResendApiKey();
  const resend = new Resend(apiKey);

  const recipients = Array.isArray(options.to)
    ? options.to.map((e) => e.trim()).filter(Boolean)
    : [options.to.trim()];

  if (recipients.length === 0) {
    throw new HttpsError("invalid-argument", "At least one recipient email ('to') is required.");
  }

  const payload: Parameters<Resend["emails"]["send"]>[0] = {
    from: options.from?.trim() || SENDER_EMAIL,
    to: recipients,
    subject: options.subject,
    html: options.html ?? (options.text ? `<p>${options.text}</p>` : "<p></p>"),
    text: options.text,
    ...(options.replyTo?.trim() ? { replyTo: options.replyTo.trim() } : {}),
    ...(options.attachments && options.attachments.length > 0
      ? {
          attachments: options.attachments.map((att) => {
            const inferredType =
              att.contentType ??
              (att.filename.toLowerCase().endsWith(".pdf")
                ? "application/pdf"
                : att.filename.toLowerCase().endsWith(".png")
                  ? "image/png"
                  : undefined);
            return {
              filename: att.filename,
              content: Buffer.isBuffer(att.content)
                ? att.content.toString("base64")
                : att.content,
              ...(inferredType ? { contentType: inferredType } : {}),
              ...(att.contentId ? { inlineContentId: att.contentId } : {}),
            };
          }),
        }
      : {}),
  };

  const { data, error } = await resend.emails.send(payload);

  if (error) {
    console.error("sendEmailViaResend Error:", error);
    throw new HttpsError("internal", `Resend email dispatch failed: ${error.message}`);
  }

  return data;
}

interface TransactionalEmailData {
  to?: string | string[];
  subject?: string;
  html?: string;
  text?: string;
}

/**
 * Callable: Send general transactional emails from authenticated client or staff apps.
 */
export const sendTransactionalEmail = guardedOnCall<TransactionalEmailData>(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Authentication required to send emails.");
  }

  // ── Security gates ────────────────────────────────────────────────────────
  await requireAccountActive(request.auth.uid, "any");

  const { to, subject, html, text } = request.data ?? {};
  if (!to || !subject) {
    throw new HttpsError("invalid-argument", "'to' and 'subject' fields are required.");
  }

  const callerEmail = (request.auth.token.email ?? "").trim().toLowerCase();
  const callerEmailVerified = request.auth.token.email_verified === true;
  const isAdminOrStaff =
    request.auth.token.admin === true ||
    request.auth.token.adminAuth === true ||
    request.auth.token.role === "SUPER_ADMIN" ||
    request.auth.token.role === "OPERATIONS_ADMIN" ||
    request.auth.token.role === "AGENT" ||
    (callerEmailVerified &&
      (isPlatformOwnerEmail(callerEmail) ||
        (process.env.OWNER_EMAIL &&
          callerEmail === process.env.OWNER_EMAIL.trim().toLowerCase())));

  // If not staff/admin, users can ONLY send receipts/notifications to their OWN verified email address
  if (!isAdminOrStaff) {
    const recipients = Array.isArray(to) ? to.map((e) => e.trim().toLowerCase()) : [to.trim().toLowerCase()];
    const isSendingToSelf =
      callerEmailVerified &&
      recipients.length === 1 &&
      recipients[0] === callerEmail &&
      callerEmail.length > 0;
    if (!isSendingToSelf) {
      throw new HttpsError(
        "permission-denied",
        "Standard accounts can only send transactional notifications to their verified registered email address."
      );
    }
  }

  const result = await sendEmailViaResend({
    to,
    subject,
    html,
    text,
  });

  return { ok: true, id: result?.id };
});

interface SendEmailOtpData {
  email?: string;
  purpose?: string;
}

/**
 * Sliding-window rate limiter per UID to protect against spamming and abuse of the email dispatch service.
 */
interface EmailOtpRateLimitBucket {
  timestamps: number[];
}
const emailOtpRateLimits = new Map<string, EmailOtpRateLimitBucket>();
const EMAIL_OTP_RATE_LIMIT_WINDOW_MS = 60 * 1000; // 1 minute
const EMAIL_OTP_MAX_REQUESTS_PER_WINDOW = 3; // Max 3 OTP requests per minute per UID

export function checkEmailOtpRateLimit(uid: string): void {
  const now = Date.now();
  const bucket = emailOtpRateLimits.get(uid) ?? { timestamps: [] };
  const validTimestamps = bucket.timestamps.filter(
    (t) => now - t < EMAIL_OTP_RATE_LIMIT_WINDOW_MS
  );
  if (validTimestamps.length >= EMAIL_OTP_MAX_REQUESTS_PER_WINDOW) {
    throw new HttpsError(
      "resource-exhausted",
      "Too many OTP requests. Please wait a minute before requesting another code."
    );
  }
  validTimestamps.push(now);
  emailOtpRateLimits.set(uid, { timestamps: validTimestamps });

  if (emailOtpRateLimits.size > 10000) {
    for (const [key, val] of emailOtpRateLimits.entries()) {
      if (
        val.timestamps.length === 0 ||
        now - val.timestamps[val.timestamps.length - 1] > EMAIL_OTP_RATE_LIMIT_WINDOW_MS
      ) {
        emailOtpRateLimits.delete(key);
      }
    }
  }
}

/**
 * Callable: Mints a 6-digit OTP code, saves a salted SHA-256 hash in Firestore,
 * and delivers the code via Resend to the user's authenticated email address.
 */
export const sendEmailOtp = guardedOnCall<SendEmailOtpData>(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Authentication required to request OTP.");
  }

  const authEmail = (request.auth.token.email ?? "").trim().toLowerCase();

  if (!authEmail || !authEmail.includes("@")) {
    throw new HttpsError(
      "failed-precondition",
      "No verified email address associated with your authenticated account."
    );
  }

  const inputEmail = request.data?.email
    ? String(request.data.email).trim().toLowerCase()
    : "";

  if (inputEmail && inputEmail !== authEmail) {
    throw new HttpsError(
      "invalid-argument",
      "Email address must match your authenticated profile."
    );
  }

  // ── Security gates ────────────────────────────────────────────────────────
  const uid = request.auth.uid;
  checkEmailOtpRateLimit(uid);
  await requireAccountActive(uid, "any");

  const email = authEmail;
  const purpose = request.data?.purpose ?? "verification";

  // Generate crypto-secure 6-digit OTP
  const otpCode = Math.floor(100000 + crypto.randomInt(900000)).toString();
  const salt = randomSaltHex();
  const hash = hashOtp(otpCode, salt);
  const now = Date.now();
  const expiresAtMs = now + OTP_TTL_MS;

  // Store salted OTP record under `users/{uid}/private/auth` and `email_otps/{uid}`
  const otpDoc = {
    uid,
    email,
    purpose,
    otpHash: hash,
    otpSalt: salt,
    failCount: 0,
    lockedUntilMs: 0,
    expiresAtMs,
    createdAt: admin.firestore.FieldValue.serverTimestamp(),
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
  };

  await Promise.all([
    db().collection("users").doc(uid).collection("private").doc("email_otp").set(otpDoc, { merge: true }),
    db().collection("email_otps").doc(uid).set(otpDoc, { merge: true }),
  ]);

  // Render responsive HTML email template
  const htmlBody = `
    <div style="font-family: Arial, sans-serif; max-width: 500px; margin: 0 auto; padding: 24px; border: 1px solid #e0e0e0; border-radius: 12px; background-color: #ffffff;">
      <div style="text-align: center; margin-bottom: 20px;">
        <h2 style="color: #FFB800; margin: 0;">Seletion Tech</h2>
        <p style="color: #666666; font-size: 14px; margin-top: 4px;">Security Verification Code</p>
      </div>
      <p style="font-size: 15px; color: #333333;">Your verification code for <strong>${purpose}</strong> is:</p>
      <div style="text-align: center; margin: 24px 0;">
        <span style="font-size: 32px; font-weight: bold; letter-spacing: 6px; color: #111111; background: #f8f9fa; padding: 12px 24px; border-radius: 8px; border: 1px dashed #FFB800; display: inline-block;">${otpCode}</span>
      </div>
      <p style="font-size: 13px; color: #777777;">This code is valid for <strong>10 minutes</strong>. Do not share this code with anyone.</p>
      <hr style="border: none; border-top: 1px solid #eeeeee; margin: 20px 0;" />
      <p style="font-size: 11px; color: #aaaaaa; text-align: center;">Sent by Seletion Tech &bull; noreply@sesetech.com</p>
    </div>
  `;

  await sendEmailViaResend({
    to: email,
    subject: `${otpCode} is your Seletion Tech verification code`,
    html: htmlBody,
    text: `Your Seletion Tech verification code is: ${otpCode}. Valid for 10 minutes.`,
  });

  return { ok: true, expiresAtMs };
});

interface VerifyEmailOtpData {
  email?: string;
  otp?: string;
}

/**
 * Callable: Verifies a 6-digit email OTP against the stored salted hash with lockout.
 */
export const verifyEmailOtp = guardedOnCall<VerifyEmailOtpData>(async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Authentication required.");
  }
  const uid = request.auth.uid;
  const otp = String(request.data?.otp ?? "").trim();

  if (!/^\d{6}$/.test(otp)) {
    throw new HttpsError("invalid-argument", "OTP must be exactly 6 digits.");
  }

  const otpRef = db().collection("users").doc(uid).collection("private").doc("email_otp");
  const snap = await otpRef.get();

  if (!snap.exists) {
    throw new HttpsError("not-found", "No OTP request found. Please request a new code.");
  }

  const data = snap.data() ?? {};
  const now = Date.now();

  if (data.lockedUntilMs && data.lockedUntilMs > now) {
    throw new HttpsError("resource-exhausted", "Too many wrong attempts. Please wait 15 minutes.");
  }

  if (data.expiresAtMs && data.expiresAtMs < now) {
    throw new HttpsError("deadline-exceeded", "OTP has expired. Please request a new code.");
  }

  const candidate = hashOtp(otp, data.otpSalt ?? "");
  const expected = String(data.otpHash ?? "");

  const ok =
    candidate.length === expected.length &&
    crypto.timingSafeEqual(Buffer.from(candidate, "utf8"), Buffer.from(expected, "utf8"));

  if (!ok) {
    const fails = (data.failCount ?? 0) + 1;
    const lockedUntilMs = fails >= OTP_MAX_FAILS ? now + OTP_LOCK_MS : 0;
    await otpRef.set({ failCount: fails, lockedUntilMs }, { merge: true });
    throw new HttpsError("unauthenticated", "Incorrect OTP code. Please check and try again.");
  }

  // Clear OTP record after successful verification
  await otpRef.delete();
  try {
    await db().collection("email_otps").doc(uid).delete();
  } catch (_) {}

  return { ok: true, verified: true };
});
