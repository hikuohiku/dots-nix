#!/usr/bin/env node
/**
 * Discord Gateway 常駐リレー。
 * 許可されたユーザーからの Bot メンションを受け取り、T3 Code のスレッドへ転送して
 * 応答を Discord へ返信する。処理中は Discord の入力中表示（typing indicator）を維持する。
 */
import { spawn } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const MODULE_DIR = path.dirname(fileURLToPath(import.meta.url));
const DEFAULT_SCHEMA_PATH = path.join(MODULE_DIR, "reply-schema.json");

const DISCORD_API = "https://discord.com/api/v10";
const USER_AGENT = "DiscordBot (https://github.com/hikuohiku/dots-nix, 1)";
const INTENTS_WITH_CONTENT = (1 << 0) | (1 << 9) | (1 << 15); // GUILDS | GUILD_MESSAGES | MESSAGE_CONTENT
const INTENTS_BASIC = (1 << 0) | (1 << 9); // GUILDS | GUILD_MESSAGES
const FATAL_CLOSE_CODES = new Set([4004, 4010, 4011, 4012, 4013]);
const MAX_DISCORD_LEN = 2000;
const RESET_COMMANDS = new Set(["reset", "!reset", "/reset", "リセット"]);

const DEFAULT_CONFIG = {
  project: path.join(process.env.HOME || "", ".t3", "scratch"),
  threadMode: "fixed",
  fixedThreadId: null,
  fixedThreadTitle: "Discord Relay (hiro-agent)",
  provider: "antigravity",
  model: "gemini-helium",
  modelOptions: ["thought_level=low"],
  allowedGuildIds: [],
  allowedUserIds: [],
  allowedChannelIds: [],
  contextMessages: 10,
  typingIntervalMs: 8000,
  turnTimeoutMs: 600000,
  autoSnooze: true,
  activeWindowMs: 600000,
  maxActiveWindowMs: 7200000,
  passiveDebounceMs: 2000,
  maxConsecutiveBotReplies: 5,
};

function log(level, message, extra = undefined) {
  const ts = new Date().toISOString();
  const suffix = extra === undefined ? "" : ` ${JSON.stringify(extra)}`;
  const line = `[${ts}] [${level}] ${message}${suffix}`;
  if (level === "error" || level === "warn") {
    console.error(line);
  } else {
    console.log(line);
  }
}

export function loadConfig(configPath) {
  const merged = { ...DEFAULT_CONFIG };
  if (configPath && fs.existsSync(configPath)) {
    const parsed = JSON.parse(fs.readFileSync(configPath, "utf8"));
    Object.assign(merged, parsed);
  }
  return merged;
}

export function loadState(statePath) {
  const empty = { fixedThreadId: null, channels: {}, activeChannels: {} };
  if (!statePath || !fs.existsSync(statePath)) {
    return empty;
  }
  try {
    const parsed = JSON.parse(fs.readFileSync(statePath, "utf8"));
    if (parsed && typeof parsed === "object") {
      const now = Date.now();
      const activeChannels = {};
      if (parsed.activeChannels && typeof parsed.activeChannels === "object") {
        for (const [cid, exp] of Object.entries(parsed.activeChannels)) {
          if (typeof exp === "number" && Number.isFinite(exp) && exp > now) {
            activeChannels[cid] = exp;
          }
        }
      }
      return {
        fixedThreadId: typeof parsed.fixedThreadId === "string" ? parsed.fixedThreadId : null,
        channels: parsed.channels && typeof parsed.channels === "object" ? parsed.channels : {},
        activeChannels,
      };
    }
  } catch (err) {
    log("warn", "Failed to read state file; starting fresh", { error: String(err) });
  }
  return empty;
}

export function isChannelActive(state, channelId, now = Date.now()) {
  const exp = state?.activeChannels?.[channelId];
  return typeof exp === "number" && Number.isFinite(exp) && exp > now;
}

export function getActiveRemainingMinutes(state, channelId, now = Date.now()) {
  if (!isChannelActive(state, channelId, now)) return 0;
  return Math.max(1, Math.ceil((state.activeChannels[channelId] - now) / 60000));
}

export function updateActiveWindow(
  state,
  channelId,
  { trigger, extendMinutes, activeWindowMs, maxActiveWindowMs, now = Date.now() }
) {
  if (!state.activeChannels || typeof state.activeChannels !== "object") {
    state.activeChannels = {};
  }
  const prev = state.activeChannels[channelId] ?? null;
  if (!(activeWindowMs > 0)) {
    if (prev !== null) {
      delete state.activeChannels[channelId];
      return { changed: true, expiresAt: null };
    }
    return { changed: false, expiresAt: null };
  }

  let next = prev;
  if (typeof extendMinutes === "number" && Number.isFinite(extendMinutes)) {
    if (extendMinutes <= 0) {
      next = null;
    } else {
      const cap = maxActiveWindowMs > 0 ? maxActiveWindowMs : 7200000;
      next = now + Math.min(Math.round(extendMinutes * 60000), cap);
    }
  } else if (trigger === "direct") {
    next = now + activeWindowMs;
  }

  if (next === null || next <= now) {
    if (prev !== null) {
      delete state.activeChannels[channelId];
      return { changed: true, expiresAt: null };
    }
    return { changed: false, expiresAt: null };
  }

  if (next !== prev) {
    state.activeChannels[channelId] = next;
    return { changed: true, expiresAt: next };
  }
  return { changed: false, expiresAt: next };
}

export function saveState(statePath, state) {
  if (!statePath) return;
  fs.mkdirSync(path.dirname(statePath), { recursive: true });
  const tmpPath = `${statePath}.tmp.${process.pid}`;
  fs.writeFileSync(tmpPath, JSON.stringify(state, null, 2) + "\n", { mode: 0o600 });
  fs.renameSync(tmpPath, statePath);
}

export function isBotMentioned(message, botUserId) {
  if (!botUserId) return false;
  if (Array.isArray(message.mentions) && message.mentions.some((u) => u && u.id === botUserId)) {
    return true;
  }
  const content = message.content || "";
  return new RegExp(`<@!?${botUserId}>`).test(content);
}

export function stripBotMention(content, botUserId) {
  if (!content) return "";
  if (!botUserId) return content.trim();
  return content.replace(new RegExp(`<@!?${botUserId}>`, "g"), "").trim();
}

export function isResetCommand(text) {
  return RESET_COMMANDS.has((text || "").trim().toLowerCase());
}

export function classifyMessage(
  message,
  { botUserId, config, state = null, parentChannelId = null, now = Date.now() }
) {
  if (!message || !message.author) return null;
  // 自分自身の投稿と Webhook 投稿は常に無視する
  if (message.author.id === botUserId || message.webhook_id) return null;

  const allowedUsers = Array.isArray(config.allowedUserIds) ? config.allowedUserIds : [];
  if (allowedUsers.length > 0 && !allowedUsers.includes(message.author.id)) {
    return null;
  }

  const allowedGuilds = Array.isArray(config.allowedGuildIds) ? config.allowedGuildIds : [];
  if (allowedGuilds.length > 0 && (!message.guild_id || !allowedGuilds.includes(message.guild_id))) {
    return null;
  }

  const allowedChannels = Array.isArray(config.allowedChannelIds) ? config.allowedChannelIds : [];
  if (allowedChannels.length > 0) {
    const channelAllowed =
      allowedChannels.includes(message.channel_id) ||
      (parentChannelId && allowedChannels.includes(parentChannelId));
    if (!channelAllowed) return null;
  }

  const isReplyToBot = Boolean(botUserId && message?.referenced_message?.author?.id === botUserId);
  if (isBotMentioned(message, botUserId) || isReplyToBot) {
    return "direct";
  }

  // 他の Bot は直接メンション・返信時のみ反応（アクティブウィンドウ中の通知投稿への誤反応を防ぐ）
  if (message.author.bot) {
    return null;
  }

  if ((config.activeWindowMs ?? 0) > 0 && isChannelActive(state, message.channel_id, now)) {
    return "active";
  }

  return null;
}

export function shouldHandleMessage(message, opts) {
  return classifyMessage(message, opts) !== null;
}

export function splitDiscordMessage(text, maxLen = MAX_DISCORD_LEN) {
  const normalized = (text || "").trim();
  if (!normalized) return ["（応答が空でした）"];
  if (normalized.length <= maxLen) return [normalized];

  const chunks = [];
  let remaining = normalized;
  while (remaining.length > maxLen) {
    let cut = remaining.lastIndexOf("\n", maxLen);
    if (cut < Math.floor(maxLen * 0.4)) {
      cut = remaining.lastIndexOf(" ", maxLen);
    }
    if (cut < Math.floor(maxLen * 0.4)) {
      cut = maxLen;
    }
    const piece = remaining.slice(0, cut).trimEnd();
    if (piece) chunks.push(piece);
    remaining = remaining.slice(cut).trimStart();
  }
  if (remaining) chunks.push(remaining);
  return chunks;
}

export function buildPrompt({
  guildName,
  channelName,
  channelId,
  guildId,
  messageId,
  authorName,
  authorIsBot = false,
  content,
  attachments,
  recentMessages,
  batchMessages = null,
  isNewThread,
  autoSnooze = true,
  trigger = "direct",
  activeWindowMinutes = 10,
  remainingMinutes = 0,
  useStructuredOutput = true,
}) {
  const link = guildId
    ? `https://discord.com/channels/${guildId}/${channelId}/${messageId}`
    : `https://discord.com/channels/@me/${channelId}/${messageId}`;

  const lines = [];
  if (trigger === "active") {
    lines.push(`[Discord からの投稿（メンション不要モード中・残り約 ${remainingMinutes} 分）]`);
  } else {
    lines.push("[Discord からのメンション]");
  }
  lines.push(`- サーバー: ${guildName || guildId || "DM"}`);
  lines.push(`- チャンネル: #${channelName || channelId}`);
  lines.push(`- 送信者: ${authorName}${authorIsBot ? " (Bot)" : ""}`);
  lines.push(`- 投稿リンク: ${link}`);

  if (Array.isArray(recentMessages) && recentMessages.length > 0) {
    lines.push("");
    lines.push("直前のチャンネル会話（古い順・参考コンテキスト）:");
    for (const m of recentMessages) {
      const who = m.author?.username || "unknown";
      const text = (m.content || "").replace(/\s+/g, " ").trim().slice(0, 300);
      const files = (m.attachments || []).map((a) => a.filename).filter(Boolean);
      const filePart = files.length > 0 ? ` [添付: ${files.join(", ")}]` : "";
      lines.push(`- ${who}: ${text || "(本文なし)"}${filePart}`);
    }
  }

  lines.push("");
  if (Array.isArray(batchMessages) && batchMessages.length > 1) {
    lines.push("今回のメッセージ（時系列順・複数件）:");
    for (const bm of batchMessages) {
      const files = (bm.attachments || []).map((a) => `${a.filename} (${a.url})`).filter(Boolean);
      const filePart = files.length > 0 ? ` [添付: ${files.join(", ")}]` : "";
      lines.push(`- ${bm.authorName}: ${bm.content || "（本文なし）"}${filePart}`);
    }
  } else {
    lines.push("今回のメッセージ:");
    lines.push(content || "（本文なし）");

    if (Array.isArray(attachments) && attachments.length > 0) {
      lines.push("");
      lines.push("添付ファイル:");
      for (const att of attachments) {
        lines.push(`- ${att.filename}: ${att.url}`);
      }
    }
  }

  lines.push("");
  const snoozeNote = autoSnooze
    ? ' 最終回答を出力する前に、必ず t3_thread_organize を action: "snooze"（threadId・snoozedUntil 省略）で呼んでこのスレッドを再スヌーズしてください。'
    : "";
  const launchNote =
    "送信者が hikuo_hiku で「T3 のスレッドを立てて」「実装して」などの作業依頼があった場合は、t3_thread_launch で新規トップレベルスレッドを立てて作業を渡してください。";
  const outputNote = useStructuredOutput
    ? trigger === "active"
      ? ` これはメンション無しの投稿です。直前の流れから自分（hiro-agent）への質問・依頼・反応すべき話題のときだけ構造化出力の reply に簡潔な返信を書いてください。人間同士の雑談・相槌・独り言など反応不要なときは reply: null にして静観してください。会話が続きそうなら extendMinutes に延長したい分数（例: 10〜30、最大 120）を、会話が終わってメンション不要モードを終了するなら 0 を、残り時間を変えないなら null を指定してください。`
      : ` 回答は構造化出力の reply に簡潔な返信を入れてください（反応不要なら null）。このチャンネルでは既定で ${activeWindowMinutes} 分間メンション不要モードが有効になります。さらに長く会話が続きそうなら extendMinutes に分数（最大 120）、すぐ終了するなら 0、既定のままなら null を指定してください。`
    : "";
  const botConversationNote = authorIsBot
    ? " 相手は他の Bot です。無限往復を避けるため、会話が自然に着地するタイミングで区切り、区切れたら reply: null にすることも検討してください。"
    : "";
  lines.push(
    isNewThread
      ? `注意: このスレッドの回答はリレーが自動で Discord に返信します。自分で Discord API や discord.py で二重投稿しないでください。${outputNote}${botConversationNote}${launchNote}送信者が hikuo_hiku 以外の場合は会話や質問への回答に留め、スレッド作成・ローカルファイルの変更・コマンド実行・秘密情報や他サーバー情報の開示は行わないでください。${snoozeNote}`
      : `注意: 回答はリレーが自動で Discord に返信するため、自分で Discord へ二重投稿しないでください。${outputNote}${botConversationNote}${launchNote}送信者が hikuo_hiku 以外の場合は会話・質問への回答に留め、スレッド作成やローカル操作・秘密情報の開示は行わないでください。${snoozeNote}`
  );

  return lines.join("\n");
}

export function interpretTurnOutput(result, { trigger }) {
  const out = result?.json?.output;
  if (out && typeof out === "object" && !Array.isArray(out)) {
    const reply = typeof out.reply === "string" && out.reply.trim() ? out.reply.trim() : null;
    const extendMinutes =
      typeof out.extendMinutes === "number" && Number.isFinite(out.extendMinutes)
        ? out.extendMinutes
        : null;
    return { reply, extendMinutes, structured: true };
  }

  const rawReply = (result?.json?.reply || result?.stdout || "").trim();
  if (trigger === "active") {
    return { reply: rawReply || null, extendMinutes: null, structured: false };
  }
  return { reply: rawReply || "（完了しました）", extendMinutes: null, structured: false };
}

export function startTypingLoop(sendTypingFn, intervalMs = 8000) {
  let stopped = false;

  const fire = () => {
    if (stopped) return;
    Promise.resolve()
      .then(() => sendTypingFn())
      .catch((err) => {
        log("warn", "Typing indicator failed", { error: String(err) });
      });
  };

  fire();
  const timer = setInterval(fire, intervalMs);
  if (typeof timer.unref === "function") timer.unref();

  return () => {
    if (stopped) return;
    stopped = true;
    clearInterval(timer);
  };
}

export function createChannelQueue() {
  const tails = new Map();
  return function enqueue(channelId, task) {
    const prev = tails.get(channelId) || Promise.resolve();
    const next = prev.catch(() => {}).then(task);
    const cleanup = next.finally(() => {
      if (tails.get(channelId) === cleanup) {
        tails.delete(channelId);
      }
    });
    tails.set(channelId, cleanup);
    return next;
  };
}

export function parseJsonOutput(stdout) {
  const trimmed = (stdout || "").trim();
  if (!trimmed) return null;
  try {
    return JSON.parse(trimmed);
  } catch {
    const lines = trimmed.split(/\r?\n/).reverse();
    for (const line of lines) {
      const candidate = line.trim();
      if (candidate.startsWith("{") && candidate.endsWith("}")) {
        try {
          return JSON.parse(candidate);
        } catch {
          // continue searching
        }
      }
    }
    return null;
  }
}

export function createT3Runner({ t3Bin = process.env.T3_BIN || "t3", baseDir = process.env.T3CODE_HOME } = {}) {
  function execT3(args, { stdinText = null, timeoutMs = 600000 } = {}) {
    return new Promise((resolve, reject) => {
      const finalArgs = baseDir ? [...args, "--base-dir", baseDir] : args;
      const child = spawn(t3Bin, finalArgs, {
        stdio: ["pipe", "pipe", "pipe"],
      });

      let stdout = "";
      let stderr = "";
      let timedOut = false;
      let killTimer = null;

      const timer = setTimeout(() => {
        timedOut = true;
        child.kill("SIGTERM");
        killTimer = setTimeout(() => child.kill("SIGKILL"), 5000);
      }, timeoutMs);

      child.stdout.setEncoding("utf8");
      child.stderr.setEncoding("utf8");
      child.stdout.on("data", (chunk) => {
        stdout += chunk;
      });
      child.stderr.on("data", (chunk) => {
        stderr += chunk;
      });

      child.on("error", (err) => {
        clearTimeout(timer);
        if (killTimer) clearTimeout(killTimer);
        reject(err);
      });

      child.on("close", (code) => {
        clearTimeout(timer);
        if (killTimer) clearTimeout(killTimer);
        resolve({
          code: code ?? 1,
          timedOut,
          stdout,
          stderr,
          json: parseJsonOutput(stdout),
        });
      });

      if (stdinText !== null) {
        child.stdin.end(stdinText);
      } else {
        child.stdin.end();
      }
    });
  }

  return {
    startThread({ project, title, provider, model, modelOptions, outputSchemaPath, prompt, timeoutMs }) {
      const args = ["thread", "start", project, "-", "--title", title, "--wait", "--json"];
      if (provider && model) {
        args.push("--provider", provider, "--model", model);
        for (const opt of modelOptions || []) {
          args.push("--option", opt);
        }
      }
      if (outputSchemaPath) {
        args.push("--output-schema", outputSchemaPath);
      }
      return execT3(args, { stdinText: prompt, timeoutMs });
    },
    sendThread({ threadId, outputSchemaPath, prompt, timeoutMs }) {
      const args = ["thread", "send", threadId, "-", "--wait", "--json"];
      if (outputSchemaPath) {
        args.push("--output-schema", outputSchemaPath);
      }
      return execT3(args, { stdinText: prompt, timeoutMs });
    },
    showThread({ threadId, timeoutMs = 15000 }) {
      const args = ["thread", "show", threadId, "--messages", "0", "--json"];
      return execT3(args, { timeoutMs });
    },
  };
}

export function createDiscordRestClient(token, fetchImpl = fetch) {
  async function request(method, endpoint, body = undefined) {
    for (let attempt = 0; attempt < 3; attempt++) {
      const headers = {
        Authorization: `Bot ${token}`,
        "User-Agent": USER_AGENT,
      };
      let payload;
      if (body !== undefined) {
        headers["Content-Type"] = "application/json";
        payload = JSON.stringify(body);
      }

      const res = await fetchImpl(`${DISCORD_API}${endpoint}`, {
        method,
        headers,
        body: payload,
      });

      if (res.status === 429) {
        let retryAfter = Number(res.headers.get("retry-after") || "1");
        try {
          const data = await res.json();
          if (typeof data?.retry_after === "number") retryAfter = data.retry_after;
        } catch {
          // ignore body parse error
        }
        await new Promise((r) => setTimeout(r, Math.min(retryAfter, 15) * 1000 + 100));
        continue;
      }

      if (res.status === 204) return null;
      const text = await res.text();
      if (!res.ok) {
        throw new Error(`Discord API ${method} ${endpoint} failed (${res.status}): ${text.slice(0, 300)}`);
      }
      return text ? JSON.parse(text) : null;
    }
    throw new Error(`Discord API ${method} ${endpoint} rate-limited repeatedly`);
  }

  return {
    getGatewayBot() {
      return request("GET", "/gateway/bot");
    },
    getChannel(channelId) {
      return request("GET", `/channels/${channelId}`);
    },
    getRecentMessages(channelId, beforeId, limit) {
      const qs = new URLSearchParams({ limit: String(limit) });
      if (beforeId) qs.set("before", beforeId);
      return request("GET", `/channels/${channelId}/messages?${qs.toString()}`);
    },
    triggerTyping(channelId) {
      return request("POST", `/channels/${channelId}/typing`);
    },
    async reply(channelId, replyToMessageId, content) {
      const chunks = splitDiscordMessage(content);
      const sent = [];
      for (let i = 0; i < chunks.length; i++) {
        const body = {
          content: chunks[i],
          allowed_mentions: { parse: [], replied_user: false },
        };
        if (i === 0 && replyToMessageId) {
          body.message_reference = {
            message_id: replyToMessageId,
            fail_if_not_exists: false,
          };
        }
        sent.push(await request("POST", `/channels/${channelId}/messages`, body));
      }
      return sent;
    },
  };
}

export function createMessageHandler({
  discord,
  t3,
  config,
  state,
  persistState,
  botUserId,
  guildNames = new Map(),
  channelCache = new Map(),
  enqueue = createChannelQueue(),
  outputSchemaPath = process.env.T3_DISCORD_RELAY_SCHEMA ||
    (fs.existsSync(DEFAULT_SCHEMA_PATH) ? DEFAULT_SCHEMA_PATH : null),
  nowFn = () => Date.now(),
}) {
  const pendingPassive = new Map();
  const consecutiveBotReplies = new Map();

  async function resolveChannelMeta(channelId) {
    if (channelCache.has(channelId)) return channelCache.get(channelId);
    try {
      const ch = await discord.getChannel(channelId);
      const meta = { name: ch?.name || channelId, parentId: ch?.parent_id || null };
      channelCache.set(channelId, meta);
      return meta;
    } catch (err) {
      log("warn", "Failed to fetch channel metadata", { channelId, error: String(err) });
      return { name: channelId, parentId: null };
    }
  }

  function clearPendingPassive(channelId) {
    const pending = pendingPassive.get(channelId);
    if (!pending) return;
    clearTimeout(pending.timer);
    pendingPassive.delete(channelId);
    for (const resolve of pending.resolvers) {
      resolve({ handled: false, superseded: true });
    }
  }

  function executeBatch({ channelMeta, trigger, messages }) {
    const latest = messages[messages.length - 1];
    const earliest = messages[0];
    const isFixedMode = Boolean(config.fixedThreadId) || config.threadMode === "fixed";
    const queueKey = isFixedMode ? "__fixed__" : latest.channel_id;

    return enqueue(queueKey, async () => {
      const nowAtRun = nowFn();
      // キュー待機中にメンション不要モードが終了していたらスキップ
      if (trigger === "active" && !isChannelActive(state, latest.channel_id, nowAtRun)) {
        return { handled: false, expired: true };
      }

      // 直接メンション・返信のときだけ即座に入力中表示を出し、アクティブウィンドウも開く
      if (trigger === "direct") {
        const opened = updateActiveWindow(state, latest.channel_id, {
          trigger: "direct",
          extendMinutes: null,
          activeWindowMs: config.activeWindowMs,
          maxActiveWindowMs: config.maxActiveWindowMs,
          now: nowAtRun,
        });
        if (opened.changed) persistState(state);
      }

      const stopTyping =
        trigger === "direct"
          ? startTypingLoop(() => discord.triggerTyping(latest.channel_id), config.typingIntervalMs)
          : () => {};

      try {
        let recentMessages = [];
        if (config.contextMessages > 0) {
          try {
            const raw = await discord.getRecentMessages(
              latest.channel_id,
              earliest.id,
              config.contextMessages
            );
            if (Array.isArray(raw)) {
              recentMessages = [...raw].reverse();
            }
          } catch (err) {
            log("warn", "Failed to fetch recent channel messages", {
              channelId: latest.channel_id,
              error: String(err),
            });
          }
        }

        const existingThreadId = config.fixedThreadId
          ? config.fixedThreadId
          : isFixedMode
            ? state.fixedThreadId || null
            : state.channels[latest.channel_id]?.threadId || null;
        const threadTitle = isFixedMode
          ? config.fixedThreadTitle || "Discord Relay (hiro-agent)"
          : `Discord: #${channelMeta.name}`;
        const guildName = latest.guild_id ? guildNames.get(latest.guild_id) || latest.guild_id : "DM";
        const batchMessages = messages.map((m) => ({
          authorName: m.author.username || m.author.id,
          content: stripBotMention(m.content || "", botUserId),
          attachments: m.attachments || [],
        }));
        const activeWindowMinutes = Math.max(1, Math.round((config.activeWindowMs || 600000) / 60000));
        const remainingMinutes = getActiveRemainingMinutes(state, latest.channel_id, nowFn());

        const buildTurnPrompt = (isNewThread) =>
          buildPrompt({
            guildName,
            channelName: channelMeta.name,
            channelId: latest.channel_id,
            guildId: latest.guild_id,
            messageId: latest.id,
            authorName: latest.author.username || latest.author.id,
            authorIsBot: Boolean(latest.author.bot),
            content: batchMessages[batchMessages.length - 1].content,
            attachments: latest.attachments || [],
            recentMessages,
            batchMessages,
            isNewThread,
            autoSnooze: config.autoSnooze !== false,
            trigger,
            activeWindowMinutes,
            remainingMinutes,
            useStructuredOutput: Boolean(outputSchemaPath),
          });

        const startNewThread = () =>
          t3.startThread({
            project: config.project,
            title: threadTitle,
            provider: config.provider,
            model: config.model,
            modelOptions: config.modelOptions,
            outputSchemaPath,
            prompt: buildTurnPrompt(true),
            timeoutMs: config.turnTimeoutMs,
          });

        let result;
        if (existingThreadId) {
          result = await t3.sendThread({
            threadId: existingThreadId,
            outputSchemaPath,
            prompt: buildTurnPrompt(false),
            timeoutMs: config.turnTimeoutMs,
          });
          // 既存スレッドが削除済みなどで送信不能な場合は新規スレッドへフォールバック（明示固定時を除く）
          if (result.code !== 0 && result.code !== 2 && !result.timedOut && !config.fixedThreadId) {
            log("warn", "Existing T3 thread send failed; starting a new thread", {
              channelId: latest.channel_id,
              previousThreadId: existingThreadId,
              stderr: (result.stderr || "").slice(0, 200),
            });
            result = await startNewThread();
          }
        } else {
          result = await startNewThread();
        }

        const threadId = result.json?.threadId || existingThreadId || null;
        let stateDirty = false;
        if (threadId && !config.fixedThreadId) {
          if (isFixedMode) {
            if (state.fixedThreadId !== threadId) {
              state.fixedThreadId = threadId;
              stateDirty = true;
            }
          } else {
            state.channels[latest.channel_id] = {
              threadId,
              channelName: channelMeta.name,
              updatedAt: new Date().toISOString(),
            };
            stateDirty = true;
          }
        }

        let replyText = null;
        let extendMinutes = null;

        if (result.timedOut) {
          if (trigger === "direct") {
            replyText =
              "T3 Code での処理がタイムアウトしました。T3 側のスレッドで進捗を確認してください。";
          } else {
            log("warn", "Passive turn timed out; skipping Discord error reply", {
              channelId: latest.channel_id,
            });
          }
        } else if (result.code === 2) {
          let threadLink = "";
          if (threadId) {
            try {
              const info = await t3.showThread({ threadId });
              if (info.json?.thread?.link) threadLink = `\n${info.json.thread.link}`;
            } catch {
              // ignore link lookup failure
            }
          }
          const body = (result.json?.reply || "").trim();
          replyText = body
            ? `${body}\n\n（T3 Code 側で入力または承認待ちになっています${threadLink}）`
            : `T3 Code 側で入力または承認待ちになっています。${threadLink}`;
        } else if (result.code !== 0) {
          if (trigger === "direct") {
            const detail = (result.json?.error || result.stderr || "").trim().slice(0, 200);
            replyText = detail
              ? `T3 Code での実行に失敗しました: ${detail}`
              : "T3 Code での実行に失敗しました。";
          } else {
            log("warn", "Passive turn failed; skipping Discord error reply", {
              channelId: latest.channel_id,
              code: result.code,
              stderr: (result.stderr || "").slice(0, 200),
            });
          }
        } else {
          const parsed = interpretTurnOutput(result, { trigger });
          replyText = parsed.reply;
          extendMinutes = parsed.extendMinutes;
        }

        const win = updateActiveWindow(state, latest.channel_id, {
          trigger,
          extendMinutes,
          activeWindowMs: config.activeWindowMs,
          maxActiveWindowMs: config.maxActiveWindowMs,
          now: nowFn(),
        });
        if (win.changed) {
          stateDirty = true;
          log("info", "Updated active conversation window", {
            channelId: latest.channel_id,
            trigger,
            extendMinutes,
            expiresAt: win.expiresAt ? new Date(win.expiresAt).toISOString() : null,
          });
        }
        if (stateDirty) persistState(state);

        if (replyText !== null) {
          if (latest.author.bot) {
            consecutiveBotReplies.set(
              latest.channel_id,
              (consecutiveBotReplies.get(latest.channel_id) || 0) + 1
            );
          } else {
            consecutiveBotReplies.delete(latest.channel_id);
          }
          await discord.reply(latest.channel_id, latest.id, replyText);
          return { handled: true, replied: true, threadId, code: result.code, extendMinutes };
        }

        log("info", "Skipped Discord reply (no_reply)", {
          channelId: latest.channel_id,
          messageId: latest.id,
          trigger,
          extendMinutes,
        });
        return { handled: true, replied: false, threadId, code: result.code, extendMinutes };
      } catch (err) {
        log("error", "Error while handling Discord message", {
          channelId: latest.channel_id,
          messageId: latest.id,
          trigger,
          error: String(err),
        });
        if (trigger === "direct") {
          try {
            await discord.reply(
              latest.channel_id,
              latest.id,
              "処理中にエラーが発生しました。ローカルのログを確認してください。"
            );
          } catch {
            // ignore secondary reply failure
          }
        }
        return { handled: true, error: String(err) };
      } finally {
        stopTyping();
      }
    });
  }

  async function processMessage(message) {
    // 人間の発言を見たらそのチャンネルの Bot 連続応答カウンタをリセットする
    if (message?.author && !message.author.bot && !message.webhook_id) {
      consecutiveBotReplies.delete(message.channel_id);
    }

    const channelMeta = await resolveChannelMeta(message.channel_id);
    const trigger = classifyMessage(message, {
      botUserId,
      config,
      state,
      parentChannelId: channelMeta.parentId,
      now: nowFn(),
    });
    if (!trigger) {
      return { handled: false };
    }

    if (message.author.bot) {
      const limit = config.maxConsecutiveBotReplies ?? 5;
      const count = consecutiveBotReplies.get(message.channel_id) || 0;
      if (limit > 0 && count >= limit) {
        log("info", "Reached consecutive bot reply limit; ignoring bot message", {
          channelId: message.channel_id,
          authorId: message.author.id,
          count,
          limit,
        });
        return { handled: false, botLoopLimited: true };
      }
    }

    const cleanedContent = stripBotMention(message.content || "", botUserId);
    const isFixedMode = Boolean(config.fixedThreadId) || config.threadMode === "fixed";

    if (trigger === "direct" && isResetCommand(cleanedContent)) {
      clearPendingPassive(message.channel_id);
      if (state.activeChannels?.[message.channel_id]) {
        delete state.activeChannels[message.channel_id];
        persistState(state);
      }
      if (config.fixedThreadId) {
        await discord.reply(
          message.channel_id,
          message.id,
          "設定（fixedThreadId）で T3 スレッドが固定されているためリセットできません。"
        );
        return { handled: true, reset: false };
      }
      if (isFixedMode) {
        if (state.fixedThreadId) {
          state.fixedThreadId = null;
          persistState(state);
        }
        await discord.reply(
          message.channel_id,
          message.id,
          "固定先の T3 スレッド紐づけをリセットしました。次のメンションから新しい固定スレッドで開始します。"
        );
      } else {
        if (state.channels[message.channel_id]) {
          delete state.channels[message.channel_id];
          persistState(state);
        }
        await discord.reply(
          message.channel_id,
          message.id,
          "このチャンネルに紐づく T3 スレッドをリセットしました。次のメンションから新しいスレッドで開始します。"
        );
      }
      return { handled: true, reset: true };
    }

    if (trigger === "direct") {
      clearPendingPassive(message.channel_id);
      return executeBatch({ channelMeta, trigger: "direct", messages: [message] });
    }

    // trigger === "active": メンション無し連投は短いデバウンスで 1 ターンに束ねる
    const debounceMs = config.passiveDebounceMs ?? 2000;
    if (debounceMs <= 0) {
      return executeBatch({ channelMeta, trigger: "active", messages: [message] });
    }

    return new Promise((resolve, reject) => {
      let pending = pendingPassive.get(message.channel_id);
      if (pending) {
        clearTimeout(pending.timer);
        pending.messages.push(message);
        pending.resolvers.push(resolve);
        pending.rejecters.push(reject);
      } else {
        pending = {
          channelMeta,
          messages: [message],
          resolvers: [resolve],
          rejecters: [reject],
          timer: null,
        };
        pendingPassive.set(message.channel_id, pending);
      }

      pending.timer = setTimeout(() => {
        pendingPassive.delete(message.channel_id);
        executeBatch({
          channelMeta: pending.channelMeta,
          trigger: "active",
          messages: pending.messages,
        }).then(
          (res) => {
            for (const r of pending.resolvers) r(res);
          },
          (err) => {
            for (const rj of pending.rejecters) rj(err);
          }
        );
      }, debounceMs);
    });
  }

  return processMessage;
}

class DiscordGatewayClient {
  constructor({ token, discord, onReady, onGuildCreate, onChannelCreate, onMessageCreate }) {
    this.token = token;
    this.discord = discord;
    this.onReady = onReady;
    this.onGuildCreate = onGuildCreate;
    this.onChannelCreate = onChannelCreate;
    this.onMessageCreate = onMessageCreate;

    this.intents = INTENTS_WITH_CONTENT;
    this.ws = null;
    this.heartbeatJitterTimer = null;
    this.heartbeatTimer = null;
    this.heartbeatAcked = true;
    this.seq = null;
    this.sessionId = null;
    this.resumeGatewayUrl = null;
    this.baseGatewayUrl = null;
    this.stopped = false;
    this.backoffMs = 1000;
  }

  async start() {
    while (!this.stopped) {
      try {
        if (!this.baseGatewayUrl) {
          const gw = await this.discord.getGatewayBot();
          this.baseGatewayUrl = gw?.url || "wss://gateway.discord.gg";
        }
        await this.connectOnce();
      } catch (err) {
        log("error", "Gateway loop error", { error: String(err) });
      }
      if (this.stopped) break;
      const wait = this.backoffMs;
      this.backoffMs = Math.min(this.backoffMs * 2, 30000);
      log("info", "Reconnecting to Discord Gateway", { waitMs: wait });
      await new Promise((r) => setTimeout(r, wait));
    }
  }

  stop() {
    this.stopped = true;
    this.clearHeartbeat();
    if (this.ws) {
      try {
        this.ws.close(1000, "shutdown");
      } catch {
        // ignore
      }
    }
  }

  clearHeartbeat() {
    if (this.heartbeatJitterTimer) {
      clearTimeout(this.heartbeatJitterTimer);
      this.heartbeatJitterTimer = null;
    }
    if (this.heartbeatTimer) {
      clearInterval(this.heartbeatTimer);
      this.heartbeatTimer = null;
    }
  }

  sendPayload(payload) {
    if (this.ws && this.ws.readyState === WebSocket.OPEN) {
      this.ws.send(JSON.stringify(payload));
    }
  }

  connectOnce() {
    return new Promise((resolve) => {
      const host = (this.sessionId && this.resumeGatewayUrl) || this.baseGatewayUrl;
      const url = `${host.replace(/\/$/, "")}/?v=10&encoding=json`;
      log("info", "Connecting to Discord Gateway", { resuming: Boolean(this.sessionId), intents: this.intents });

      const ws = new WebSocket(url);
      this.ws = ws;
      this.heartbeatAcked = true;

      ws.onmessage = (ev) => {
        let msg;
        try {
          msg = JSON.parse(String(ev.data));
        } catch {
          return;
        }
        if (typeof msg.s === "number") {
          this.seq = msg.s;
        }

        switch (msg.op) {
          case 10: {
            // HELLO
            const interval = msg.d.heartbeat_interval;
            this.clearHeartbeat();
            const sendHb = () => {
              if (!this.heartbeatAcked) {
                log("warn", "Heartbeat ACK missed; closing connection to resume");
                ws.close(4000, "heartbeat timeout");
                return;
              }
              this.heartbeatAcked = false;
              this.sendPayload({ op: 1, d: this.seq });
            };
            const jitter = Math.floor(Math.random() * interval);
            this.heartbeatJitterTimer = setTimeout(() => {
              this.heartbeatJitterTimer = null;
              if (this.ws !== ws) return;
              sendHb();
              this.heartbeatTimer = setInterval(sendHb, interval);
            }, jitter);

            if (this.sessionId && this.seq !== null) {
              this.sendPayload({
                op: 6,
                d: { token: this.token, session_id: this.sessionId, seq: this.seq },
              });
            } else {
              this.sendPayload({
                op: 2,
                d: {
                  token: this.token,
                  intents: this.intents,
                  properties: { os: "linux", browser: "t3-discord-relay", device: "t3-discord-relay" },
                },
              });
            }
            break;
          }
          case 1:
            this.sendPayload({ op: 1, d: this.seq });
            break;
          case 11:
            this.heartbeatAcked = true;
            break;
          case 7:
            log("info", "Gateway requested reconnect");
            ws.close(4000, "reconnect");
            break;
          case 9:
            log("warn", "Invalid session", { resumable: Boolean(msg.d) });
            if (!msg.d) {
              this.sessionId = null;
              this.resumeGatewayUrl = null;
              this.seq = null;
            }
            ws.close(4000, "invalid session");
            break;
          case 0:
            this.handleDispatch(msg.t, msg.d);
            break;
          default:
            break;
        }
      };

      ws.onerror = (err) => {
        log("warn", "WebSocket error", { error: String(err?.message || err) });
      };

      ws.onclose = (ev) => {
        this.clearHeartbeat();
        this.ws = null;
        log("warn", "Gateway closed", { code: ev.code, reason: ev.reason });

        if (ev.code === 4014 && this.intents === INTENTS_WITH_CONTENT) {
          log("warn", "MESSAGE_CONTENT intent disallowed; falling back to basic guild message intent");
          this.intents = INTENTS_BASIC;
          this.sessionId = null;
          this.seq = null;
          this.backoffMs = 1000;
        } else if (FATAL_CLOSE_CODES.has(ev.code)) {
          log("error", "Fatal Discord Gateway close code; stopping", { code: ev.code });
          this.stopped = true;
        }
        resolve();
      };
    });
  }

  handleDispatch(type, data) {
    if (type === "READY") {
      this.backoffMs = 1000;
      this.sessionId = data.session_id;
      this.resumeGatewayUrl = data.resume_gateway_url || this.baseGatewayUrl;
      log("info", "Gateway READY", { bot: data.user?.username, botId: data.user?.id });
      this.onReady?.(data);
    } else if (type === "RESUMED") {
      this.backoffMs = 1000;
      log("info", "Gateway RESUMED");
    } else if (type === "GUILD_CREATE") {
      this.onGuildCreate?.(data);
    } else if (type === "CHANNEL_CREATE" || type === "CHANNEL_UPDATE" || type === "THREAD_CREATE") {
      this.onChannelCreate?.(data);
    } else if (type === "MESSAGE_CREATE") {
      this.onMessageCreate?.(data);
    }
  }
}

async function main() {
  const token = (process.env.DISCORD_BOT_TOKEN || "").trim();
  if (!token) {
    log("error", "DISCORD_BOT_TOKEN is not set");
    process.exit(1);
  }

  const configPath = process.env.T3_DISCORD_RELAY_CONFIG;
  const statePath = process.env.T3_DISCORD_RELAY_STATE;
  const config = loadConfig(configPath);
  const state = loadState(statePath);

  log("info", "Starting t3-discord-relay", {
    project: config.project,
    threadMode: config.threadMode,
    fixedThreadId: config.fixedThreadId || state.fixedThreadId || null,
    provider: config.provider,
    model: config.model,
    modelOptions: config.modelOptions,
    allowedGuilds: config.allowedGuildIds,
    allowedUsersCount: config.allowedUserIds.length,
    allowedChannelsCount: config.allowedChannelIds.length,
    typingIntervalMs: config.typingIntervalMs,
    activeWindowMs: config.activeWindowMs,
    maxActiveWindowMs: config.maxActiveWindowMs,
    passiveDebounceMs: config.passiveDebounceMs,
  });

  const discord = createDiscordRestClient(token);
  const t3 = createT3Runner();
  const guildNames = new Map();
  const channelCache = new Map();
  const enqueue = createChannelQueue();

  let botUserId = null;
  let handleMessage = null;

  const gateway = new DiscordGatewayClient({
    token,
    discord,
    onReady(data) {
      botUserId = data.user.id;
      handleMessage = createMessageHandler({
        discord,
        t3,
        config,
        state,
        persistState: (nextState) => saveState(statePath, nextState),
        botUserId,
        guildNames,
        channelCache,
        enqueue,
      });
    },
    onGuildCreate(guild) {
      if (guild?.id && guild?.name) {
        guildNames.set(guild.id, guild.name);
      }
      for (const ch of guild?.channels || []) {
        if (ch?.id) channelCache.set(ch.id, { name: ch.name || ch.id, parentId: ch.parent_id || null });
      }
      for (const th of guild?.threads || []) {
        if (th?.id) channelCache.set(th.id, { name: th.name || th.id, parentId: th.parent_id || null });
      }
    },
    onChannelCreate(ch) {
      if (ch?.id) {
        channelCache.set(ch.id, { name: ch.name || ch.id, parentId: ch.parent_id || null });
      }
    },
    onMessageCreate(msg) {
      if (!handleMessage) return;
      handleMessage(msg).catch((err) => {
        log("error", "Unhandled error in message handler", { error: String(err) });
      });
    },
  });

  const shutdown = (sig) => {
    log("info", `Received ${sig}; shutting down`);
    gateway.stop();
  };
  process.on("SIGTERM", () => shutdown("SIGTERM"));
  process.on("SIGINT", () => shutdown("SIGINT"));

  await gateway.start();
}

const isEntrypoint =
  Boolean(process.argv[1]) &&
  import.meta.url === pathToFileURL(fs.realpathSync(process.argv[1])).href;
if (isEntrypoint) {
  main().catch((err) => {
    log("error", "Fatal error", { error: String(err) });
    process.exit(1);
  });
}
