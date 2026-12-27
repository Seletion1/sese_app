import { HttpsError } from 'firebase-functions/v2/https';

const INTERNAL_LEAK_PATTERN =
  /(firestore|firebase|googleapis|cloudfunctions\.net|paystack\.co|https?:\/\/|users\/|trips\/|drivers\/|sos_alerts\/|family_links\/|driver_verifications\/|admin_applications\/|system_config\/|kycRejectionReason|pending_human_review|stack|at\s+\w+\s*\(|ECONNREFUSED|ETIMEDOUT|ENOTFOUND|SQL|TypeError|ReferenceError|SyntaxError|\{".*":)/i;

/**
 * Logs full diagnostic error details privately on the server and returns a
 * sanitized `HttpsError` guaranteed to contain zero stack traces, Firestore
 * paths, collection names, Paystack raw JSON, or secret metadata.
 */
export function toSafeHttpsError(
  err: unknown,
  context: string,
  fallbackMessage = 'Something went wrong on our side. Please try again in a moment.'
): HttpsError {
  if (err instanceof HttpsError) {
    const msg = (err.message || '').trim();
    if (!msg || msg.length > 220 || msg.includes('\n') || INTERNAL_LEAK_PATTERN.test(msg)) {
      console.error(`[${context}] Sanitized HttpsError(${err.code}):`, err);
      return new HttpsError(err.code, fallbackMessage);
    }
    return err;
  }

  console.error(`[${context}] Unhandled internal error:`, err);
  return new HttpsError('internal', fallbackMessage);
}

/**
 * Sanitizes third-party gateway (e.g. Paystack) failure messages before
 * returning them to the client so raw API JSON / internal codes never leak.
 */
export function sanitizeGatewayMessage(
  rawMessage: unknown,
  fallback = 'Unable to reach the payment provider right now. Please try again shortly.'
): string {
  const msg = (rawMessage || '').toString().trim();
  if (!msg || msg.length > 160 || msg.includes('\n') || INTERNAL_LEAK_PATTERN.test(msg)) {
    return fallback;
  }
  return msg;
}
