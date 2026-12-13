---
trigger: always_on
description: Mandatory rule for seseRide native Swift iOS — always verify against Flutter/Android (sese_ride + sese_core) before making any changes, enforce 1-to-1 parity and 0% user trust security.
---

# SeSe Ride Native Swift (`seseRide`) Parity & Zero-Trust Rule

Before making **any** change to `sese_app/seseRide` (Native Swift / SwiftUI iOS):

1. **Always Check Flutter/Android First:** Read the corresponding `.dart` file(s) in `sese_app/sese_ride/lib` and `sese_app/sese_core/lib` (and `sese_app/firestore.rules` / `sese_app/functions/` for backend logic) **line by line** before writing or editing any Swift code.
2. **Strict 1-to-1 Visual & Functional Parity:** Match the exact layout hierarchy, colors, dark/light theme behavior, card shapes, corner radii, icons, labels, tabs, modals, bottom sheets, pricing math, validation rules, and navigation flows from Flutter/Android. Never invent new layouts, generic screens, or simplified placeholders.
3. **0% User Trust Security:** Never trust client-computed financial, pricing, wallet, verification, or privileged fields. Mirror Flutter/Android's Cloud Functions (`HttpsCallable`), `firestore.rules` compliance, App Check, signed fare verification, and security guards exactly. Remove any insecure shortcut or unverified direct Firestore write that violates zero-trust.
4. **100% Backend Parity:** Every Firestore collection path, field name, enum string, timestamp, Cloud Function payload, and Storage path must match Flutter/Android identically.
5. **Preserve Native iOS Configuration:** Never overwrite `GoogleService-Info.plist` or break `FirebaseApp.configure()` / `GMSServices.provideAPIKey(...)` in `seseRideApp.swift`. Target iOS 17.6 with warning-free Swift.
6. **Keep `seseRide/MIGRATION_CHECKLIST.md` Honest & Updated:** Only mark items `[x]` after verifying true 1-to-1 visual, functional, backend, and security parity against Dart.
