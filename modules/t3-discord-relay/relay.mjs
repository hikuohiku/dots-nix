#!/usr/bin/env node
/**
 * Discord Gateway 常駐リレー。
 * 許可されたユーザーからの Bot メンションを受け取り、T3 Code のスレッドへ転送して
 * 応答を Discord へ返信する。処理中は Discord の入力中表示（typing indicator）を維持する。
 */
import { spawn } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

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
  const empty = { fixedThreadId: null, channels: {} };
  if (!statePath || !fs.existsSync(statePath)) {
    return empty;
  }
  try {
    const parsed = JSON.parse(fs.readFileSync(statePath, "utf8"));
    if (parsed && typeof parsed === "object") {
      return {
        fixedThreadId: typeof parsed.fixedThreadId === "string" ? parsed.fixedThreadId : null,
        channels: parsed.channels && typeof parsed.channels === "object" ? parsed.channels : {},
      };
    }
  } catch (err) {
    log("warn", "Failed to read state file; starting fresh", { error: String(err) });
  }
  return empty;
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

export function shouldHandleMessage(message, { botUserId, config, parentChannelId = null }) {
  if (!message || !message.author) return false;
  if (message.author.bot || message.author.id === botUserId) return false;
  const isReplyToBot = Boolean(botUserId && message?.referenced_message?.author?.id === botUserId);
  if (!isBotMentioned(message, botUserId) && !isReplyToBot) return false;

  const allowedUsers = Array.isArray(config.allowedUserIds) ? config.allowedUserIds : [];
  if (allowedUsers.length > 0 && !allowedUsers.includes(message.author.id)) {
    return false;
  }

  const allowedGuilds = Array.isArray(config.allowedGuildIds) ? config.allowedGuildIds : [];
  if (allowedGuilds.length > 0 && (!message.guild_id || !allowedGuilds.includes(message.guild_id))) {
    return false;
  }

  const allowedChannels = Array.isArray(config.allowedChannelIds) ? config.allowedChannelIds : [];
  if (allowedChannels.length > 0) {
    const channelAllowed =
      allowedChannels.includes(message.channel_id) ||
      (parentChannelId && allowedChannels.includes(parentChannelId));
    if (!channelAllowed) return false;
  }

  return true;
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
  content,
  attachments,
  recentMessages,
  isNewThread,
  autoSnooze = true,
}) {
  const link = guildId
    ? `https://discord.com/channels/${guildId}/${channelId}/${messageId}`
    : `https://discord.com/channels/@me/${channelId}/${messageId}`;

  const lines = [];
  lines.push("[Discord からのメンション]");
  lines.push(`- サーバー: ${guildName || guildId || "DM"}`);
  lines.push(`- チャンネル: #${channelName || channelId}`);
  lines.push(`- 送信者: ${authorName}`);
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
  lines.push("今回のメッセージ:");
  lines.push(content || "（本文なし）");

  if (Array.isArray(attachments) && attachments.length > 0) {
    lines.push("");
    lines.push("添付ファイル:");
    for (const att of attachments) {
      lines.push(`- ${att.filename}: ${att.url}`);
    }
  }

  lines.push("");
  const snoozeNote = autoSnooze
    ? ' 最終回答を出力する前に、必ず t3_thread_organize を action: "snooze"（threadId・snoozedUntil 省略）で呼んでこのスレッドを再スヌーズしてください。'
    : "";
  const launchNote =
    "送信者が hikuo_hiku で「T3 のスレッドを立てて」「実装して」などの作業依頼があった場合は、t3_thread_launch で新規トップレベルスレッドを立てて作業を渡してください。";
  lines.push(
    isNewThread
      ? `注意: このスレッドの最終回答テキストはリレーが自動で Discord に返信します。自分で Discord API や discord.py で二重投稿しないでください。Discord にそのまま返せる簡潔な文面で回答してください。${launchNote}送信者が hikuo_hiku 以外の場合は会話や質問への回答に留め、スレッド作成・ローカルファイルの変更・コマンド実行・秘密情報や他サーバー情報の開示は行わないでください。${snoozeNote}`
      : `注意: 最終回答テキストはリレーが自動で Discord に返信するため、自分で Discord へ二重投稿しないでください。${launchNote}送信者が hikuo_hiku 以外の場合は会話・質問への回答に留め、スレッド作成やローカル操作・秘密情報の開示は行わないでください。${snoozeNote}`
  );

  return lines.join("\n");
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
    startThread({ project, title, provider, model, modelOptions, prompt, timeoutMs }) {
      const args = ["thread", "start", project, "-", "--title", title, "--wait", "--json"];
      if (provider && model) {
        args.push("--provider", provider, "--model", model);
        for (const opt of modelOptions || []) {
          args.push("--option", opt);
        }
      }
      return execT3(args, { stdinText: prompt, timeoutMs });
    },
    sendThread({ threadId, prompt, timeoutMs }) {
      const args = ["thread", "send", threadId, "-", "--wait", "--json"];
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
}) {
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

  async function processMessage(message) {
    const channelMeta = await resolveChannelMeta(message.channel_id);
    if (!shouldHandleMessage(message, { botUserId, config, parentChannelId: channelMeta.parentId })) {
      return { handled: false };
    }

    const cleanedContent = stripBotMention(message.content || "", botUserId);
    const isFixedMode = Boolean(config.fixedThreadId) || config.threadMode === "fixed";

    if (isResetCommand(cleanedContent)) {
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

    const queueKey = isFixedMode ? "__fixed__" : message.channel_id;

    return enqueue(queueKey, async () => {
      const stopTyping = startTypingLoop(
        () => discord.triggerTyping(message.channel_id),
        config.typingIntervalMs
      );

      try {
        let recentMessages = [];
        if (config.contextMessages > 0) {
          try {
            const raw = await discord.getRecentMessages(
              message.channel_id,
              message.id,
              config.contextMessages
            );
            if (Array.isArray(raw)) {
              recentMessages = [...raw].reverse();
            }
          } catch (err) {
            log("warn", "Failed to fetch recent channel messages", {
              channelId: message.channel_id,
              error: String(err),
            });
          }
        }

        const existingThreadId = config.fixedThreadId
          ? config.fixedThreadId
          : isFixedMode
            ? state.fixedThreadId || null
            : state.channels[message.channel_id]?.threadId || null;
        const threadTitle = isFixedMode
          ? config.fixedThreadTitle || "Discord Relay (hiro-agent)"
          : `Discord: #${channelMeta.name}`;
        const guildName = message.guild_id ? guildNames.get(message.guild_id) || message.guild_id : "DM";
        const buildTurnPrompt = (isNewThread) =>
          buildPrompt({
            guildName,
            channelName: channelMeta.name,
            channelId: message.channel_id,
            guildId: message.guild_id,
            messageId: message.id,
            authorName: message.author.username || message.author.id,
            content: cleanedContent,
            attachments: message.attachments || [],
            recentMessages,
            isNewThread,
            autoSnooze: config.autoSnooze !== false,
          });

        const startNewThread = () =>
          t3.startThread({
            project: config.project,
            title: threadTitle,
            provider: config.provider,
            model: config.model,
            modelOptions: config.modelOptions,
            prompt: buildTurnPrompt(true),
            timeoutMs: config.turnTimeoutMs,
          });

        let result;
        if (existingThreadId) {
          result = await t3.sendThread({
            threadId: existingThreadId,
            prompt: buildTurnPrompt(false),
            timeoutMs: config.turnTimeoutMs,
          });
          // 既存スレッドが削除済みなどで送信不能な場合は新規スレッドへフォールバック（明示固定時を除く）
          if (result.code !== 0 && result.code !== 2 && !result.timedOut && !config.fixedThreadId) {
            log("warn", "Existing T3 thread send failed; starting a new thread", {
              channelId: message.channel_id,
              previousThreadId: existingThreadId,
              stderr: (result.stderr || "").slice(0, 200),
            });
            result = await startNewThread();
          }
        } else {
          result = await startNewThread();
        }

        const threadId = result.json?.threadId || existingThreadId || null;
        if (threadId && !config.fixedThreadId) {
          if (isFixedMode) {
            state.fixedThreadId = threadId;
          } else {
            state.channels[message.channel_id] = {
              threadId,
              channelName: channelMeta.name,
              updatedAt: new Date().toISOString(),
            };
          }
          persistState(state);
        }

        let replyText;
        if (result.timedOut) {
          replyText = "T3 Code での処理がタイムアウトしました。T3 側のスレッドで進捗を確認してください。";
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
          const detail = (result.json?.error || result.stderr || "").trim().slice(0, 200);
          replyText = detail
            ? `T3 Code での実行に失敗しました: ${detail}`
            : "T3 Code での実行に失敗しました。";
        } else {
          replyText = (result.json?.reply || result.stdout || "").trim() || "（完了しました）";
        }

        await discord.reply(message.channel_id, message.id, replyText);
        return { handled: true, threadId, code: result.code };
      } catch (err) {
        log("error", "Error while handling Discord mention", {
          channelId: message.channel_id,
          messageId: message.id,
          error: String(err),
        });
        try {
          await discord.reply(
            message.channel_id,
            message.id,
            "処理中にエラーが発生しました。ローカルのログを確認してください。"
          );
        } catch {
          // ignore secondary reply failure
        }
        return { handled: true, error: String(err) };
      } finally {
        stopTyping();
      }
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
