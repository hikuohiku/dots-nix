#!/usr/bin/env node
// Vaultwarden (rbw 専用プロファイル RBW_PROFILE=agent) から認証情報・TOTP を取り出し、
// LLM コンテキストに平文を一切出さずにブラウザの入力欄へ直接注入する MCP サーバー。
// 注入前に必ずブラウザ側の実 URL オリジンと Vaultwarden アイテム登録 URI を照合する。
import { execFile } from "node:child_process";
import { createRequire } from "node:module";
import { promisify } from "node:util";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { z } from "zod";

const execFileAsync = promisify(execFile);
const require = createRequire(import.meta.url);
const patchright = require("patchright-core");
const { tools: pwTools } = require("playwright-core/lib/coreBundle");

const RBW_BIN = process.env.RBW_BIN || "rbw";
const RBW_PROFILE = process.env.RBW_PROFILE || "agent";
const CDP_ENDPOINT = process.env.AGENT_BROWSER_CDP_ENDPOINT || "http://127.0.0.1:9222";
const LIVE_VIEW_LOCAL =
  process.env.AGENT_BROWSER_LIVE_VIEW_LOCAL ||
  "http://127.0.0.1:6080/vnc.html?autoconnect=1&resize=scale";
const LIVE_VIEW_TAILNET =
  process.env.AGENT_BROWSER_LIVE_VIEW_TAILNET ||
  "https://hikuo-desktop.tailae6c2.ts.net:6443/vnc.html?autoconnect=1&resize=scale";

// マルチテナント共有ドメインや 2 階層 TLD で別テナント同士が誤一致しないためのリスト
const MULTI_LABEL_PUBLIC_SUFFIXES = new Set([
  "co.jp",
  "ne.jp",
  "or.jp",
  "ac.jp",
  "go.jp",
  "ed.jp",
  "lg.jp",
  "gr.jp",
  "ad.jp",
  "co.uk",
  "org.uk",
  "ac.uk",
  "com.au",
  "net.au",
  "org.au",
  "co.nz",
  "com.br",
  "com.cn",
  "com.tw",
  "com.hk",
  "com.sg",
  "co.kr",
]);

const SHARED_HOSTING_SUFFIXES = [
  ".github.io",
  ".vercel.app",
  ".pages.dev",
  ".netlify.app",
  ".workers.dev",
  ".web.app",
  ".firebaseapp.com",
  ".tailae6c2.ts.net",
  ".ts.net",
];

function scrubSecrets(text, secrets) {
  let out = String(text || "");
  for (const s of secrets) {
    if (typeof s === "string" && s.length >= 2) {
      out = out.split(s).join("[REDACTED]");
    }
  }
  return out;
}

function maskUsername(u) {
  if (!u || typeof u !== "string") return null;
  const at = u.indexOf("@");
  if (at > 1) {
    return `${u.slice(0, Math.min(2, at))}***${u.slice(at)}`;
  }
  if (u.length <= 3) return "***";
  return `${u.slice(0, 2)}***`;
}

function getRegistrableDomain(hostname) {
  const host = hostname.toLowerCase().replace(/\.$/, "");
  if (!host.includes(".") || /^\d+\.\d+\.\d+\.\d+$/.test(host) || host === "localhost") {
    return host;
  }
  for (const suffix of SHARED_HOSTING_SUFFIXES) {
    if (host.endsWith(suffix)) {
      // 共有ホスティングや Tailnet ホストは完全一致のみを同一サイトとみなす
      return host;
    }
  }
  const parts = host.split(".");
  if (parts.length <= 2) return host;
  const lastTwo = parts.slice(-2).join(".");
  if (MULTI_LABEL_PUBLIC_SUFFIXES.has(lastTwo)) {
    return parts.length >= 3 ? parts.slice(-3).join(".") : host;
  }
  return lastTwo;
}

function extractEntryUris(rawEntry) {
  const rawUris = rawEntry?.data?.uris || rawEntry?.uris || [];
  const result = [];
  for (const item of rawUris) {
    if (typeof item === "string" && item.trim()) {
      result.push({ uri: item.trim(), matchType: null });
    } else if (item && typeof item === "object" && typeof item.uri === "string" && item.uri.trim()) {
      result.push({ uri: item.uri.trim(), matchType: item.match_type ?? item.matchType ?? null });
    }
  }
  return result;
}

function parseRegisteredUrl(uriStr) {
  try {
    const normalized = /^[a-zA-Z][a-zA-Z0-9+.-]*:\/\//.test(uriStr) ? uriStr : `https://${uriStr}`;
    const u = new URL(normalized);
    if (u.protocol !== "https:" && u.protocol !== "http:") return null;
    return u;
  } catch {
    return null;
  }
}

function matchesRegisteredUri(pageUrl, regEntry) {
  const regUrl = parseRegisteredUrl(regEntry.uri);
  if (!regUrl) return false;

  const matchType = regEntry.matchType;
  if (matchType === "never" || matchType === 5) return false;

  // http: は登録 URI 側も明示的に http: かつ同一 origin のときだけ許可する（ダウングレード防止）
  if (pageUrl.protocol === "http:") {
    return regUrl.protocol === "http:" && pageUrl.origin === regUrl.origin;
  }
  if (pageUrl.protocol !== "https:") return false;

  if (matchType === "exact" || matchType === 3) {
    return pageUrl.href === regUrl.href;
  }
  if (matchType === "starts_with" || matchType === 2) {
    return pageUrl.href.startsWith(regUrl.href);
  }
  if (matchType === "host" || matchType === 1) {
    return pageUrl.origin === regUrl.origin;
  }

  // 既定 (base domain): 同一 origin または同一 registrable domain のサブドメインを許可
  if (pageUrl.origin === regUrl.origin) return true;
  const pageBase = getRegistrableDomain(pageUrl.hostname);
  const regBase = getRegistrableDomain(regUrl.hostname);
  return (
    pageBase === regBase &&
    (pageUrl.hostname === regBase || pageUrl.hostname.endsWith(`.${regBase}`))
  );
}

async function runRbw(args, { allowFail = false } = {}) {
  try {
    const { stdout } = await execFileAsync(RBW_BIN, args, {
      env: {
        ...process.env,
        RBW_PROFILE,
      },
      timeout: 20000,
      maxBuffer: 4 * 1024 * 1024,
    });
    return { ok: true, stdout: stdout.trim() };
  } catch (err) {
    if (allowFail) {
      return { ok: false, stdout: "", stderr: String(err?.stderr || err?.message || "") };
    }
    throw err;
  }
}

async function ensureUnlockedAndSynced() {
  const unlocked = await runRbw(["unlocked"], { allowFail: true });
  if (!unlocked.ok) {
    const unlockRes = await runRbw(["unlock"], { allowFail: true });
    if (!unlockRes.ok) {
      throw new Error(
        "Agent Vault (RBW_PROFILE=agent) が未設定またはロック解除できませんでした。端末で `agent-vault-setup` を一度実行してエージェント専用 Vaultwarden アカウントを登録してください。"
      );
    }
  }
  await runRbw(["sync"], { allowFail: true });
}

async function attachTargetPage(target, tabUrlIncludes) {
  if (target === "camoucat") {
    const cfg = await pwTools.resolveCLIConfigForMCP({ remoteEndpoint: "agent-camoucat" });
    const info = await pwTools.createBrowserWithInfo(
      cfg,
      { clientName: "vault-auth-mcp", cwd: process.cwd() },
      {}
    );
    const browser = info.browser;
    const pages = browser.contexts().flatMap((c) => c.pages());
    const page = selectMatchingPage(pages, tabUrlIncludes);
    return {
      page,
      cleanup: async () => {
        await browser.close().catch(() => {});
      },
    };
  }

  const browser = await patchright.chromium.connectOverCDP(CDP_ENDPOINT, {
    timeout: 15000,
  });
  const pages = browser.contexts().flatMap((c) => c.pages());
  const page = selectMatchingPage(pages, tabUrlIncludes);
  return {
    page,
    cleanup: async () => {
      await browser.close().catch(() => {});
    },
  };
}

function selectMatchingPage(pages, tabUrlIncludes) {
  const httpPages = pages.filter((p) => {
    const u = p.url();
    return u.startsWith("https://") || u.startsWith("http://");
  });
  if (tabUrlIncludes) {
    const matched = [...httpPages].reverse().find((p) => p.url().includes(tabUrlIncludes));
    if (!matched) {
      throw new Error(
        `指定された URL 部分文字列 (${tabUrlIncludes}) に一致する開いているタブが見つかりません。`
      );
    }
    return matched;
  }
  if (httpPages.length === 0) {
    throw new Error("ブラウザに HTTP(S) ページのタブが開かれていません。先にログイン画面を開いてください。");
  }
  return httpPages[httpPages.length - 1];
}

async function findFirstVisibleLocator(frame, selectors) {
  for (const sel of selectors) {
    if (!sel) continue;
    const loc = frame.locator(sel);
    const count = await loc.count().catch(() => 0);
    for (let i = 0; i < Math.min(count, 6); i++) {
      const candidate = loc.nth(i);
      const visible = await candidate.isVisible().catch(() => false);
      const enabled = visible ? await candidate.isEnabled().catch(() => false) : false;
      const editable = enabled ? await candidate.isEditable().catch(() => false) : false;
      if (visible && enabled && editable) {
        return candidate;
      }
    }
  }
  return null;
}

async function fillTotpIntoFrame(frame, code, explicitSelector) {
  if (explicitSelector) {
    const loc = await findFirstVisibleLocator(frame, [explicitSelector]);
    if (!loc) return false;
    await loc.fill(code);
    return true;
  }

  // パターン1: 単一の OTP 入力欄
  const singleOtp = await findFirstVisibleLocator(frame, [
    'input[autocomplete="one-time-code"]',
    'input[name*="totp" i]',
    'input[name*="otp" i]',
    'input[name*="mfa" i]',
    'input[name*="2fa" i]',
    'input[name*="authcode" i]',
    'input[name*="verification" i][maxlength="6"]',
    'input[id*="totp" i]',
    'input[id*="otp" i]',
    'input[id*="mfa" i]',
    'input[id*="2fa" i]',
    'input[inputmode="numeric"][maxlength="6"]',
  ]);
  if (singleOtp) {
    await singleOtp.fill(code);
    return true;
  }

  // パターン2: 1桁ずつ6個並んだ分割 OTP 入力欄
  const digitBoxes = frame.locator(
    'input[maxlength="1"]:visible, input[autocomplete="one-time-code"]:visible'
  );
  const boxCount = await digitBoxes.count().catch(() => 0);
  if (boxCount >= code.length) {
    const usable = [];
    for (let i = 0; i < boxCount && usable.length < code.length; i++) {
      const b = digitBoxes.nth(i);
      if ((await b.isVisible().catch(() => false)) && (await b.isEditable().catch(() => false))) {
        usable.push(b);
      }
    }
    if (usable.length === code.length) {
      for (let i = 0; i < code.length; i++) {
        await usable[i].fill(code[i]);
      }
      return true;
    }
  }

  return false;
}

async function clickSubmitIfRequested(frame, submitSelector, fallbackInput) {
  const candidates = submitSelector
    ? [submitSelector]
    : [
        'button[type="submit"]',
        'input[type="submit"]',
        'button:has-text("ログイン")',
        'button:has-text("サインイン")',
        'button:has-text("次へ")',
        'button:has-text("続行")',
        'button:has-text("確認")',
        'button:has-text("Sign in")',
        'button:has-text("Log in")',
        'button:has-text("Continue")',
        'button:has-text("Next")',
        'button:has-text("Verify")',
      ];

  for (const sel of candidates) {
    const loc = frame.locator(sel);
    const count = await loc.count().catch(() => 0);
    for (let i = 0; i < Math.min(count, 4); i++) {
      const btn = loc.nth(i);
      if ((await btn.isVisible().catch(() => false)) && (await btn.isEnabled().catch(() => false))) {
        await btn.click();
        return true;
      }
    }
  }
  if (fallbackInput) {
    await fallbackInput.press("Enter");
    return true;
  }
  return false;
}

const server = new McpServer({
  name: "vault-auth",
  version: "1.0.0",
});

server.tool(
  "vault_status",
  "Check whether the isolated Agent Vaultwarden profile (RBW_PROFILE=agent) is configured and unlocked. Never returns secrets.",
  {},
  async () => {
    const cfgRes = await runRbw(["config", "show"], { allowFail: true });
    const unlockedRes = await runRbw(["unlocked"], { allowFail: true });
    let unlocked = unlockedRes.ok;
    if (!unlocked) {
      const tryUnlock = await runRbw(["unlock"], { allowFail: true });
      unlocked = tryUnlock.ok;
    }
    let itemCount = 0;
    if (unlocked) {
      await runRbw(["sync"], { allowFail: true });
      const listRes = await runRbw(["list", "--fields", "id"], { allowFail: true });
      if (listRes.ok && listRes.stdout) {
        itemCount = listRes.stdout.split("\n").filter(Boolean).length;
      }
    }
    let baseUrl = null;
    try {
      baseUrl = JSON.parse(cfgRes.stdout || "{}")?.base_url || null;
    } catch {
      baseUrl = null;
    }
    return {
      content: [
        {
          type: "text",
          text: JSON.stringify(
            {
              profile: RBW_PROFILE,
              baseUrl,
              unlocked,
              itemCount,
              liveViewLocal: LIVE_VIEW_LOCAL,
              liveViewTailnet: LIVE_VIEW_TAILNET,
              setupHint: unlocked
                ? null
                : "未初期化の場合は人間の端末で `agent-vault-setup` を実行し、エージェント専用 Vaultwarden アカウントを登録してください。",
            },
            null,
            2
          ),
        },
      ],
    };
  }
);

server.tool(
  "vault_list_logins",
  "List available login items in the dedicated Agent Vault without exposing passwords or TOTP secrets.",
  {
    query: z
      .string()
      .optional()
      .describe("Optional domain or item name filter (e.g. 'amazon', 'github')."),
  },
  async ({ query }) => {
    await ensureUnlockedAndSynced();
    const listRes = await runRbw(["list", "--fields", "id,name,user,folder"]);
    const lines = listRes.stdout ? listRes.stdout.split("\n").filter(Boolean) : [];
    const needle = query ? query.toLowerCase() : null;
    const items = [];

    for (const line of lines) {
      const [id, name = "", user = "", folder = ""] = line.split("\t");
      if (!id) continue;
      const rawRes = await runRbw(["get", "--raw", id], { allowFail: true });
      let origins = [];
      let hasPassword = false;
      let hasTotp = false;
      if (rawRes.ok && rawRes.stdout) {
        try {
          const parsed = JSON.parse(rawRes.stdout);
          origins = extractEntryUris(parsed)
            .map((u) => parseRegisteredUrl(u.uri)?.origin)
            .filter(Boolean);
          hasPassword = Boolean(parsed?.data?.password);
          hasTotp = Boolean(parsed?.data?.totp);
        } catch {
          // メタデータ抽出失敗時はスキップ
        }
      }
      const haystack = `${name} ${folder} ${origins.join(" ")}`.toLowerCase();
      if (needle && !haystack.includes(needle)) continue;
      items.push({
        id,
        name,
        folder: folder || null,
        usernameMasked: maskUsername(user),
        origins: [...new Set(origins)],
        hasPassword,
        hasTotp,
      });
    }

    return {
      content: [
        {
          type: "text",
          text: JSON.stringify({ count: items.length, items }, null, 2),
        },
      ],
    };
  }
);

server.tool(
  "vault_fill_login",
  "Inject username, password, and/or TOTP from the Agent Vault directly into the active browser form after verifying the page URL origin matches the item's registered Vaultwarden URI. Never exposes plaintext credentials or OTP codes to the LLM.",
  {
    item: z.string().describe("Item UUID or exact item name from vault_list_logins."),
    target: z
      .enum(["chrome", "camoucat"])
      .default("chrome")
      .describe("Target browser engine ('chrome' for persistent Patchright Chrome, 'camoucat' for stealth Firefox)."),
    tabUrlIncludes: z
      .string()
      .optional()
      .describe("Optional URL substring to target a specific tab when multiple tabs are open."),
    step: z
      .enum(["auto", "credentials", "username", "password", "totp"])
      .default("auto")
      .describe("Which login step to fill. 'auto' detects visible username/password or TOTP fields on the current screen (supports multi-page sign-in flows)."),
    usernameSelector: z.string().optional().describe("Optional explicit CSS selector for the username/email input."),
    passwordSelector: z.string().optional().describe("Optional explicit CSS selector for the password input."),
    totpSelector: z.string().optional().describe("Optional explicit CSS selector for the TOTP/2FA input."),
    submit: z
      .boolean()
      .default(false)
      .describe("Whether to click the submit/next button (or press Enter) after filling."),
    submitSelector: z.string().optional().describe("Optional explicit CSS selector for the submit button."),
  },
  async ({
    item,
    target,
    tabUrlIncludes,
    step,
    usernameSelector,
    passwordSelector,
    totpSelector,
    submit,
    submitSelector,
  }) => {
    await ensureUnlockedAndSynced();
    const rawRes = await runRbw(["get", "--raw", item]);
    const entry = JSON.parse(rawRes.stdout);
    const entryId = entry.id || item;
    const username = entry?.data?.username || "";
    const password = entry?.data?.password || "";
    const hasTotp = Boolean(entry?.data?.totp);
    const uris = extractEntryUris(entry);

    if (uris.length === 0) {
      throw new Error(
        `アイテム "${entry.name || item}" に URI が登録されていません。誤注入防止のため、Vaultwarden 側に対象サイトの URL を登録してください。`
      );
    }

    const secretsToScrub = [password, username];
    let attachment;
    try {
      attachment = await attachTargetPage(target, tabUrlIncludes);
      const { page } = attachment;
      const currentUrlStr = page.url();
      let pageUrl;
      try {
        pageUrl = new URL(currentUrlStr);
      } catch {
        throw new Error(`現在のページ URL が不正です: ${currentUrlStr}`);
      }

      const matched = uris.find((u) => matchesRegisteredUri(pageUrl, u));
      if (!matched) {
        const allowedOrigins = uris
          .map((u) => parseRegisteredUrl(u.uri)?.origin)
          .filter(Boolean);
        throw new Error(
          `オリジン不一致のため認証情報の注入を拒否しました。現在のページ: ${pageUrl.origin} / 許可された登録オリジン: ${allowedOrigins.join(", ")}`
        );
      }

      // 同一オリジンまたは登録オリジンに合致するフレームのみを対象にする（第三者 iframe への誤注入防止）
      const candidateFrames = page.frames().filter((f) => {
        try {
          const fu = new URL(f.url());
          return matchesRegisteredUri(fu, matched);
        } catch {
          return f === page.mainFrame();
        }
      });

      const filledFields = [];
      let lastFilledLocator = null;
      let activeFrame = page.mainFrame();

      if (step === "totp") {
        if (!hasTotp) {
          throw new Error(`アイテム "${entry.name || item}" には TOTP シードが登録されていません。`);
        }
        const rem = 30 - (Math.floor(Date.now() / 1000) % 30);
        if (rem <= 3) {
          await new Promise((r) => setTimeout(r, (rem + 1) * 1000));
        }
        const totpRes = await runRbw(["code", entryId]);
        const code = totpRes.stdout.trim();
        secretsToScrub.push(code);

        let filled = false;
        for (const frame of candidateFrames) {
          if (await fillTotpIntoFrame(frame, code, totpSelector)) {
            filled = true;
            activeFrame = frame;
            break;
          }
        }
        if (!filled) {
          throw new Error("画面上に編集可能な TOTP / 2FA 入力欄が見つかりませんでした。");
        }
        filledFields.push("totp");
      } else {
        const wantUser = step === "auto" || step === "credentials" || step === "username";
        const wantPass = step === "auto" || step === "credentials" || step === "password";

        for (const frame of candidateFrames) {
          if (wantUser && username) {
            const userLoc = await findFirstVisibleLocator(
              frame,
              usernameSelector
                ? [usernameSelector]
                : [
                    'input[autocomplete="username"]',
                    'input[autocomplete="email"]',
                    'input[type="email"]',
                    'input[name*="email" i]',
                    'input[name*="user" i]',
                    'input[name*="login" i]',
                    'input[name="ap_email"]',
                    'input[id*="email" i]',
                    'input[id*="user" i]',
                    'input[id*="login" i]',
                    'input[type="text"]:not([autocomplete="one-time-code"]):not([name*="otp" i]):not([name*="totp" i]):not([name*="mfa" i]):not([name*="2fa" i]):not([name*="code" i]):not([id*="otp" i]):not([id*="totp" i]):not([maxlength="6"]):not([maxlength="1"])',
                  ]
            );
            if (userLoc) {
              await userLoc.fill(username);
              filledFields.push("username");
              lastFilledLocator = userLoc;
              activeFrame = frame;
            }
          }

          if (wantPass && password) {
            const passLoc = await findFirstVisibleLocator(
              frame,
              passwordSelector
                ? [passwordSelector]
                : [
                    'input[autocomplete="current-password"]',
                    'input[type="password"]',
                  ]
            );
            if (passLoc) {
              await passLoc.fill(password);
              filledFields.push("password");
              lastFilledLocator = passLoc;
              activeFrame = frame;
            }
          }

          if (filledFields.length > 0) break;
        }

        // auto モードで ID/パスワード欄が無く、2段階目の TOTP 画面だった場合は TOTP を自動注入する
        if (filledFields.length === 0 && step === "auto" && hasTotp) {
          const rem = 30 - (Math.floor(Date.now() / 1000) % 30);
          if (rem <= 3) {
            await new Promise((r) => setTimeout(r, (rem + 1) * 1000));
          }
          const totpRes = await runRbw(["code", entryId]);
          const code = totpRes.stdout.trim();
          secretsToScrub.push(code);

          for (const frame of candidateFrames) {
            if (await fillTotpIntoFrame(frame, code, totpSelector)) {
              filledFields.push("totp");
              activeFrame = frame;
              break;
            }
          }
        }

        if (filledFields.length === 0) {
          throw new Error(
            `対象ページ (${pageUrl.origin}) 上に可視・入力可能なログイン入力欄が見つかりませんでした。必要であれば selector を指定するか、Live View (${LIVE_VIEW_LOCAL}) を確認してください。`
          );
        }
      }

      let submitted = false;
      if (submit) {
        submitted = await clickSubmitIfRequested(activeFrame, submitSelector, lastFilledLocator);
        if (submitted) {
          await page.waitForTimeout(1200).catch(() => {});
        }
      }

      const afterUrl = (() => {
        try {
          const u = new URL(page.url());
          return `${u.origin}${u.pathname}`;
        } catch {
          return null;
        }
      })();

      return {
        content: [
          {
            type: "text",
            text: JSON.stringify(
              {
                ok: true,
                item: entry.name || item,
                target,
                matchedOrigin: pageUrl.origin,
                filledFields,
                submitted,
                currentPagePath: afterUrl,
                hasTotpAvailable: hasTotp,
                liveViewLocal: LIVE_VIEW_LOCAL,
                liveViewTailnet: LIVE_VIEW_TAILNET,
              },
              null,
              2
            ),
          },
        ],
      };
    } catch (err) {
      const safeMsg = scrubSecrets(err?.message || String(err), secretsToScrub);
      return {
        isError: true,
        content: [
          {
            type: "text",
            text: JSON.stringify(
              {
                ok: false,
                error: safeMsg,
                liveViewLocal: LIVE_VIEW_LOCAL,
                liveViewTailnet: LIVE_VIEW_TAILNET,
              },
              null,
              2
            ),
          },
        ],
      };
    } finally {
      await attachment?.cleanup?.();
    }
  }
);

const transport = new StdioServerTransport();
await server.connect(transport);
