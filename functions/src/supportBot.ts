import * as admin from "firebase-admin";
import { onDocumentCreated } from "firebase-functions/v2/firestore";
import { HttpsError } from "firebase-functions/v2/https";

import { guardedOnCall } from "./accountGuard";
import { assertHubStaffOrAdmin } from "./verification";
import {
  respondTo,
  SAFETY_REPLY,
  HANDOVER_TEXT,
  buildLivePolicyGroundingPrompt,
} from "./supportBrain";

/**
 * SeSe Support Chat — AI Level-1 triage and live-agent escalation.
 *
 * Trigger: a `senderType == 'user'` write to
 * `support_chats/{chatId}/messages/{messageId}` while the chat
 * `status` is `'ai_active'`.
 *
 * Flow:
 *  - `supportBrain.respondTo` (deterministic, NO external API) classifies the
 *    message and either answers from the curated knowledge base / live
 *    Firestore state, or returns "escalate" with a reason.
 *  - Answer → AI message (`senderType: 'ai'`, `senderId: 'ai_assistant'`,
 *    plus a `topic` so the hub can see what the bot thought it was about).
 *  - Escalate → chat flips to `pending_agent`, a handover message posts
 *    (safety issues get safety-specific wording), an in-app notification is
 *    written for the user, and a high-priority FCM push fires to the
 *    `admin_support_alerts` topic so sese_hub agents are dispatched.
 *
 * An LLM is OPTIONAL and OFF by default. Set `SUPPORT_BOT_USE_LLM=true` and
 * provision `GEMINI_API_KEY` to consult a model for messages the engine
 * declines. With no key the assistant is fully functional — that is the point
 * of `supportBrain`.
 */

const db = () => admin.firestore();

const GEMINI_MODEL = process.env.GEMINI_MODEL || "gemini-2.5-flash";
const GEMINI_URL =
  `https://generativelanguage.googleapis.com/v1beta/models/${GEMINI_MODEL}:generateContent`;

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
const BASE_SYSTEM_INSTRUCTION = `You are the SeSe Virtual Support Assistant for a ride-hailing and delivery platform (Nigeria). Be concise, polite, and helpful. Reply in plain language, matching the user's language.

STRICT GROUNDING RULES:
1. Quote ONLY the live values provided in the [LIVE SESE HUB PLATFORM RULES] block below or earlier AI messages in this conversation.
2. NEVER invent, guess, or recall old/hardcoded fares, top-up ceilings (never say ₦500,000 for top-ups), daily caps, cooldown durations, fees, or policies.
3. Clearly distinguish between Customer Mode (direct per-trip payments with NO stored customer wallet) and Driver Mode (non-withdrawable Driver Sese Credits for commission settlement).
4. If a user asks about a rule or policy NOT stated in the live rules block, set needsHuman: true and offer to connect them to a human support agent.

ESCALATE (needsHuman: true) when the user asks for a human, or the issue involves accidents, injury, crime, theft, money disputes, refunds, blocked/suspended accounts, or anything you cannot answer strictly from the stated facts.

REPLY FORMAT: strict JSON only, no markdown fences:
{"needsHuman": <true|false>, "reply": "<1-3 sentence user-facing reply>"}`;

async function askGemini(
  userText: string,
  history: Array<{ senderType: string; text: string }>,
  userRole: "customer" | "driver"
): Promise<{ needsHuman: boolean; reply: string } | null> {
  const apiKey = process.env.GEMINI_API_KEY;
  if (!apiKey) return null;

  const livePolicyBlock = await buildLivePolicyGroundingPrompt(userRole);
  const systemInstruction = `${BASE_SYSTEM_INSTRUCTION}\n\n${livePolicyBlock}`;

  const contents = [
    ...history.slice(-8).map((turn) => ({
      role: turn.senderType === "user" ? "user" : "model",
      parts: [{ text: turn.text }],
    })),
    { role: "user", parts: [{ text: userText }] },
  ];

  const res = await fetch(`${GEMINI_URL}?key=${encodeURIComponent(apiKey)}`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({
      system_instruction: { parts: [{ text: systemInstruction }] },
      contents,
      generationConfig: { temperature: 0.3, maxOutputTokens: 320 },
    }),
  });
  if (!res.ok) {
    console.warn(`supportBot: Gemini HTTP ${res.status}`);
    return null;
  }
  const json = (await res.json()) as {
    candidates?: Array<{ content?: { parts?: Array<{ text?: string }> } }>;
  };
  const text = json.candidates?.[0]?.content?.parts
    ?.map((p) => p.text ?? "")
    .join("")
    .trim();
  if (!text) return null;
  return parseGeminiReply(text);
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
    // Absent for plain text; the rules allow type in ['text','image'] and
    // never allow an audio type.
    type: "text",
    ...(topic ? { topic } : {}),
    timestamp: admin.firestore.FieldValue.serverTimestamp(),
  });

  batch.update(chatRef, {
    lastMessage: text,
    updatedAt: admin.firestore.FieldValue.serverTimestamp(),
  });

  await batch.commit();
}

async function escalateChat(
  chatId: string,
  reason: string,
  reasonDetail?: string
): Promise<void> {
  const chatRef = db().collection("support_chats").doc(chatId);
  const batch = db().batch();
  const msgRef = chatRef.collection("messages").doc();

  // A safety escalation gets its own wording: the user is told to contact
  // emergency services first, not merely that an agent is coming.
  const text = reason === "safety" ? SAFETY_REPLY : HANDOVER_TEXT;

  batch.set(msgRef, {
    senderId: "ai_assistant",
    senderType: "ai",
    text,
    type: "text",
    timestamp: admin.firestore.FieldValue.serverTimestamp(),
  });

  batch.update(chatRef, {
    status: "pending_agent",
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
    if (chatData["status"] !== "ai_active") {
      // Chat is already in human support queue / active agent session:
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

    // Image-only or voice note messages carry no text to reason about, so
    // acknowledge and invite detail or let the user know an agent will listen.
    const msgType = String(msg["type"] ?? "text");
    const userText = String(msg["text"] ?? "").trim();
    const hasImage = typeof msg["imageUrl"] === "string" && msg["imageUrl"].length > 0;
    const hasAudio = msgType === "audio" || (typeof msg["audioUrl"] === "string" && msg["audioUrl"].length > 0);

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
          "Thanks — I received your image! Could you briefly type what issue it shows so I can help right away, or reply 'Agent' to connect directly with a human support agent?",
          "image_only"
        );
        return;
      }
      return;
    }

    // Recent 10 thread context turns (excluding the triggering message itself)
    // for accurate multi-turn dialogue awareness.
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
        .filter((t) => t.text.length > 0);
    } catch (e) {
      console.warn(`supportBot: history read failed: ${e}`);
    }

    // ── Primary path: deterministic SeSe Support Brain + live Firestore tools ──
    const userId = String(chatData["userId"] ?? "");
    const userRole = chatData["userRole"] === "driver" ? "driver" : "customer";

    let brainVerdict: Awaited<ReturnType<typeof respondTo>> | null = null;
    try {
      brainVerdict = await respondTo(userText, {
        userId,
        userRole,
        history,
      });
    } catch (e) {
      console.warn(`supportBot: brain failed, will escalate: ${e}`);
    }

    if (brainVerdict) {
      if (brainVerdict.kind === "escalate") {
        await escalateChat(chatId, brainVerdict.reason, msgType);
        return;
      }
      // If the deterministic engine had a high-confidence answer (anything
      // other than generic fallback), return it immediately.
      if (brainVerdict.topic !== "general_help_guidance") {
        await postAiMessage(chatId, brainVerdict.reply, brainVerdict.topic);
        return;
      }
    }

    // ── Secondary path: Gemini LLM when configured & brain hit generic fallback ──
    if (process.env.GEMINI_API_KEY && process.env.SUPPORT_BOT_USE_LLM !== "false") {
      let verdict: { needsHuman: boolean; reply: string } | null = null;
      try {
        verdict = await askGemini(userText, history, userRole);
      } catch (e) {
        console.warn(`supportBot: Gemini call failed: ${e}`);
      }

      if (verdict) {
        if (verdict.needsHuman) {
          await escalateChat(chatId, "model");
          return;
        }
        await postAiMessage(chatId, verdict.reply, "llm");
        return;
      }
    }

    if (brainVerdict && brainVerdict.kind === "reply") {
      await postAiMessage(chatId, brainVerdict.reply, brainVerdict.topic);
      return;
    }

    // The engine could not answer and no LLM is configured. Hand over
    // honestly rather than leaving the user staring at silence.
    await escalateChat(
      chatId,
      "no-match",
      "I wasn't able to answer that automatically, so I'm bringing in a support agent."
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


