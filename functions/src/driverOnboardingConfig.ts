import * as admin from "firebase-admin";
import { hubAdminOnCall } from "./accountGuard";
import { writeOperationalAuditLog } from "./auditLogs";

const db = () => admin.firestore();

export const DRIVER_ONBOARDING_CONFIG_COLLECTION = "platformConfig";
export const DRIVER_ONBOARDING_CONFIG_DOC_ID = "driverOnboardingConfig";

/**
 * Hub-editable compliance switches controlling driver onboarding, Driver Profile
 * identity verification, and Manage Fleet vehicle registration.
 *
 * Every switch defaults to `false` so registration stays fast today while
 * preserving all compliance UI and AI validation paths for future activation.
 */
export interface DriverOnboardingConfig {
  requireIdBackPhoto: boolean;
  requireSeparateDriverLicense: boolean;
  requireVehicleLicense: boolean;
  requireVehicleInsurance: boolean;
  requireRoadworthiness: boolean;
  requireFullInspectionPhotos: boolean;
  // Risk-Based Instant Face Verification switches (reusing platformConfig/driverOnboardingConfig)
  enableRiskFaceCheck: boolean;
  triggerOnDeviceSwitch: boolean;
  triggerAfterInactiveDays: number;
  triggerOnUnusualZone: boolean;
  unusualZoneRadiusKm: number;
  triggerOnHighUnpaidBalance: boolean;
  highUnpaidBalanceThreshold: number;
  triggerOnUnusualDeliveryDelay: boolean;
  unusualDeliveryDelayMinutes: number;
  cooldownHours: number;
}

export const DEFAULT_DRIVER_ONBOARDING_CONFIG: DriverOnboardingConfig = {
  requireIdBackPhoto: false,
  requireSeparateDriverLicense: false,
  requireVehicleLicense: false,
  requireVehicleInsurance: false,
  requireRoadworthiness: false,
  requireFullInspectionPhotos: false,
  enableRiskFaceCheck: true,
  triggerOnDeviceSwitch: true,
  triggerAfterInactiveDays: 3,
  triggerOnUnusualZone: true,
  unusualZoneRadiusKm: 40,
  triggerOnHighUnpaidBalance: true,
  highUnpaidBalanceThreshold: 15000,
  triggerOnUnusualDeliveryDelay: true,
  unusualDeliveryDelayMinutes: 90,
  cooldownHours: 12,
};

function clampInt(raw: unknown, fallback: number, min: number, max: number): number {
  const n = typeof raw === "number" ? raw : Number(raw);
  if (!Number.isFinite(n)) return fallback;
  return Math.max(min, Math.min(max, Math.round(n)));
}

export function parseDriverOnboardingConfig(
  raw: Record<string, unknown> | undefined | null
): DriverOnboardingConfig {
  const m = raw ?? {};
  return {
    requireIdBackPhoto: m.requireIdBackPhoto === true,
    requireSeparateDriverLicense: m.requireSeparateDriverLicense === true,
    requireVehicleLicense: m.requireVehicleLicense === true,
    requireVehicleInsurance: m.requireVehicleInsurance === true,
    requireRoadworthiness: m.requireRoadworthiness === true,
    requireFullInspectionPhotos: m.requireFullInspectionPhotos === true,
    enableRiskFaceCheck: m.enableRiskFaceCheck !== false,
    triggerOnDeviceSwitch: m.triggerOnDeviceSwitch !== false,
    triggerAfterInactiveDays: clampInt(m.triggerAfterInactiveDays, 3, 0, 90),
    triggerOnUnusualZone: m.triggerOnUnusualZone !== false,
    unusualZoneRadiusKm: clampInt(m.unusualZoneRadiusKm, 40, 5, 500),
    triggerOnHighUnpaidBalance: m.triggerOnHighUnpaidBalance !== false,
    highUnpaidBalanceThreshold: clampInt(m.highUnpaidBalanceThreshold, 15000, 1000, 1000000),
    triggerOnUnusualDeliveryDelay: m.triggerOnUnusualDeliveryDelay !== false,
    unusualDeliveryDelayMinutes: clampInt(m.unusualDeliveryDelayMinutes, 90, 30, 600),
    cooldownHours: clampInt(m.cooldownHours, 12, 1, 168),
  };
}

export function isDriversLicenseIdType(idType: string): boolean {
  const norm = idType.trim().toLowerCase().replace(/’/g, "'");
  return (
    norm === "driver's license" ||
    norm === "drivers license" ||
    norm === "driver license" ||
    norm === "drivers_license"
  );
}

/**
 * Reads `platformConfig/driverOnboardingConfig`, falling back safely to all
 * switches OFF when the document does not yet exist.
 */
export async function getDriverOnboardingConfig(): Promise<DriverOnboardingConfig> {
  try {
    const snap = await db()
      .collection(DRIVER_ONBOARDING_CONFIG_COLLECTION)
      .doc(DRIVER_ONBOARDING_CONFIG_DOC_ID)
      .get();
    if (!snap.exists) return { ...DEFAULT_DRIVER_ONBOARDING_CONFIG };
    return parseDriverOnboardingConfig(snap.data() as Record<string, unknown>);
  } catch {
    return { ...DEFAULT_DRIVER_ONBOARDING_CONFIG };
  }
}

/**
 * Hub Admin callable: persists `platformConfig/driverOnboardingConfig`.
 * Direct client writes are denied by Firestore rules so every toggle goes
 * through this authenticated, audit-logged endpoint.
 */
export const updateDriverOnboardingConfig = hubAdminOnCall(async (request) => {
  const data = (request.data ?? {}) as Record<string, unknown>;
  const config = parseDriverOnboardingConfig(data);

  const actorUid = request.auth?.uid ?? "admin";
  const actorEmail = String(request.auth?.token?.email ?? "").trim();

  await db()
    .collection(DRIVER_ONBOARDING_CONFIG_COLLECTION)
    .doc(DRIVER_ONBOARDING_CONFIG_DOC_ID)
    .set(
      {
        ...config,
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        updatedBy: actorUid,
      },
      { merge: true }
    );

  try {
    await writeOperationalAuditLog({
      actorUid,
      actorEmail: actorEmail || "hub_admin@sesetech.com",
      action: "update_driver_onboarding_config",
      targetCollection: DRIVER_ONBOARDING_CONFIG_COLLECTION,
      targetDocId: DRIVER_ONBOARDING_CONFIG_DOC_ID,
      reason: JSON.stringify(config),
    });
  } catch (err) {
    console.warn("Failed to write audit log for driverOnboardingConfig:", err);
  }

  return { ok: true, config };
});
