import * as admin from "firebase-admin";
import { onDocumentCreated } from "firebase-functions/v2/firestore";
import { HttpsError } from "firebase-functions/v2/https";

import { guardedOnCall } from "./accountGuard";
import {
  DEFAULT_SUPPORT_SYSTEM_PROMPT,
  getUnifiedAiSettings,
  resolveGeminiApiKeyForService,
} from "./aiVerification";
import { assertHubStaffOrAdmin } from "./verification";
import {
  isSafetyIssue,
  SAFETY_REPLY,
  HANDOVER_TEXT,
  buildLivePolicyGroundingPrompt,
} from "./supportBrain";

/**
 * SeSe Support Chat — Live Gemini AI (`gemini-3.5-flash-lite`) & Human Escalation.
 *
 * Trigger: a `senderType == 'user'` write to
 * `support_chats/{chatId}/messages/{messageId}`.
 *
 * Flow:
 *  - Exits immediately if `chat.escalatedToHuman === true` (or `status !== 'ai_active'`)
 *    or `settings.supportAiEnabled === false`.
 *  - Reads active API key (`useSharedApiKey ? sharedGeminiApiKey : supportGeminiApiKey`,
 *    fallback `process.env.GEMINI_API_KEY`), `supportModelId` (default `gemini-3.5-flash-lite`),
 *    and `supportSystemPrompt` dynamically from `system_config/ai_settings`.
 *  - Injects user's live role (`customer` vs `driver`), verification status, active trip status,
 *    live Hub policies, and the last 10 chat turns.
 *  - Calls `supportModelId` with automatic fallback to `gemini-4-hydrogen` if rate-limited (`429`).
 *  - Writes response back (`senderType: 'ai'`, `awaitingAiReply: false`), or escalates
 *    (`escalatedToHuman: true`, `status: 'pending_agent'`) and alerts Hub staff via FCM.
 */

const db = () => admin.firestore();

const HUMAN_REQUEST_PHRASE = "please connect me to a human support agent";

/**
 * Legacy keyword escalation list.
 *
 * The engine in `supportBrain.ts` supersedes this and is always consulted
 * first; this remains as a cheap pre-filter so obvious escalations skip the
 * Firestore read the engine would otherwise do.
 */
const ESCALATION_KEYWORDS = [
  "accident", "crash", "injur", "hospital", "police", "stole", "stolen",
  "theft", "fraud", "scam", "blocked", "suspend", "banned", "talk to human",
  "speak to support", "human agent", "real person", "admin", "support agent",
  "money missing", "didn't receive", "not received", "payment error", "lawyer",
  "court", "connect to agent", "representative",
];

export function messageNeedsHumanHeuristic(text: string): boolean {
  const lower = text.toLowerCase();
  return ESCALATION_KEYWORDS.some((k) => lower.includes(k));
}

export function parseGeminiReply(raw: string): { needsHuman: boolean; reply: string } | null {
  try {
    const cleaned = raw
      .replace(/```json\s*/gi, "")
      .replace(/```/g, "")
      .trim();
    const start = cleaned.indexOf("{");
    const end = cleaned.lastIndexOf("}");
    if (start < 0 || end <= start) return null;
    const parsed = JSON.parse(cleaned.slice(start, end + 1)) as {
      needsHuman?: unknown;
      reply?: unknown;
    };
    if (typeof parsed.reply !== "string" || !parsed.reply.trim()) return null;
    return { needsHuman: parsed.needsHuman === true, reply: parsed.reply.trim() };
  } catch {
    return null;
  }
}

/**
 * Optional LLM fallback persona. Only used when `SUPPORT_BOT_USE_LLM=true` AND
 * `GEMINI_API_KEY` is provisioned — both off by default.
 *
 * The live knowledge the assistant is expected to know lives in
 * `supportBrain.ts` (product facts) and the ARTICLES table (KB). This prompt
 * is a thin persona wrapper so a model, if ever enabled, is told to defer to
 * those facts rather than invent its own.
 */
/**
 * Builds live account verification + active trip status context for the AI prompt.
 */
async function buildLiveUserSupportContext(
  userId: string,
  userRole: "customer" | "driver"
): Promise<string> {
  if (!userId) return "User Role: Unknown\nVerification Status: Unknown\nActive Trip: None";
  try {
    const [uSnap, dSnap, custTripSnap, drvTripSnap, partTripSnap] = await Promise.all([
      db().collection("users").doc(userId).get().catch(() => null),
      userRole === "driver"
        ? db().collection("drivers").doc(userId).get().catch(() => null)
        : Promise.resolve(null),
      db().collection("trips").where("customerId", "==", userId).limit(5).get().catch(() => null),
      userRole === "driver"
        ? db().collection("trips").where("driverId", "==", userId).limit(5).get().catch(() => null)
        : Promise.resolve(null),
      db().collection("trips").where("participantUids", "array-contains", userId).limit(5).get().catch(() => null),
    ]);

    const u = (uSnap?.exists ? uSnap.data() : {}) as Record<string, unknown>;
    const d = (dSnap?.exists ? dSnap.data() : {}) as Record<string, unknown>;

    const customerVerif = String(
      u.customerVerificationStatus ?? u.verificationStatus ?? (u.isVerifiedCustomer === true ? "verified" : "unverified")
    );
    const driverVerif = String(
      d.verificationStatus ?? d.profileStatus ?? (d.isProfileVerified === true ? "approved" : "unverified")
    );
    const verifLine =
      userRole === "driver"
        ? `Driver Profile Verification: ${driverVerif} (profileVerified=${d.isProfileVerified === true}, vehicleVerified=${d.isVehicleVerified === true}, canGoOnline=${d.canGoOnline === true}${d.aiEscalationReason ? `, escalationReason="${String(d.aiEscalationReason)}"` : ""})`
        : `Customer Verification: ${customerVerif} (isVerifiedCustomer=${u.isVerifiedCustomer === true}${u.aiEscalationReason ? `, escalationReason="${String(u.aiEscalationReason)}"` : ""})`;

    const allTrips = [
      ...(custTripSnap?.docs ?? []),
      ...(drvTripSnap?.docs ?? []),
      ...(partTripSnap?.docs ?? []),
    ];
    const LIVE_TRIP_STATUSES = new Set([
      "SEARCHING_DRIVER",
      "WAITING_FOR_ACCEPTANCE",
      "MARKETPLACE_OPEN",
      "MARKETPLACE_LIST",
      "BIDDING",
      "DRIVER_ACCEPTED",
      "DRIVER_ARRIVING",
      "DRIVER_ARRIVED",
      "IN_PROGRESS",
      "PENDING_CUSTOMER_APPROVAL",
      "PENDING_PAYMENT",
    ]);
    let activeTripSummary = "None";
    for (const docSnap of allTrips) {
      const td = docSnap.data() ?? {};
      const st = String(td.status ?? "").toUpperCase();
      if (LIVE_TRIP_STATUSES.has(st)) {
        activeTripSummary = `Trip ${docSnap.id}: status=${td.status}, service=${td.serviceType ?? "ride"}, fare=${td.fareFormatted ?? td.totalFare ?? ""}, payment=${td.paymentMethod ?? "cash"}, pickup="${String(td.pickupAddress ?? "").slice(0, 60)}", dropoff="${String(td.dropoffAddress ?? "").slice(0, 60)}"`;
        break;
      }
    }

    const name = String(u.fullName ?? d.fullName ?? "SeSe User").trim();
    const seqId = String(d.sequentialId ?? u.sequentialId ?? u.customerSequentialId ?? "").trim();

    return [
      "[LIVE USER & TRIP CONTEXT]",
      `User Name: ${name}${seqId ? ` (ID: ${seqId})` : ""}`,
      `Active Mode / Role: ${userRole === "driver" ? "Driver Mode" : "Customer Mode"}`,
      verifLine,
      `Active Trip Status: ${activeTripSummary}`,
    ].join("\n");
  } catch (err) {
    console.warn("buildLiveUserSupportContext failed:", err);
    return `Active Mode / Role: ${userRole === "driver" ? "Driver Mode" : "Customer Mode"}`;
  }
}

async function askLiveGeminiSupport(params: {
  userText: string;
  history: Array<{ senderType: string; text: string }>;
  userId: string;
  userRole: "customer" | "driver";
  apiKey: string;
  modelId: string;
  supportSystemPrompt: string;
}): Promise<{ needsHuman: boolean; reply: string } | null> {
  const { userText, history, userId, userRole, apiKey, modelId, supportSystemPrompt } = params;
  if (!apiKey) return null;

  const [livePolicyBlock, liveUserContext] = await Promise.all([
    buildLivePolicyGroundingPrompt(userRole),
    buildLiveUserSupportContext(userId, userRole),
  ]);

  const jsonContract = [
    "REPLY FORMAT: Strict JSON only, no markdown fences:",
    '{"needsHuman": <true|false>, "reply": "<concise helpful reply matching user language>"}',
  ].join("\n");

  const systemInstruction = [
    supportSystemPrompt.trim() || DEFAULT_SUPPORT_SYSTEM_PROMPT,
    livePolicyBlock,
    liveUserContext,
    jsonContract,
  ].join("\n\n");

  const contents = [
    ...history.slice(-10).map((turn) => ({
      role: turn.senderType === "user" ? "user" : "model",
      parts: [{ text: turn.text }],
    })),
    { role: "user", parts: [{ text: userText }] },
  ];

  const modelsToTry = Array.from(
    new Set([modelId || "gemini-2.5-flash-lite", "gemini-2.5-flash"])
  );

  for (const candidateModel of modelsToTry) {
    const endpoint = `https://generativelanguage.googleapis.com/v1beta/models/${encodeURIComponent(candidateModel)}:generateContent?key=${encodeURIComponent(apiKey)}`;
    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(), 25000);
    try {
      const res = await fetch(endpoint, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          system_instruction: { parts: [{ text: systemInstruction }] },
          contents,
          generationConfig: {
            temperature: 0.3,
            maxOutputTokens: 400,
            responseMimeType: "application/json",
          },
        }),
        signal: controller.signal,
      });

      if (!res.ok) {
        const errBody = await res.text().catch(() => "");
        console.warn(`supportBot: ${candidateModel} HTTP ${res.status}: ${errBody.slice(0, 140)}`);
        if (res.status === 429 || res.status === 503 || res.status === 404) {
          continue; // Automatic rate-limit / unavailable fallback to next model (e.g., gemini-4-hydrogen)
        }
        return null;
      }

      const json = (await res.json()) as {
        candidates?: Array<{ content?: { parts?: Array<{ text?: string }> } }>;
      };
      const text = json.candidates?.[0]?.content?.parts
        ?.map((p) => p.text ?? "")
        .join("")
        .trim();
      if (!text) continue;

      const parsed = parseGeminiReply(text);
      if (parsed) return parsed;
      // Plain text graceful fallback if model responded cleanly without JSON wrapper
      return {
        needsHuman: messageNeedsHumanHeuristic(text),
        reply: text,
      };
    } catch (e) {
      console.warn(`supportBot: ${candidateModel} call failed:`, e);
    } finally {
      clearTimeout(timeout);
    }
  }
  return null;
}

async function postAiMessage(
  chatId: string,
  text: string,
  topic?: string
): Promise<void> {
  const chatRef = db().collection("support_chats").doc(chatId);
  const batch = db().batch();
  const msgRef = chatRef.collection("messages").doc();

  batch.set(msgRef, {
    senderId: "ai_assistant",
    senderType: "ai",
    text,
    type: "text",
    ...(topic ? { topic } : {}),
    timestamp: admin.firestore.FieldValue.serverTimestamp(),
  });

  batch.update(chatRef, {
    lastMessage: text,
    awaitingAiReply: false,
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
  });

  await batch.commit();
}

async function escalateChat(
  chatId: string,
  reason: string,
  reasonDetail?: string,
  customHandoverText?: string
): Promise<void> {
  const chatRef = db().collection("support_chats").doc(chatId);
  const batch = db().batch();
  const msgRef = chatRef.collection("messages").doc();

  // A safety escalation gets its own wording unless a tailored AI handover was provided.
  const text =
    (customHandoverText && customHandoverText.trim()) ||
    (reason === "safety" ? SAFETY_REPLY : HANDOVER_TEXT);

  batch.set(msgRef, {
    senderId: "ai_assistant",
    senderType: "ai",
    text,
    type: "text",
    timestamp: admin.firestore.FieldValue.serverTimestamp(),
  });

  batch.update(chatRef, {
    status: "pending_agent",
    escalatedToHuman: true,
    awaitingAiReply: false,
    assignedTo: "human_queue",
    escalateReason: reason,
    escalateDetail: reasonDetail ?? null,
    escalatedAt: admin.firestore.FieldValue.serverTimestamp(),
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    lastMessage: text,
  });

  await batch.commit();

  // Broadcast high-priority alert to the hub agent topic so a human
  // agent can claim the ticket.
  try {
    await admin.messaging().send({
      topic: "admin_support_alerts",
      notification: {
        title: reason === "safety" ? "URGENT: Safety escalation" : "Support Escalation",
        body: `Chat session ${chatId} needs a human agent (${reason}).`,
      },
      // High priority so the agent alert breaks through Doze.
      android: {
        priority: "high",
        notification: { sound: "sese_alert_chime", channelId: "sese_chat" },
      },
      apns: {
        payload: { aps: { sound: "default", "interruption-level": "time-sensitive" } },
      },
      data: { type: "support_escalation", chatId, sessionId: chatId, reason },
    });
  } catch (e) {
    console.warn(`supportBot: FCM escalation push failed: ${e}`);
  }
}

/**
 * Trigger: a hub AGENT replies in `support_chats/{chatId}/messages` →
 * notify the ticket owner (in-app + FCM) so they are not left waiting.
 *
 * Replaces `onSupportTicketReply`, which watched `support_tickets/{ticketId}` —
 * a legacy collection with no writers left, so it never fired and was dead
 * code rather than a working notification.
 *
 * Skips `ai_active` sessions: an agent does not hold those, and this must not
 * double-fire with the AI path.
 */
export const onAgentReplied = onDocumentCreated(
  "support_chats/{chatId}/messages/{messageId}",
  async (event) => {
    const msg = event.data?.data();
    if (!msg) return;
    if (String(msg.senderType ?? msg.sender ?? "") !== "agent") return;

    const chatId = event.params.chatId;
    let chat: admin.firestore.DocumentData | undefined;
    try {
      chat = (await db().collection("support_chats").doc(chatId).get()).data();
    } catch {
      return;
    }
    if (!chat) return;
    // The AI owns ai_active sessions; agents only join after escalation.
    if (chat["status"] === "ai_active") return;

    const userId = String(chat["userId"] ?? "");
    if (!userId) return;

    const text = String(msg["text"] ?? "").trim();
    const preview = text.length > 90 ? `${text.slice(0, 90)}…` : text;
    const body =
      preview ||
      (String(msg["type"] ?? "") === "image"
        ? "A support agent sent you a photo."
        : "A support agent replied to your ticket.");

    try {
      await admin.messaging().send({
        topic: `user_${userId}`,
        notification: { title: "Support replied", body },
        android: {
          priority: "high",
          notification: { sound: "sese_alert_chime" },
        },
        apns: { payload: { aps: { sound: "default" } } },
        data: { type: "support_reply", chatId, sessionId: chatId },
      });
    } catch (e) {
      console.warn(`onAgentReplied: FCM send failed: ${e}`);
    }
  }
);

/**
 * Primary trigger: answers user messages in `support_chats/{chatId}/messages/{messageId}`
 * while session status is `ai_active`.
 */
export const onSupportMessageCreated = onDocumentCreated(
  "support_chats/{chatId}/messages/{messageId}",
  async (event) => {
    const msg = event.data?.data();
    if (!msg) return;

    // Check senderType (new) or sender (legacy)
    const senderType = msg["senderType"] ?? msg["sender"];
    if (senderType !== "user") return;

    const chatId = event.params.chatId;
    const chatSnap = await db()
      .collection("support_chats")
      .doc(chatId)
      .get();
    if (!chatSnap.exists) return;
    const chatData = chatSnap.data()!;
    if (chatData["escalatedToHuman"] === true || chatData["status"] !== "ai_active") {
      // Chat is already escalated to human support / active agent session:
      // push notify SeseHub staff so follow-up messages never go unnoticed.
      const userName = String(chatData["userName"] ?? chatData["userEmail"] ?? "Customer").trim();
      const rawMsg = String(msg["text"] ?? "").trim();
      const msgType = String(msg["type"] ?? "text");
      const preview = rawMsg.length > 90
        ? `${rawMsg.slice(0, 90)}…`
        : (rawMsg || (msgType === "image" ? "Sent an image." : msgType === "audio" ? "Sent a voice note." : "New support message."));
      const payload = {
        notification: {
          title: `Support Message · ${userName}`,
          body: preview,
        },
        android: {
          priority: "high" as const,
          notification: { sound: "sese_alert_chime", channelId: "sese_chat" },
        },
        apns: {
          payload: { aps: { sound: "default", "interruption-level": "time-sensitive" } },
        },
        data: {
          type: "support_message",
          chatId,
          sessionId: chatId,
          targetTab: "support",
        },
      };

      const assignedEmail = String(chatData["assignedAgentEmail"] ?? "").trim().toLowerCase();
      try {
        await admin.messaging().send({
          topic: "admin_support_alerts",
          ...payload,
        });
        if (assignedEmail) {
          await admin.messaging().send({
            topic: `staff_${assignedEmail}`,
            ...payload,
          });
        }
      } catch (e) {
        console.warn(`onSupportMessageCreated: Hub FCM notify failed: ${e}`);
      }
      return;
    }

    const msgType = String(msg["type"] ?? "text");
    const rawUserText = String(msg["text"] ?? "").trim();
    const userText = rawUserText.length > 1200 ? rawUserText.slice(0, 1200) : rawUserText;
    const hasImage = typeof msg["imageUrl"] === "string" && msg["imageUrl"].length > 0;
    const hasAudio = msgType === "audio" || (typeof msg["audioUrl"] === "string" && msg["audioUrl"].length > 0);

    // Per-user anti-abuse rate limit (max 10 user messages per 60 seconds)
    const senderId = String(msg["senderId"] ?? chatData["userId"] ?? "").trim();
    if (senderId) {
      const windowStart = admin.firestore.Timestamp.fromMillis(Date.now() - 60 * 1000);
      const recentUserMsgs = await db()
        .collection("support_chats")
        .doc(chatId)
        .collection("messages")
        .where("senderId", "==", senderId)
        .where("createdAt", ">=", windowStart)
        .limit(11)
        .get()
        .catch(() => null);
      if (recentUserMsgs && recentUserMsgs.size > 10) {
        await postAiMessage(
          chatId,
          "You are sending messages very quickly. Please wait a moment before sending another message so we can assist you properly.",
          "rate_limited"
        );
        return;
      }
    }

    // Explicit "Talk to Human Support" button request escalates immediately regardless of AI toggle
    if (userText.toLowerCase() === HUMAN_REQUEST_PHRASE) {
      await escalateChat(chatId, "user_requested", userText);
      return;
    }

    if (!userText) {
      if (hasAudio) {
        await escalateChat(
          chatId,
          "voice_note",
          "User sent a voice note requiring a human agent to listen."
        );
        return;
      }
      if (hasImage) {
        await postAiMessage(
          chatId,
          "Thanks — I received your image! Could you briefly type what issue it shows so I can help right away, or tap Talk to Human Support to connect with an agent?",
          "image_only"
        );
        return;
      }
      return;
    }

    // Load unified AI Control Center settings from system_config/ai_settings
    const [aiSettings, supportApiKey] = await Promise.all([
      getUnifiedAiSettings(),
      resolveGeminiApiKeyForService("support"),
    ]);

    if (!aiSettings.supportAiEnabled) {
      await escalateChat(chatId, "ai_disabled", userText);
      return;
    }

    // Immediate safety / urgent human escalation guardrails
    if (isSafetyIssue(userText)) {
      await escalateChat(chatId, "safety", userText);
      return;
    }

    // Recent 10 thread context turns (excluding the triggering message itself)
    const currentMessageId = event.params.messageId;
    let history: Array<{ senderType: string; text: string }> = [];
    try {
      const recent = await db()
        .collection("support_chats")
        .doc(chatId)
        .collection("messages")
        .orderBy("timestamp", "desc")
        .limit(11)
        .get();
      history = recent.docs
        .filter((d) => d.id !== currentMessageId)
        .reverse()
        .map((d) => ({
          senderType: String(d.data()["senderType"] ?? d.data()["sender"] ?? "user"),
          text: String(d.data()["text"] ?? ""),
        }))
        .filter((t) => t.text.length > 0)
        .slice(-10);
    } catch (e) {
      console.warn(`supportBot: history read failed: ${e}`);
    }

    const userId = String(chatData["userId"] ?? "");
    const userRole = chatData["userRole"] === "driver" ? "driver" : "customer";

    // Mark chat as typing/awaiting reply while live Gemini evaluates
    const chatRef = db().collection("support_chats").doc(chatId);
    await chatRef.update({ awaitingAiReply: true }).catch(() => {});

    let verdict: { needsHuman: boolean; reply: string } | null = null;
    try {
      verdict = await askLiveGeminiSupport({
        userText,
        history,
        userId,
        userRole,
        apiKey: supportApiKey,
        modelId: aiSettings.supportModelId,
        supportSystemPrompt: aiSettings.supportSystemPrompt,
      });
    } catch (e) {
      console.warn(`supportBot: Gemini live call failed: ${e}`);
    }

    if (verdict) {
      if (verdict.needsHuman || messageNeedsHumanHeuristic(userText)) {
        await escalateChat(chatId, "ai_or_urgent_escalation", userText, verdict.reply);
        return;
      }
      await postAiMessage(chatId, verdict.reply, aiSettings.supportModelId);
      return;
    }

    // Fallback: if heuristic asks for human OR no AI response available, escalate to Hub Support Inbox
    await escalateChat(
      chatId,
      messageNeedsHumanHeuristic(userText) ? "urgent_or_human_request" : "ai_unavailable",
      userText,
      "I'm connecting you to a human SeSe support agent now so you get immediate assistance."
    );
  }
);

/**
 * Callable Function: hubClaimSupportChat
 *
 * Server-authoritative atomic claim for pending support chats in SeseHub.
 * Verifies Hub staff / admin authorization, ensures the session is still
 * pending/unclaimed, transitions status to `agent_connected`, and posts
 * the agent's greeting message atomically.
 */
export const hubClaimSupportChat = guardedOnCall(async (request) => {
  await assertHubStaffOrAdmin(request.auth);
  const adminUid = request.auth!.uid;
  const chatId = String(request.data?.chatId ?? "").trim();
  if (!chatId) {
    throw new HttpsError("invalid-argument", "chatId is required.");
  }
  const requestedName = String(request.data?.agentName ?? "").trim().slice(0, 80);
  const tokenName = String(request.auth?.token?.name ?? request.auth?.token?.email ?? "").trim().slice(0, 80);
  const agentName = requestedName || tokenName || "Support Agent";

  const chatRef = db().collection("support_chats").doc(chatId);
  await db().runTransaction(async (tx) => {
    const snap = await tx.get(chatRef);
    if (!snap.exists) {
      throw new HttpsError("not-found", "Support chat session no longer exists.");
    }
    const data = snap.data()!;
    const currentStatus = String(data.status ?? "");
    const assigned = String(data.assignedAgentId ?? "").trim();

    if (currentStatus === "agent_connected" && assigned === adminUid) {
      return; // Idempotent retry by the same agent
    }
    if (
      (currentStatus !== "pending_agent" && currentStatus !== "open" && currentStatus !== "escalated") ||
      (assigned.length > 0 && assigned !== adminUid)
    ) {
      throw new HttpsError(
        "failed-precondition",
        "This chat was already claimed or resolved."
      );
    }

    tx.update(chatRef, {
      assignedAgentId: adminUid,
      assignedAgentName: agentName,
      status: "agent_connected",
      escalatedToHuman: true,
      awaitingAiReply: false,
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      lastMessage: `${agentName} joined the chat.`,
    });

    const msgRef = chatRef.collection("messages").doc();
    tx.set(msgRef, {
      senderId: adminUid,
      senderType: "agent",
      type: "text",
      text: `Hello! I am ${agentName} from SeSe Support. How can I help you today?`,
      timestamp: admin.firestore.FieldValue.serverTimestamp(),
    });
  });

  return { ok: true, chatId, assignedAgentId: adminUid };
});


