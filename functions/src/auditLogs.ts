import * as admin from "firebase-admin";

/**
 * Operational audit log helper (`admin_audit_logs`).
 *
 * Design rules:
 * 1. NEVER logs system configuration updates (`system_config`, `system_configs`,
 *    `system_settings`, `app_settings`). Config documents overwrite in place.
 * 2. NEVER dumps full `before` / `after` document snapshots or API keys/secrets.
 * 3. Records ONLY concise, structured human operational & dispute actions
 *    (trips, support_chats, drivers, users, settlements).
 * 4. Every document carries an `expiresAt` Timestamp (180 days TTL) so
 *    Firestore's TTL policy automatically prunes old operational logs.
 */

const BLOCKED_CONFIG_COLLECTIONS = new Set([
  "system_config",
  "system_configs",
  "system_settings",
  "app_settings",
  "remote_keys",
  "api_keys",
]);

const DEFAULT_TTL_DAYS = 180;

const SECRET_PATTERNS: RegExp[] = [
  /(sk|pk)_(live|test)_[a-zA-Z0-9_-]{8,}/gi,
  /(cartoApiKey|paystackSecret|opaySecret|turnCredential|agoraAppCertificate|apiKey|secretKey|password|token)\s*[:=]\s*\S+/gi,
  /Bearer\s+[a-zA-Z0-9._-]{12,}/gi,
];

function sanitizeNote(raw?: string): string {
  if (!raw) return "";
  let cleaned = String(raw).trim();
  for (const pattern of SECRET_PATTERNS) {
    cleaned = cleaned.replace(pattern, "[REDACTED]");
  }
  return cleaned.length > 400 ? `${cleaned.slice(0, 397)}...` : cleaned;
}

export interface OperationalAuditEntry {
  actorUid: string;
  actorEmail?: string;
  action: string;
  targetCollection: "trips" | "support_chats" | "drivers" | "users" | "settlements" | string;
  targetDocId: string;
  reason?: string;
  ttlDays?: number;
}

export async function writeOperationalAuditLog(
  entry: OperationalAuditEntry
): Promise<boolean> {
  const col = String(entry.targetCollection ?? "").trim().toLowerCase();
  if (!col || BLOCKED_CONFIG_COLLECTIONS.has(col)) {
    return false;
  }

  const ttlDays =
    typeof entry.ttlDays === "number" && entry.ttlDays > 0
      ? Math.min(entry.ttlDays, 365)
      : DEFAULT_TTL_DAYS;

  const expiresAtDate = new Date(Date.now() + ttlDays * 24 * 60 * 60 * 1000);

  await admin
    .firestore()
    .collection("admin_audit_logs")
    .add({
      actorUid: String(entry.actorUid ?? "").trim(),
      actorEmail: String(entry.actorEmail ?? "").trim().toLowerCase(),
      action: String(entry.action ?? "").trim(),
      targetCollection: col,
      targetDocId: String(entry.targetDocId ?? "").trim(),
      reason: sanitizeNote(entry.reason),
      createdAt: admin.firestore.FieldValue.serverTimestamp(),
      expiresAt: admin.firestore.Timestamp.fromDate(expiresAtDate),
    });

  return true;
}
