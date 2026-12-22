import * as admin from "firebase-admin";
import { onRequest } from "firebase-functions/v2/https";

/**
 * Public read-only HTTP endpoint powering `https://seseride.com/sos/{alertId}`.
 *
 * Returns a sanitized projection of `sos_alerts/{alertId}` so emergency
 * contacts who do not have the SeSe Ride app installed can still track live
 * GPS coordinates, breadcrumb trail, device battery/network telemetry, and
 * play uploaded ambient audio clips directly in their browser.
 *
 * Sensitive fields (notifiedContacts list, notifiedContactUids/Phones, internal
 * UIDs) are intentionally omitted from the public payload.
 */
export const getPublicSosAlert = onRequest(
  {
    region: "us-central1",
    cors: true,
    maxInstances: 20,
  },
  async (req, res) => {
    if (req.method !== "GET") {
      res.status(405).json({ error: "Method not allowed" });
      return;
    }

    const rawAlertId =
      typeof req.query.alertId === "string" ? req.query.alertId.trim() : "";
    if (
      !rawAlertId ||
      rawAlertId.length > 128 ||
      !/^[A-Za-z0-9_-]+$/.test(rawAlertId)
    ) {
      res.status(400).json({ error: "Invalid alertId" });
      return;
    }

    try {
      const snap = await admin
        .firestore()
        .collection("sos_alerts")
        .doc(rawAlertId)
        .get();

      if (!snap.exists) {
        res.status(404).json({ error: "SOS alert not found" });
        return;
      }

      const data = snap.data() || {};
      const toIso = (val: unknown): string | null => {
        if (!val) return null;
        if (val instanceof admin.firestore.Timestamp) {
          return val.toDate().toISOString();
        }
        if (typeof val === "string") return val;
        return null;
      };

      const curLoc = data.currentLocation as Record<string, unknown> | null;
      const telemetry = data.deviceTelemetry as Record<string, unknown> | null;
      const rawTrail = Array.isArray(data.locationTrail)
        ? (data.locationTrail as Record<string, unknown>[])
        : [];
      const rawClips = Array.isArray(data.audioClips)
        ? (data.audioClips as Record<string, unknown>[])
        : [];

      const audioClips = rawClips
        .filter((c) => c && typeof c.downloadUrl === "string")
        .map((c) => ({
          chunkIndex: typeof c.chunkIndex === "number" ? c.chunkIndex : 0,
          downloadUrl: String(c.downloadUrl),
          durationSeconds:
            typeof c.durationSeconds === "number" ? c.durationSeconds : 0,
          recordedAt: toIso(c.recordedAt),
        }))
        .sort((a, b) => a.chunkIndex - b.chunkIndex);

      const isResolved = data.status === "resolved";
      const resolvedMs =
        data.resolvedAt && typeof (data.resolvedAt as { toMillis?: () => number }).toMillis === "function"
          ? (data.resolvedAt as { toMillis: () => number }).toMillis()
          : 0;
      // Privacy hardening: scrub live location trail & audio clips 24h after resolution
      const scrubSensitiveData = isResolved && resolvedMs > 0 && Date.now() - resolvedMs > 24 * 60 * 60 * 1000;

      res.set("Cache-Control", "no-store, max-age=0");
      res.status(200).json({
        alertId: snap.id,
        status: isResolved ? "resolved" : "active",
        triggeredByName:
          typeof data.triggeredByName === "string"
            ? data.triggeredByName
            : "SeSe User",
        triggeredByRole:
          typeof data.triggeredByRole === "string"
            ? data.triggeredByRole
            : "customer",
        isMinor: data.isMinor === true,
        activeTripId:
          typeof data.activeTripId === "string" ? data.activeTripId : null,
        activeTripDriverName:
          typeof data.activeTripDriverName === "string"
            ? data.activeTripDriverName
            : null,
        activeTripVehiclePlate:
          typeof data.activeTripVehiclePlate === "string"
            ? data.activeTripVehiclePlate
            : null,
        currentLocation: !scrubSensitiveData && curLoc
          ? {
              lat: Number(curLoc.lat ?? 0),
              lng: Number(curLoc.lng ?? 0),
              speed: Number(curLoc.speed ?? 0),
              heading: Number(curLoc.heading ?? 0),
              updatedAt: toIso(curLoc.updatedAt ?? curLoc.timestamp),
            }
          : null,
        locationTrail: scrubSensitiveData
          ? []
          : rawTrail.slice(-500).map((p) => ({
              lat: Number(p.lat ?? 0),
              lng: Number(p.lng ?? 0),
            })),
        audioRecordingStatus:
          typeof data.audioRecordingStatus === "string"
            ? data.audioRecordingStatus
            : null,
        audioClips: scrubSensitiveData ? [] : audioClips,
        deviceTelemetry: telemetry
          ? {
              batteryLevel:
                typeof telemetry.batteryLevel === "number"
                  ? telemetry.batteryLevel
                  : -1,
              isCharging: telemetry.isCharging === true,
              networkType:
                typeof telemetry.networkType === "string"
                  ? telemetry.networkType
                  : "offline",
              lastSeenAt: toIso(telemetry.lastSeenAt),
            }
          : null,
        createdAt: toIso(data.createdAt),
        resolvedAt: toIso(data.resolvedAt),
      });
    } catch (err) {
      console.error("[getPublicSosAlert] Error:", err);
      res.status(500).json({ error: "Failed to load SOS alert" });
    }
  }
);
