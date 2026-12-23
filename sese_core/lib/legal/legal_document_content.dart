/// Types of public legal documents in SeseRide.
enum LegalDocType {
  terms,
  privacy,
  rules,
  accountDeletion,
}

/// Public legal documents for SeseRide (SESE Technology LTD).
///
/// Official public URLs:
///   - Terms & Conditions:   https://sesetech.com/terms
///   - Privacy Policy:       https://sesetech.com/PrivacyPolicy
///   - Account Deletion:     https://sesetech.com/delete
abstract final class LegalDocumentContent {
  static const String effectiveDate = 'December 23, 2026';
  static const String documentVersion = '2026.12';

  static String titleFor(LegalDocType type) {
    switch (type) {
      case LegalDocType.terms:
        return 'Terms & Conditions';
      case LegalDocType.privacy:
        return 'Privacy Policy';
      case LegalDocType.rules:
        return 'Rules & Regulations';
      case LegalDocType.accountDeletion:
        return 'Account & Data Deletion';
    }
  }

  static String contentFor(LegalDocType type) {
    switch (type) {
      case LegalDocType.terms:
        return termsOfServiceText;
      case LegalDocType.privacy:
        return privacyPolicyText;
      case LegalDocType.rules:
        return rulesAndRegulationsText;
      case LegalDocType.accountDeletion:
        return accountDeletionText;
    }
  }

  // ─────────────────────────────────────────────────────────────
  // TERMS & CONDITIONS
  // ─────────────────────────────────────────────────────────────
  static const String termsOfServiceText = '''
SESERIDE (SESE TECHNOLOGY LTD) — TERMS & CONDITIONS
Effective Date: December 23, 2026 | Version: 2026.12
Official Web Portal: https://sesetech.com/terms

1. ACCEPTANCE & GOVERNING AGREEMENT
By creating an account, accessing, or using SeseRide ("SeseRide", "SESE Technology LTD", "We", "Us"), you ("User", "Customer", "Sender", "Recipient", "Driver", "Rider") agree to be bound by these Terms & Conditions, our Rules & Regulations (Safety & Community Guidelines), our Privacy Policy (https://sesetech.com/PrivacyPolicy), and our Account & Data Deletion Policy (https://sesetech.com/delete). If you do not agree, you must stop using SeseRide immediately.

2. ELIGIBILITY, ACCOUNT REGISTRATION & ONE-ACCOUNT POLICY
• Eligibility: You must be at least 18 years old and legally capable of entering into a binding agreement to register as a driver/rider or use SeseRide independently. Where family or guardian features are offered, participation by minors is permitted only under verified parent/guardian authorization and supervision.
• Accurate Information & KYC: You agree to provide truthful, accurate, and up-to-date identity and contact details. Drivers/riders must complete identity and vehicle document verification and keep all required documents valid at all times.
• One Account Per Person: Each person is permitted one SeseRide account linked to their verified identity and phone number. Creating duplicate accounts to evade suspensions, restrictions, or policies is prohibited.
• Credential & Device Security: You are solely responsible for maintaining the confidentiality of your account credentials and device access. Manipulating location signals, tampering with the app, or using unauthorized software is prohibited and may result in permanent account deactivation.

3. ROLE OF THE SESERIDE PLATFORM
SeseRide is a technology platform that connects customers seeking rides or parcel deliveries with independent drivers and dispatch riders. SeseRide does not own vehicles and is not a direct transport or postal carrier. Customers are responsible for accurate booking details, lawful items, and payment; drivers/riders are independent service providers responsible for safe, lawful, and courteous fulfillment.

4. ORDERS, PACKAGING, DELIVERY VERIFICATION & CLAIMS WINDOW
• Sender Responsibilities: Senders must accurately describe parcel contents, provide correct pickup and drop-off addresses and recipient contact details, and securely package all items to withstand normal transit.
• Delivery Verification: Deliveries may require proof-of-delivery verification, including a photograph, recipient confirmation, or a secure delivery PIN/code. A delivery is only completed once verification steps are fulfilled.
• Waiting Time, Failed Delivery & Cancellations: Waiting fees, cancellation rules, and applicable charges are displayed transparently in the app before confirmation. Once a trip or delivery is in progress, in-app cancellation is restricted; if a recipient is unreachable after reasonable attempts, SeseRide Support may authorize return-to-sender at applicable fares. SeseRide reserves the right to cancel or reassign orders for safety, operational, or policy reasons.
• Claims Reporting Window: Any report of a lost, missing, or damaged item must be submitted through in-app Support Chat within forty-eight (48) hours of completed delivery or scheduled delivery time, together with supporting evidence (such as booking details, photos, and proof of value).

5. PROHIBITED ITEMS, PARCEL VALUE LIMIT & FUTURE INSURANCE
• Prohibited Items: All users must strictly follow SeseRide's Rules & Regulations regarding prohibited and restricted items (including weapons, hard drugs, hazardous materials, stolen or counterfeit goods, and cash bundles).
• Maximum Permitted Parcel Value & Standard Coverage Limit: Without a separate optional insurance product, the maximum permitted parcel value and SeseRide's standard platform coverage limit is ₦50,000 (Nigerian Naira), or the equivalent amount in the user's local currency (calculated using SeseRide's applicable in-app exchange rate at the time of booking) for supported countries outside Nigeria. Users must not send items valued above this limit using standard delivery.
• Future Optional Insurance: If SeseRide introduces optional parcel insurance or extended transit coverage in the future, such coverage will be governed by separate terms and fees presented before purchase.

6. PRICING, WALLET, PAYMENTS, DISPUTES & REFUNDS
• Transparent Pricing: All estimated fares, bidding offers, service fees, waiting fees, and applicable taxes or statutory charges are displayed clearly in the app before you confirm a booking. Once a fare or bid is accepted, it is binding for the agreed route.
• Payments & Driver Credits: Customers pay for rides and deliveries via the payment methods shown in the app (such as cash or licensed third-party online card/bank checkout). SeseRide does not store raw full payment card numbers. Drivers maintain platform service credits where required to settle applicable platform fees; service credits are non-withdrawable and have no cash value.
• Zero Off-App Bypass: Users and drivers must not solicit or arrange off-app payments or off-app deliveries to bypass the platform. Off-app arrangements void SeseRide safety tracking and support protection.
• Payment Disputes — No Confrontation: If a payment fails, is disputed, or a customer refuses to pay, drivers/riders must NEVER argue, fight, threaten, physically confront, or unlawfully detain anyone or their property. Leave safely and report the matter immediately through in-app Support Chat so SeseRide can review and resolve it.
• Refunds & Adjustments: Eligible refunds or fare adjustments are reviewed by SeseRide Support based on trip records and issued back through the original payment method or applicable account credit.

7. DRIVER & RIDER VERIFICATION, READINESS & INDEPENDENT STATUS
Drivers/riders must maintain valid government identification, driver's license (where applicable), vehicle registration, insurance, roadworthiness documentation, active safety permissions, and satisfy SeseRide's platform quality and readiness standards to receive orders. Drivers/riders operate as independent contractors—not employees or agents of SESE Technology LTD—and are solely responsible for their vehicle upkeep, fuel, insurance, licenses, and taxes.

8. SAFETY FEATURES, SOS & GUARDIAN / EMERGENCY CONTACTS
SeseRide provides assistive safety tools including an in-app SOS button, live trip sharing, and optional emergency/guardian contact alerts. IMPORTANT DISCLAIMER: These features are assistive tools only and depend on mobile network availability, GPS accuracy, and device battery. They do NOT replace official emergency services. In any immediate life-safety emergency, always contact local police, ambulance, or fire services directly (e.g., 112 or 199 in Nigeria, or your local emergency number).

9. IN-APP COMMUNICATIONS & COMMUNITY STANDARDS
SeseRide offers in-app voice calling (protecting your personal phone number), trip chat, and in-app Support Chat. All users must treat each other with dignity and respect in full compliance with our Rules & Regulations. Harassment, threats, discrimination, or misuse of personal contact information will result in immediate enforcement action.

10. INTELLECTUAL PROPERTY
All rights, title, and interest in the SeseRide name, logo, app design, trademarks, text, graphics, and software belong exclusively to SESE Technology LTD. Subject to your compliance with these Terms, we grant you a limited, non-exclusive, non-transferable, revocable license to use the SeseRide app for its intended lawful purpose.

11. LIMITATION OF LIABILITY, DISCLAIMERS & FORCE MAJEURE
• As-Is Service: To the fullest extent permitted by applicable law, SeseRide is provided on an "as is" and "as available" basis without warranties of uninterrupted or error-free operation.
• Liability Cap: SeseRide's total liability for any lost or damaged parcel during standard delivery is strictly capped at the verified value of the item up to a maximum of ₦50,000 (Nigerian Naira) or the equivalent amount in the user's local currency (calculated using SeseRide's applicable in-app exchange rate at the time of booking). SeseRide accepts zero liability for prohibited, unlawful, undeclared, or improperly packaged items, or for indirect, incidental, or consequential damages.
• Force Majeure: SeseRide is not liable for delays, interruptions, or failures caused by events beyond our reasonable control, including natural disasters, severe weather, telecommunications or internet outages, power failures, fuel shortages, government restrictions, strikes, or civil unrest.

12. ACCOUNT SUSPENSION, TERMINATION & DELETION
You may delete your account at any time via Settings → Legal & Compliance → Account & Data Deletion or at https://sesetech.com/delete, provided no active trip or unresolved obligation is pending. SeseRide reserves the right to warn, suspend, or permanently terminate any account immediately for safety violations, fraud, prohibited items, harassment, or legal compliance requirements.

13. GOVERNING LAW, MULTI-COUNTRY COMPLIANCE & DISPUTE RESOLUTION
These Terms are primarily governed by the laws of the Federal Republic of Nigeria, consistent with applicable consumer-protection principles. For users accessing SeseRide in supported countries outside Nigeria, your use is also subject to applicable local laws and mandatory consumer protections in your jurisdiction. Before initiating formal legal proceedings, you agree to contact SeseRide Support (in-app Support Chat or legal@sesetech.com) to seek a fair internal resolution within thirty (30) days.

14. UPDATES TO TERMS & CONTACT INFORMATION
We may update these Terms periodically to reflect legal, safety, or operational changes. When material changes occur, we will update the Effective Date and version number and notify you in the app. Continued use after notice constitutes acceptance.
• Support: support@sesetech.com (or in-app Support Chat)
• Legal Inquiries: legal@sesetech.com
• Privacy Officer: privacy@sesetech.com
• Official Web Links: https://sesetech.com/terms | https://sesetech.com/PrivacyPolicy | https://sesetech.com/delete
''';

  // ─────────────────────────────────────────────────────────────
  // RULES & REGULATIONS (SAFETY & COMMUNITY GUIDELINES)
  // ─────────────────────────────────────────────────────────────
  static const String rulesAndRegulationsText = '''
SESERIDE (SESE TECHNOLOGY LTD) — RULES & REGULATIONS
(SAFETY & COMMUNITY GUIDELINES)
Effective Date: December 23, 2026 | Version: 2026.12

SeseRide is built on mutual respect, safety, and trust across Nigeria and every community we serve. Every customer, sender, recipient, driver, and rider must follow these Rules & Regulations at all times. Violations carry strict consequences up to permanent deactivation and legal referral.

1. PROHIBITED & RESTRICTED ITEMS (ZERO TOLERANCE)
Customers and senders may NOT request delivery of—and drivers/riders may NOT knowingly carry—any of the following:
• Weapons & Harmful Equipment: Firearms, ammunition, explosives, knives, cutlasses, machetes, daggers, tasers, pepper spray canisters, or any sharp or blunt object intended as a weapon.
• Hard Drugs & Illicit Substances: Narcotics, cannabis/marijuana (where unlawful), cocaine, heroin, methamphetamine, unprescribed controlled pharmaceuticals, or drug paraphernalia.
• Hazardous & Dangerous Materials: Flammable liquids or gases, petrol/fuel, fireworks, corrosive chemicals, toxic or biohazardous waste, pressurized gas cylinders, or radioactive materials.
• Illegal, Stolen & Counterfeit Goods: Stolen property, counterfeit currency, forged identity or legal documents, fake or unregistered drugs/cosmetics, pirated goods, or contraband.
• Restricted Biological & Regulated Items: Human remains, illegal wildlife or endangered species, live animals (unless expressly permitted in a dedicated service), and unregulated alcohol or tobacco deliveries to minors.
• Unsecured High-Value Items: Cash bundles, gold or precious metals, jewelry of high value, negotiable bearer instruments, or fragile/perishable goods that are not properly packaged and declared.

• MAXIMUM PARCEL VALUE & STANDARD COVERAGE LIMIT:
  Without a separate optional insurance product, the maximum permitted parcel value and standard platform coverage limit is ₦50,000 (Nigerian Naira), or the equivalent amount in the user's local currency (calculated using SeseRide's applicable in-app exchange rate at the time of booking) for supported countries outside Nigeria. Do not send items valued above this limit using standard delivery.

• RIGHT TO REFUSE & ESCALATION:
  Drivers and riders have the full right to safely refuse any parcel they reasonably believe is prohibited, unlawful, tampered with, leaking, or unsafe—without any penalty to their account. SeseRide reserves the right to suspend accounts immediately and cooperate with law enforcement (including Nigerian authorities) whenever unlawful items are suspected.

2. DRIVER & RIDER CODE OF CONDUCT (HOW CUSTOMERS MUST BE TREATED)
Every SeseRide driver and rider MUST uphold professional, safe, and respectful behavior. Drivers/riders must NOT:
• Abuse or Harass: Engage in verbal abuse, insults, threats, harassment, intimidation, unwanted personal contact, stalking, or sexual misconduct toward any customer, passenger, or recipient.
• Fight or Confront Over Payment (STRICT RULE): If a customer fails, refuses, or disputes a payment—or if any disagreement or incident occurs—you must NEVER argue, fight, threaten, physically confront, or unlawfully detain the customer or their property. Leave the situation safely and immediately report the incident through SeseRide's in-app Support Chat so SeseRide can review and resolve it.
• Discriminate: Discriminate against any person based on tribe/ethnicity, religion, gender, nationality, disability, age, or any other protected characteristic.
• Tamper With or Withhold Packages: Open, inspect without lawful safety cause, tamper with, damage, steal, or unlawfully withhold a customer's package or belongings.
• Demand Extra Fees ("Off-App Extortion"): Demand unauthorized cash, extra fees, or compulsory tips outside the official fare displayed in the SeseRide app.
• Solicit Off-App Business: Solicit or arrange private off-app trips or deliveries with SeseRide customers to bypass the platform (doing so voids safety tracking and support).
• Drive Unsafely or Illegally: Operate a motorcycle, tricycle, or vehicle while intoxicated, impaired, or fatigued, or violate traffic and road safety laws (including helmet use, speed limits, traffic signals, and valid licensing/documents).
• Misuse Customer Information: Store, photograph for personal use, call/message outside active trip necessity, or share any customer's or recipient's phone number, home address, or personal details.
• Falsify Records: Falsify trip start/completion, GPS location status, or proof-of-delivery photos.

3. CUSTOMER CODE OF CONDUCT (HOW DRIVERS & RIDERS MUST BE TREATED)
Every SeseRide customer, sender, and recipient MUST treat drivers and riders with dignity and fairness. Customers must NOT:
• Abuse or Threaten: Verbally abuse, insult, threaten, harass, physically assault, unlawfully detain, intimidate, or discriminate against any driver or rider.
• Coerce or Deceive on Prohibited Items: Attempt to coerce, bribe, or deceive a driver/rider into carrying prohibited or unlawful items, or misrepresent package contents or weight.
• Commit Payment or Report Fraud: Refuse to pay legitimate in-app fares, initiate fraudulent chargebacks, or submit false safety, damage, or theft reports.
• Create Unsafe Pickups/Drop-Offs: Request pickups or drop-offs in knowingly dangerous, restricted, or unlawful locations without safe access.
• Pressure Unsafe Driving or Bypass Safety Steps: Pressure a driver/rider to speed, break traffic laws, ride dangerously, or skip required verification/safety steps (such as delivery PIN handoff or proof-of-delivery photos).
• Misuse Driver Information: Use a driver's phone number, vehicle details, or personal information for harassment, intimidation, or any non-trip purpose.

4. ENFORCEMENT, REPORTING & FAIR APPEALS
• Tiered Consequences: Depending on severity and history, violations may result in a formal warning, temporary account suspension, permanent account deactivation, or referral to law enforcement where required by law. Zero-tolerance offenses (violence, sexual misconduct, weapons, hard drugs, theft, or fraud) result in immediate permanent deactivation.
• How to Report an Incident: Report any safety concern, payment dispute, harassment, prohibited item, or lost/damaged parcel immediately via SeseRide's in-app Support Chat or by emailing support@sesetech.com.
• Fair Appeal & Review Process: If your account is suspended or deactivated and you believe an error occurred, you may request a fair review through in-app Support Chat or by emailing support@sesetech.com with your registered phone number and any relevant evidence.
''';

  // ─────────────────────────────────────────────────────────────
  // PRIVACY POLICY (NDPA 2023 + GOOGLE PLAY + APPLE APP STORE READY)
  // ─────────────────────────────────────────────────────────────
  static const String privacyPolicyText = '''
SESERIDE (SESE TECHNOLOGY LTD) — PRIVACY POLICY
Effective Date: December 23, 2026 | Version: 2026.12
Official Web Portal: https://sesetech.com/PrivacyPolicy

1. OUR COMMITMENT & COMPLIANCE
SESE Technology LTD ("SeseRide", "We", "Us") respects your privacy and is committed to protecting your personal data in compliance with the Nigeria Data Protection Act, 2023 (NDPA), overseen by the Nigeria Data Protection Commission (NDPC), as well as Google Play and Apple App Store privacy standards.

2. DATA WE COLLECT
We collect only the personal data necessary to provide safe, reliable ride-hailing and courier delivery services:
• Account & Profile Information: Full name, phone number, email address, profile photo, and account identifier.
• Identity & KYC Verification Data: Government-issued identification details, driver's license, vehicle registration/insurance/roadworthiness documents, date of birth, and live selfie verification—collected strictly for safety, identity verification, and regulatory compliance.
• Location Data (Foreground & Background):
  - Foreground Location (All Users): Collected while you use the app to display maps, set accurate pickup and drop-off points, calculate fares and ETAs, and track active trips.
  - Background Location (Active Drivers & Riders): Collected while a driver/rider is online or on an active trip—even when the app is minimized or the screen is locked—to match nearby orders, provide continuous live trip tracking to customers, update ETAs, and support SOS safety monitoring. Customers are not tracked in the background after trip completion.
• Camera & Photos: Accessed only when you choose to take or upload a profile photo, identity/vehicle verification documents, proof-of-delivery photos, or support attachments.
• Contacts (Optional, On Explicit Action Only): Accessed solely when you explicitly tap to select a recipient or emergency contact. SeseRide never uploads, harvests, or stores your full address book.
• Microphone & Audio (Optional): Used strictly when you place an encrypted in-app voice call, send a voice note in Support Chat, or activate optional emergency SOS audio safety recording during an active emergency.
• Emergency & Guardian Contact Information: Names, phone numbers, and relationship details of emergency or linked family/guardian contacts that you voluntarily add, used solely to deliver safety alerts and trip-sharing updates.
• Transaction & Wallet History: Booking amounts, payment status, receipts, currency conversion display, driver service credit history, and dispute records. Card and bank payments are processed securely by licensed third-party payment processors; SeseRide does NOT store raw full payment card numbers or CVV codes.
• Device, Usage & Diagnostics Data: Push notification token (to deliver order, trip, and safety alerts), app interactions, search history, crash logs, device model, operating system version, and fraud-prevention signals.
• Floating Overlay Permission (Android Drivers Only): Optional quick-return bubble shown only when a driver is online and switches to another app; requested only after explicit prominent disclosure and toggleable anytime in Settings.

3. HOW WE USE YOUR DATA
We use personal data strictly to:
• Match customers with nearby drivers/riders and fulfill ride and delivery orders.
• Calculate and display transparent fares, routes, and live ETAs.
• Verify user and driver identities to keep the community safe and prevent fraud or duplicate accounts.
• Power SOS alerts, emergency/guardian notifications, and live safety monitoring.
• Process payments, issue receipts, resolve disputes, and provide Support Chat assistance.
• Improve app reliability, diagnose crashes, and meet legal and regulatory obligations.

4. DATA SHARING — WE DO NOT SELL PERSONAL DATA
SeseRide does NOT sell, rent, or trade your personal data to third parties or advertisers. We share data only when strictly necessary:
• Between Customer & Driver During an Active Trip: Relevant trip details (such as first name, pickup/drop-off location, vehicle/plate info, live route, and masked in-app calling/chat) are shared only to complete the active order.
• Service & Infrastructure Providers: Licensed payment processors, mapping/location providers, and secure cloud/communication providers acting under strict confidentiality and data-processing obligations.
• Emergency & Guardian Contacts: Shared only when you trigger an SOS alert or enable trip sharing with your chosen contacts.
• Legal & Law Enforcement Compliance: Disclosed when required by applicable law, valid court order, or to protect life, safety, or investigate suspected illegal items or fraud.

5. DATA RETENTION & ACCOUNT DELETION
You can delete your SeseRide account and personal data at any time:
• In-App (Instant Request): Open Settings → Legal & Compliance → Account & Data Deletion, then tap Delete Account and re-authenticate.
• Web Portal: Visit https://sesetech.com/delete.
• Email Request (If You Cannot Access the App): Email support@sesetech.com from your registered email address with your registered phone number.

What Is Deleted vs. Temporarily Retained:
• Permanently Deleted: Your profile details (name, email, phone number, photo, saved addresses), login credentials, push tokens, chat/media attachments, and device identifiers are permanently erased upon completion of the deletion process.
• Temporarily Retained for Legal Compliance: Minimal financial transaction records, receipts, and safety/dispute records are retained in an access-restricted archive strictly for the period required by Nigerian financial, tax, anti-money laundering, or law-enforcement obligations (including an initial 30-day regulatory archive window), after which personal identifiers are permanently purged or anonymized.

6. YOUR DATA PROTECTION RIGHTS (NDPA 2023)
Under the Nigeria Data Protection Act, 2023 (and comparable local privacy laws where applicable), you have the right to:
• Access a copy of the personal data we hold about you.
• Correct or update inaccurate or incomplete personal information.
• Request deletion (erasure) of your account and personal data.
• Withdraw consent for optional permissions (such as location, camera, microphone, or notifications) at any time via device or app settings.
• Restrict or object to certain processing of your personal data.
• Request data portability in a structured, commonly used format.
• Lodge a complaint with the Nigeria Data Protection Commission (NDPC) or your local data protection authority.
To exercise any of these rights, contact our Data Protection Officer at privacy@sesetech.com.

7. CHILDREN'S PRIVACY
SeseRide is not intended for children under the age of 18, and we do not knowingly collect personal data from minors without verified parent/guardian authorization where family safety controls apply. If you believe a child has provided personal data without authorization, contact privacy@sesetech.com immediately so we can remove it.

8. SECURITY MEASURES
We protect your personal data using industry-standard administrative, technical, and physical safeguards—including encryption in transit, strict role-based access controls, and secure cloud storage. While no digital system can guarantee absolute security, we continuously monitor and improve our protections.

9. UPDATES & CONTACT INFORMATION
We may update this Privacy Policy from time to time and will post the updated Effective Date and version in the app and on our website.
• Data Protection Officer: privacy@sesetech.com
• Customer Support: support@sesetech.com
• Official Privacy Policy: https://sesetech.com/PrivacyPolicy
• Official Terms & Conditions: https://sesetech.com/terms
• Official Account Deletion Portal: https://sesetech.com/delete
''';

  // ─────────────────────────────────────────────────────────────
  // ACCOUNT & DATA DELETION POLICY
  // ─────────────────────────────────────────────────────────────
  static const String accountDeletionText = '''
SESERIDE (SESE TECHNOLOGY LTD) — ACCOUNT & DATA DELETION POLICY
Effective Date: December 23, 2026 | Version: 2026.12
Official Deletion Portal: https://sesetech.com/delete

1. RIGHT TO DELETION
You have the right to delete your SeseRide account, profile, and associated personal data at any time in accordance with the Nigeria Data Protection Act, 2023 (NDPA), Google Play policy, and Apple App Store guidelines.

2. HOW TO REQUEST DELETION
• Option A — In-App: Go to Settings → Legal & Compliance → Account & Data Deletion, scroll to the bottom, and tap Delete Account. You will be asked to re-authenticate to confirm your identity.
• Option B — Online Web Portal: Visit https://sesetech.com/delete and submit your registered phone number or email address. Our team will verify your request and process it within 24–48 business hours.
• Option C — Email Support: Email support@sesetech.com from your registered email address with the subject "Account Deletion Request" and your registered phone number.

3. WHAT IS DELETED VS. RETAINED
• Permanently Erased: Full name, email address, phone number, saved addresses, profile photo, login credentials, push notification tokens, chat logs, voice notes, and delivery photos.
• Temporary Regulatory Retention: To comply with Nigerian financial, tax, anti-money laundering, and safety laws, minimal transaction receipts, settlement summaries, and safety/dispute records are kept in an access-restricted archive for an initial thirty (30) days (or longer only where required by law), after which personal identifiers are permanently purged or irrevocably anonymized.

4. PREREQUISITES FOR DELETION
To protect all parties, your account can be deleted once:
• No active trip or courier delivery is currently in progress.
• No outstanding platform debt balance remains (₦0.00).
• No active safety investigation or unresolved payment dispute is pending.

5. AFTER DELETION
Your login access is revoked immediately. Deleted accounts cannot be reactivated; if you choose to return later, you will need to create a new account and complete verification again.

6. CONTACT
• Customer Support: support@sesetech.com
• Data Protection Officer: privacy@sesetech.com
• Official Deletion Portal: https://sesetech.com/delete
''';
}
