import assert from "node:assert";
import { test, describe, beforeEach, afterEach } from "node:test";
import * as admin from "firebase-admin";

if (admin.apps.length === 0) {
  try {
    admin.initializeApp({ projectId: "sese-ride" });
  } catch (_) {}
}

import { initializePayment } from "../payments";
import { assertHubStaffOrAdmin } from "../verification";
import {
  hashIdentifier,
  releaseIdentifier,
  releaseVehicle,
} from "../uniqueIdentifiers";

describe("Zero-Trust Hardening: Payments & Staff Auth", () => {
  let store: Map<string, Record<string, unknown>> = new Map();
  const originalDescriptor = Object.getOwnPropertyDescriptor(admin, "firestore");

  beforeEach(() => {
    store = new Map();
    const makeDocRef = (docPath: string): any => ({
      get: async () => {
        const data = store.get(docPath);
        return {
          exists: data !== undefined,
          data: () => data,
        };
      },
      set: async (val: Record<string, unknown>, opts?: { merge?: boolean }) => {
        const existing = store.get(docPath) || {};
        store.set(
          docPath,
          opts?.merge ? { ...existing, ...val } : { ...val }
        );
      },
      update: async (val: Record<string, unknown>) => {
        const existing = store.get(docPath) || {};
        store.set(docPath, { ...existing, ...val });
      },
      delete: async () => {
        store.delete(docPath);
      },
      collection: (subColl: string) => ({
        doc: (subDocId: string) => makeDocRef(`${docPath}/${subColl}/${subDocId}`),
      }),
    });

    const mockDb = () => ({
      collection: (collName: string) => ({
        doc: (docId: string) => makeDocRef(`${collName}/${docId}`),
        where: () => ({
          where: () => ({
            limit: () => ({
              get: async () => ({ empty: true, docs: [] }),
            }),
          }),
        }),
      }),
      runTransaction: async (updateFn: (tx: any) => Promise<any>) => {
        const tx = {
          get: async (ref: any) => ref.get(),
          set: async (ref: any, data: any, opts?: any) => ref.set(data, opts),
          update: async (ref: any, data: any) => ref.update(data),
          delete: async (ref: any) => ref.delete(),
        };
        return await updateFn(tx);
      },
    });

    Object.defineProperty(mockDb, "FieldValue", {
      value: {
        serverTimestamp: () => new Date().toISOString(),
        delete: () => undefined,
      },
      writable: true,
    });

    Object.defineProperty(admin, "firestore", {
      get: () => mockDb,
      configurable: true,
    });
  });

  afterEach(() => {
    if (originalDescriptor) {
      Object.defineProperty(admin, "firestore", originalDescriptor);
    }
  });

  function makeTripRequest(uid: string, overrides: Record<string, unknown>) {
    return {
      app: { appId: "com.sesetech.sese_ride", alreadyConsumed: false },
      auth: {
        uid,
        token: {
          email: "rider@example.com",
          email_verified: true,
        },
      },
      data: {
        gateway: "paystack",
        purpose: "trip_payment",
        amountKobo: 500000,
        ...overrides,
      },
    } as any;
  }

  describe("initializePayment trip_payment server authority", () => {
    beforeEach(() => {
      store.set("users/rider_1", { status: "active", suspended: false });
      store.set("trips/trip_1", {
        customerId: "rider_1",
        status: "PAYMENT_PENDING",
        proposedFare: 5000, // ₦5,000 -> 500,000 kobo
      });
      store.set("trips/trip_closed", {
        customerId: "rider_1",
        status: "COMPLETED",
        proposedFare: 5000,
      });
    });

    test("rejects trip_payment with missing tripId", async () => {
      await assert.rejects(
        () => initializePayment.run(makeTripRequest("rider_1", {})),
        (err: any) => err.code === "invalid-argument"
      );
    });

    test("rejects trip_payment for non-existent trip", async () => {
      await assert.rejects(
        () => initializePayment.run(makeTripRequest("rider_1", { tripId: "missing_trip" })),
        (err: any) => err.code === "not-found"
      );
    });

    test("rejects trip_payment when caller is not trip customerId", async () => {
      store.set("users/attacker_1", { status: "active", suspended: false });
      await assert.rejects(
        () => initializePayment.run(makeTripRequest("attacker_1", { tripId: "trip_1" })),
        (err: any) => err.code === "permission-denied"
      );
    });

    test("rejects trip_payment for already COMPLETED trip", async () => {
      await assert.rejects(
        () => initializePayment.run(makeTripRequest("rider_1", { tripId: "trip_closed" })),
        (err: any) => err.code === "failed-precondition"
      );
    });

    test("rejects trip_payment underpayment below server trip fare", async () => {
      await assert.rejects(
        () =>
          initializePayment.run(
            makeTripRequest("rider_1", { tripId: "trip_1", amountKobo: 10000 }) // ₦100 for ₦5,000 trip
          ),
        (err: any) =>
          err.code === "invalid-argument" &&
          String(err.message).includes("authorized trip fare")
      );
    });
  });

  describe("assertHubStaffOrAdmin email_verified & status enforcement", () => {
    beforeEach(() => {
      store.set("hub_staff/staff@example.com", {
        email: "staff@example.com",
        role: "Operations",
        active: true,
      });
      store.set("hub_staff/revoked@example.com", {
        email: "revoked@example.com",
        role: "Operations",
        active: true,
        status: "revoked",
      });
    });

    test("rejects unverified owner email", async () => {
      await assert.rejects(
        () =>
          assertHubStaffOrAdmin({
            uid: "owner_uid",
            token: { email: "ogaamos35422@gmail.com", email_verified: false },
          }),
        (err: any) => err.code === "permission-denied"
      );
    });

    test("rejects unverified hub_staff email", async () => {
      await assert.rejects(
        () =>
          assertHubStaffOrAdmin({
            uid: "staff_uid",
            token: { email: "staff@example.com", email_verified: false },
          }),
        (err: any) => err.code === "permission-denied"
      );
    });

    test("rejects revoked hub_staff member", async () => {
      await assert.rejects(
        () =>
          assertHubStaffOrAdmin({
            uid: "revoked_uid",
            token: { email: "revoked@example.com", email_verified: true },
          }),
        (err: any) => err.code === "permission-denied"
      );
    });

    test("allows active verified hub_staff member", async () => {
      await assert.doesNotReject(() =>
        assertHubStaffOrAdmin({
          uid: "staff_uid",
          token: { email: "staff@example.com", email_verified: true },
        })
      );
    });
  });

  describe("releaseIdentifier & releaseVehicle owner-only checks", () => {
    const recentAuthTimeSec = () => Math.floor(Date.now() / 1000);

    beforeEach(() => {
      const ninHash = hashIdentifier("nin", "12345678901");
      store.set("users/owner_1", {
        uid: "owner_1",
        status: "active",
        ninNumber: "12345678901",
      });
      store.set("users/other_1", {
        uid: "other_1",
        status: "active",
      });
      store.set(`unique_identifiers/${ninHash}`, {
        identifierHash: ninHash,
        identifierType: "nin",
        ownerUid: "owner_1",
      });

      const plateHash = hashIdentifier("plate_number", "LAG123AA");
      store.set("drivers/owner_1", {
        uid: "owner_1",
        status: "active",
        isOnline: false,
      });
      store.set("drivers/owner_1/vehicles/veh_1", {
        id: "veh_1",
        driverId: "owner_1",
        licensePlate: "LAG123AA",
        isActiveSelected: false,
      });
      store.set(`unique_identifiers/${plateHash}`, {
        identifierHash: plateHash,
        identifierType: "plate_number",
        ownerUid: "owner_1",
        entityId: "veh_1",
      });
    });

    test("blocks non-owner from releasing another user's identifier", async () => {
      await assert.rejects(
        () =>
          releaseIdentifier.run({
            app: { appId: "com.sesetech.sese_ride", alreadyConsumed: false },
            auth: {
              uid: "other_1",
              token: { auth_time: recentAuthTimeSec() },
            },
            data: { type: "nin", value: "12345678901" },
          } as any),
        (err: any) => err.code === "permission-denied"
      );
    });

    test("blocks release when authentication is stale (> 15m)", async () => {
      await assert.rejects(
        () =>
          releaseIdentifier.run({
            app: { appId: "com.sesetech.sese_ride", alreadyConsumed: false },
            auth: {
              uid: "owner_1",
              token: { auth_time: recentAuthTimeSec() - 3600 },
            },
            data: { type: "nin", value: "12345678901" },
          } as any),
        (err: any) => err.code === "unauthenticated"
      );
    });

    test("allows verified recent owner to release their identifier", async () => {
      const res = await releaseIdentifier.run({
        app: { appId: "com.sesetech.sese_ride", alreadyConsumed: false },
        auth: {
          uid: "owner_1",
          token: { auth_time: recentAuthTimeSec() },
        },
        data: { type: "nin", value: "12345678901" },
      } as any);
      assert.strictEqual(res.success, true);
      const ninHash = hashIdentifier("nin", "12345678901");
      assert.strictEqual(store.has(`unique_identifiers/${ninHash}`), false);
    });

    test("blocks releasing an active vehicle while driver is online", async () => {
      store.set("drivers/owner_1", {
        uid: "owner_1",
        status: "active",
        isOnline: true,
      });
      store.set("drivers/owner_1/vehicles/veh_1", {
        id: "veh_1",
        driverId: "owner_1",
        licensePlate: "LAG123AA",
        isActiveSelected: true,
      });
      await assert.rejects(
        () =>
          releaseVehicle.run({
            app: { appId: "com.sesetech.sese_ride", alreadyConsumed: false },
            auth: { uid: "owner_1", token: {} },
            data: { vehicleId: "veh_1" },
          } as any),
        (err: any) => err.code === "failed-precondition"
      );
    });

    test("releases vehicle and unique plate binding when offline", async () => {
      const res = await releaseVehicle.run({
        app: { appId: "com.sesetech.sese_ride", alreadyConsumed: false },
        auth: { uid: "owner_1", token: {} },
        data: { vehicleId: "veh_1" },
      } as any);
      assert.strictEqual(res.success, true);
      const plateHash = hashIdentifier("plate_number", "LAG123AA");
      assert.strictEqual(store.has("drivers/owner_1/vehicles/veh_1"), false);
      assert.strictEqual(store.has(`unique_identifiers/${plateHash}`), false);
    });
  });
});
