import assert from "node:assert/strict";
import test from "node:test";

import {
  buildPrompt,
  createMessageHandler,
  isResetCommand,
  parseJsonOutput,
  shouldHandleMessage,
  splitDiscordMessage,
  startTypingLoop,
  stripBotMention,
} from "./relay.mjs";

const BOT_ID = "1569271810246053970";
const USER_ID = "687679509310341178";
const OTHER_USER_ID = "695318483201949746";
const GUILD_ID = "1066628903717847050";
const CHANNEL_ID = "1066628904690917388";

const baseConfig = {
  project: "/tmp/scratch",
  provider: null,
  model: null,
  allowedGuildIds: [GUILD_ID],
  allowedUserIds: [USER_ID],
  allowedChannelIds: [],
  contextMessages: 5,
  typingIntervalMs: 30,
  turnTimeoutMs: 5000,
};

function makeMessage(overrides = {}) {
  return {
    id: "2000000000000000001",
    guild_id: GUILD_ID,
    channel_id: CHANNEL_ID,
    author: { id: USER_ID, username: "hikuo_hiku", bot: false },
    content: `<@${BOT_ID}> こんにちは`,
    mentions: [{ id: BOT_ID }],
    attachments: [],
    ...overrides,
  };
}

test("shouldHandleMessage enforces bot mention, user allowlist, guild allowlist, and thread parent", () => {
  assert.equal(shouldHandleMessage(makeMessage(), { botUserId: BOT_ID, config: baseConfig }), true);

  // Bot 自身のメッセージは無視
  assert.equal(
    shouldHandleMessage(makeMessage({ author: { id: BOT_ID, bot: true } }), {
      botUserId: BOT_ID,
      config: baseConfig,
    }),
    false
  );

  // メンションなしは無視
  assert.equal(
    shouldHandleMessage(makeMessage({ content: "こんにちは", mentions: [] }), {
      botUserId: BOT_ID,
      config: baseConfig,
    }),
    false
  );

  // 許可リスト外のユーザーは無視
  assert.equal(
    shouldHandleMessage(makeMessage({ author: { id: OTHER_USER_ID, bot: false } }), {
      botUserId: BOT_ID,
      config: baseConfig,
    }),
    false
  );

  // ユーザー許可リストが空なら誰も許可しない（fail-closed）
  assert.equal(
    shouldHandleMessage(makeMessage(), {
      botUserId: BOT_ID,
      config: { ...baseConfig, allowedUserIds: [] },
    }),
    false
  );

  // 許可リスト外のサーバーは無視
  assert.equal(
    shouldHandleMessage(makeMessage({ guild_id: "999999999999999999" }), {
      botUserId: BOT_ID,
      config: baseConfig,
    }),
    false
  );

  // スレッドでも親チャンネルが許可リストにあれば通す
  assert.equal(
    shouldHandleMessage(makeMessage({ channel_id: "thread-1" }), {
      botUserId: BOT_ID,
      config: { ...baseConfig, allowedChannelIds: [CHANNEL_ID] },
      parentChannelId: CHANNEL_ID,
    }),
    true
  );
  assert.equal(
    shouldHandleMessage(makeMessage({ channel_id: "thread-1" }), {
      botUserId: BOT_ID,
      config: { ...baseConfig, allowedChannelIds: [CHANNEL_ID] },
      parentChannelId: "other-channel",
    }),
    false
  );
});

test("stripBotMention and isResetCommand", () => {
  assert.equal(stripBotMention(`<@!${BOT_ID}>  テスト  `, BOT_ID), "テスト");
  assert.equal(isResetCommand("reset"), true);
  assert.equal(isResetCommand("/reset"), true);
  assert.equal(isResetCommand("リセット"), true);
  assert.equal(isResetCommand("リセットして"), false);
});

test("splitDiscordMessage keeps chunks within limit", () => {
  assert.deepEqual(splitDiscordMessage("hello", 2000), ["hello"]);
  assert.deepEqual(splitDiscordMessage("   ", 2000), ["（応答が空でした）"]);

  const longText = Array.from({ length: 10 }, (_, i) => `line-${i}: ${"a".repeat(40)}`).join("\n");
  const chunks = splitDiscordMessage(longText, 120);
  assert.ok(chunks.length > 1);
  for (const c of chunks) {
    assert.ok(c.length <= 120, `chunk exceeded maxLen: ${c.length}`);
  }
});

test("parseJsonOutput handles trailing JSON line", () => {
  assert.deepEqual(parseJsonOutput('{"threadId":"t1","reply":"ok"}'), { threadId: "t1", reply: "ok" });
  assert.deepEqual(parseJsonOutput('warn line\n{"threadId":"t2","reply":"ok2"}\n'), {
    threadId: "t2",
    reply: "ok2",
  });
  assert.equal(parseJsonOutput("not json"), null);
});

test("buildPrompt includes context, attachments, and anti-duplicate instruction", () => {
  const prompt = buildPrompt({
    guildName: "carrot🥕",
    channelName: "backyard",
    channelId: CHANNEL_ID,
    guildId: GUILD_ID,
    messageId: "123",
    authorName: "hikuo_hiku",
    content: "これ見て",
    attachments: [{ filename: "shot.png", url: "https://cdn.example/shot.png" }],
    recentMessages: [{ author: { username: "taniiicom" }, content: "前の発言", attachments: [] }],
    isNewThread: true,
  });
  assert.match(prompt, /carrot🥕/);
  assert.match(prompt, /#backyard/);
  assert.match(prompt, /taniiicom: 前の発言/);
  assert.match(prompt, /shot\.png/);
  assert.match(prompt, /二重投稿しないでください/);
});

test("startTypingLoop fires immediately, repeats periodically, and stops cleanly", async () => {
  let calls = 0;
  const stop = startTypingLoop(async () => {
    calls += 1;
  }, 25);

  await new Promise((r) => setTimeout(r, 85));
  stop();
  const countAtStop = calls;
  assert.ok(countAtStop >= 3, `expected >= 3 typing calls, got ${countAtStop}`);

  await new Promise((r) => setTimeout(r, 70));
  assert.equal(calls, countAtStop);
});

test("handleMessage runs start -> send -> reset -> fallback -> waiting flow with typing", async () => {
  const state = { channels: {} };
  let persistedCount = 0;
  const replies = [];
  let typingCalls = 0;
  const t3Calls = [];

  const discord = {
    async getChannel() {
      return { name: "backyard", parent_id: null };
    },
    async getRecentMessages() {
      return [{ author: { username: "taniiicom" }, content: "直前の話題", attachments: [] }];
    },
    async triggerTyping() {
      typingCalls += 1;
    },
    async reply(channelId, messageId, content) {
      replies.push({ channelId, messageId, content });
    },
  };

  let nextSendMode = "ok";
  const t3 = {
    async startThread(args) {
      t3Calls.push({ op: "start", ...args });
      await new Promise((r) => setTimeout(r, 40));
      return {
        code: 0,
        timedOut: false,
        stdout: "",
        stderr: "",
        json: { threadId: `thread-${t3Calls.length}`, status: "completed", reply: "初回返信" },
      };
    },
    async sendThread(args) {
      t3Calls.push({ op: "send", ...args });
      if (nextSendMode === "fail") {
        return { code: 1, timedOut: false, stdout: "", stderr: "Thread not found", json: null };
      }
      if (nextSendMode === "wait") {
        return {
          code: 2,
          timedOut: false,
          stdout: "",
          stderr: "",
          json: { threadId: args.threadId, status: "waiting", reply: "実行してよいですか？" },
        };
      }
      return {
        code: 0,
        timedOut: false,
        stdout: "",
        stderr: "",
        json: { threadId: args.threadId, status: "completed", reply: "継続返信" },
      };
    },
    async showThread({ threadId }) {
      return {
        code: 0,
        json: { thread: { threadId, link: `https://app.t3.codes/threads/env/${threadId}` } },
      };
    },
  };

  const handle = createMessageHandler({
    discord,
    t3,
    config: baseConfig,
    state,
    persistState: () => {
      persistedCount += 1;
    },
    botUserId: BOT_ID,
    guildNames: new Map([[GUILD_ID, "carrot🥕"]]),
  });

  // 1. 初回は startThread + typing が走る
  const r1 = await handle(makeMessage({ id: "m1" }));
  assert.equal(r1.handled, true);
  assert.equal(t3Calls[0].op, "start");
  assert.equal(t3Calls[0].title, "Discord: #backyard");
  assert.equal(replies[0].content, "初回返信");
  assert.ok(typingCalls >= 2, `expected typing calls during turn, got ${typingCalls}`);
  assert.equal(state.channels[CHANNEL_ID].threadId, "thread-1");

  // 2. 2回目は既存 threadId に sendThread
  const r2 = await handle(makeMessage({ id: "m2", content: `<@${BOT_ID}> 続き` }));
  assert.equal(r2.handled, true);
  assert.equal(t3Calls[1].op, "send");
  assert.equal(t3Calls[1].threadId, "thread-1");
  assert.equal(replies[1].content, "継続返信");

  // 3. exit code 2 (承認/回答待ち) はリンク付きで返す
  nextSendMode = "wait";
  await handle(makeMessage({ id: "m3", content: `<@${BOT_ID}> デプロイして` }));
  assert.match(replies[2].content, /実行してよいですか？/);
  assert.match(replies[2].content, /https:\/\/app\.t3\.codes\/threads\/env\/thread-1/);

  // 4. send 失敗時は自動で startThread へフォールバック
  nextSendMode = "fail";
  await handle(makeMessage({ id: "m4", content: `<@${BOT_ID}> 再試行` }));
  assert.equal(t3Calls[3].op, "send");
  assert.equal(t3Calls[4].op, "start");
  assert.equal(state.channels[CHANNEL_ID].threadId, "thread-5");

  // 5. reset でスレッド紐づけ解除
  const r5 = await handle(makeMessage({ id: "m5", content: `<@${BOT_ID}> reset` }));
  assert.equal(r5.reset, true);
  assert.equal(state.channels[CHANNEL_ID], undefined);
  assert.match(replies[4].content, /リセットしました/);
  assert.ok(persistedCount >= 4);
});
