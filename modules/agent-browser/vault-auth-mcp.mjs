#!/usr/bin/env node
// 1Password (全 Vault / Private 含む) から `op` CLI で認証情報・TOTP を取り出し、
// LLM コンテキストに平文を一切出さずにブラウザの入力欄へ直接注入する MCP サーバー。
//
// 対応する認証モード（上から自動選択）:
// 1. 全自動モード: gnome-keyring (service=agent-1password, account=master-password) のパスワードで
//    `op signin` セッションを自動更新し、Private を含む全 Vault を無人で利用する。
// 2. デスクトップアプリ承認モード: 1Password Desktop App の CLI 連携を使い、ロック時は 1Password / Polkit で人間が承認する。
// 3. Service Account モード: gnome-keyring または環境変数の OP_SERVICE_ACCOUNT_TOKEN を使用する。
//
// いずれのモードでも注入前に必ずブラウザ側の実 URL オリジンと 1Password 登録 URL を照合する。
import { execFile, spawn } from "node:child_process";
import fs from "node:fs";
import { createRequire } from "node:module";
import { promisify } from "node:util";
import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";
import { z } from "zod";

const execFileAsync = promisify(execFile);
const require = createRequire(import.meta.url);
const patchright = require("patchright-core");
const { tools: pwTools } = require("playwright-core/lib/coreBundle");

const OP_BIN =
  process.env.OP_BIN ||
  (fs.existsSync("/run/wrappers/bin/op") ? "/run/wrappers/bin/op" : "op");
const SECRET_TOOL_BIN = process.env.SECRET_TOOL_BIN || "secret-tool";
const DEFAULT_VAULT = (process.env.AGENT_OP_VAULT || "").trim() || null;
const KEYRING_SERVICE = process.env.AGENT_OP_KEYRING_SERVICE || "agent-1password";

const CDP_ENDPOINT = process.env.AGENT_BROWSER_CDP_ENDPOINT || "http://127.0.0.1:9222";
const LIVE_VIEW_LOCAL =
  process.env.AGENT_BROWSER_LIVE_VIEW_LOCAL ||
  "http://127.0.0.1:6080/vnc.html?autoconnect=1&resize=scale";
const LIVE_VIEW_TAILNET =
  process.env.AGENT_BROWSER_LIVE_VIEW_TAILNET ||
  "https://hikuo-desktop.tailae6c2.ts.net:6443/vnc.html?autoconnect=1&resize=scale";

const SESSION_TTL_MS = 24 * 60 * 1000; // 30分タイムアウト前に余裕をもって再取得
let cachedCliSession = null; // { envKey, token, expiresAt }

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

function extractOpItemUrls(item) {
  const urls = [];
  if (Array.isArray(item?.urls)) {
    for (const u of item.urls) {
      if (typeof u === "string" && u.trim()) {
        urls.push(u.trim());
      } else if (u && typeof u.href === "string" && u.href.trim()) {
        urls.push(u.href.trim());
      }
    }
  }
  if (Array.isArray(item?.fields)) {
    for (const f of item.fields) {
      if (
        (f?.type === "URL" || /^(website|url)$/i.test(f?.label || "")) &&
        typeof f?.value === "string" &&
        f.value.trim()
      ) {
        urls.push(f.value.trim());
      }
    }
  }
  return [...new Set(urls)];
}

function extractOpCredentials(item) {
  const fields = Array.isArray(item?.fields) ? item.fields : [];

  const userField =
    fields.find((f) => f?.purpose === "USERNAME" && typeof f?.value === "string" && f.value) ||
    fields.find(
      (f) =>
        (f?.id === "username" ||
          /^(username|email|e-mail|ユーザー名|メールアドレス)$/i.test(f?.label || "")) &&
        typeof f?.value === "string" &&
        f.value
    );

  const passField =
    fields.find((f) => f?.purpose === "PASSWORD" && typeof f?.value === "string" && f.value) ||
    fields.find(
      (f) =>
        f?.type === "CONCEALED" &&
        (f?.id === "password" || /^(password|パスワード)$/i.test(f?.label || "")) &&
        typeof f?.value === "string" &&
        f.value
    );

  const otpField = fields.find(
    (f) =>
      f?.type === "OTP" ||
      (typeof f?.totp === "string" && f.totp.length > 0) ||
      (typeof f?.value === "string" && f.value.startsWith("otpauth://"))
  );

  return {
    username: userField?.value || "",
    password: passField?.value || "",
    hasTotp: Boolean(otpField),
  };
}

function matchesRegisteredUrl(pageUrl, rawRegUrl) {
  const regUrl = parseRegisteredUrl(rawRegUrl);
  if (!regUrl) return false;

  if (pageUrl.protocol === "http:") {
    return regUrl.protocol === "http:" && pageUrl.origin === regUrl.origin;
  }
  if (pageUrl.protocol !== "https:") return false;

  if (pageUrl.origin === regUrl.origin) return true;
  const pageBase = getRegistrableDomain(pageUrl.hostname);
  const regBase = getRegistrableDomain(regUrl.hostname);
  return (
    pageBase === regBase &&
    (pageUrl.hostname === regBase || pageUrl.hostname.endsWith(`.${regBase}`))
  );
}

async function lookupKeyringSecret(account) {
  try {
    const { stdout } = await execFileAsync(
      SECRET_TOOL_BIN,
      ["lookup", "service", KEYRING_SERVICE, "account", account],
      { timeout: 5000 }
    );
    return stdout.trim();
  } catch {
    return "";
  }
}

function signInWithMasterPassword(masterPassword) {
  return new Promise((resolve, reject) => {
    const proc = spawn(OP_BIN, ["signin"], {
      env: {
        ...process.env,
        OP_BIOMETRIC_UNLOCK_ENABLED: "false",
      },
      stdio: ["pipe", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    const timer = setTimeout(() => {
      proc.kill("SIGTERM");
      reject(new Error("op signin がタイムアウトしました。"));
    }, 20000);

    proc.stdout.on("data", (d) => {
      stdout += d.toString();
    });
    proc.stderr.on("data", (d) => {
      stderr += d.toString();
    });
    proc.on("error", (err) => {
      clearTimeout(timer);
      reject(err);
    });
    proc.on("close", (code) => {
      clearTimeout(timer);
      if (code !== 0) {
        reject(new Error(scrubSecrets(stderr || `op signin exited with ${code}`, [masterPassword])));
        return;
      }
      const match = stdout.match(/export\s+(OP_SESSION_[A-Za-z0-9_]+)="?([^"\s;]+)"?/);
      if (!match) {
        reject(new Error("op signin の出力から OP_SESSION 環境変数を取得できませんでした。"));
        return;
      }
      resolve({
        envKey: match[1],
        token: match[2],
        expiresAt: Date.now() + SESSION_TTL_MS,
      });
    });

    proc.stdin.write(`${masterPassword}\n`);
    proc.stdin.end();
  });
}

async function resolveOpAuthEnv({ forceRefresh = false } = {}) {
  // 1. 環境変数または keyring のマスターパスワード（全自動モード・Private Vault 含む全 Vault 対応）
  const masterPassword = await lookupKeyringSecret("master-password");
  if (masterPassword) {
    if (forceRefresh || !cachedCliSession || Date.now() >= cachedCliSession.expiresAt) {
      cachedCliSession = await signInWithMasterPassword(masterPassword);
    }
    return {
      env: {
        ...process.env,
        OP_BIOMETRIC_UNLOCK_ENABLED: "false",
        [cachedCliSession.envKey]: cachedCliSession.token,
      },
      mode: "keyring-full-account",
      secrets: [masterPassword, cachedCliSession.token],
    };
  }

  // 2. 環境変数または keyring の Service Account Token
  const saToken =
    process.env.OP_SERVICE_ACCOUNT_TOKEN?.trim() ||
    (await lookupKeyringSecret("service-account-token"));
  if (saToken) {
    return {
      env: {
        ...process.env,
        OP_SERVICE_ACCOUNT_TOKEN: saToken,
      },
      mode: "service-account",
      secrets: [saToken],
    };
  }

  // 3. 1Password Desktop App CLI 連携（ロック時はデスクトップ上で承認ポップアップが出る）
  return {
    env: { ...process.env },
    mode: "desktop-app-approval",
    secrets: [],
  };
}

async function runOp(args, { allowFail = false, timeoutMs = 45000 } = {}) {
  let auth;
  try {
    auth = await resolveOpAuthEnv();
  } catch (err) {
    if (allowFail) {
      return { ok: false, stdout: "", stderr: String(err?.message || err), authMode: "signin-failed" };
    }
    throw err;
  }

  const execOnce = async (currentAuth) => {
    const { stdout } = await execFileAsync(OP_BIN, args, {
      env: currentAuth.env,
      timeout: timeoutMs,
      maxBuffer: 8 * 1024 * 1024,
    });
    return { ok: true, stdout: stdout.trim(), authMode: currentAuth.mode };
  };

  try {
    return await execOnce(auth);
  } catch (err) {
    const rawErr = String(err?.stderr || err?.message || "");
    // セッション期限切れ時は 1 回だけ再サインインしてリトライ
    if (
      auth.mode === "keyring-full-account" &&
      /session|expired|not currently signed in|401/i.test(rawErr)
    ) {
      try {
        auth = await resolveOpAuthEnv({ forceRefresh: true });
        return await execOnce(auth);
      } catch (retryErr) {
        const safeRetry = scrubSecrets(
          String(retryErr?.stderr || retryErr?.message || retryErr),
          auth.secrets
        );
        if (allowFail) return { ok: false, stdout: "", stderr: safeRetry, authMode: auth.mode };
        throw new Error(safeRetry);
      }
    }

    const safeErr = scrubSecrets(rawErr, auth.secrets);
    if (allowFail) {
      return { ok: false, stdout: "", stderr: safeErr, authMode: auth.mode };
    }
    throw new Error(safeErr);
  }
}

function buildVaultArgs(explicitVault) {
  const v = (explicitVault || "").trim() || DEFAULT_VAULT;
  return v ? ["--vault", v] : [];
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
    throw new Error(
      "ブラウザに HTTP(S) ページのタブが開かれていません。先にログイン画面を開いてください。"
    );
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

async function fetchFreshTotpCode(itemId, vaultArg, secretsToScrub) {
  const rem = 30 - (Math.floor(Date.now() / 1000) % 30);
  if (rem <= 3) {
    await new Promise((r) => setTimeout(r, (rem + 1) * 1000));
  }
  const totpRes = await runOp(["item", "get", itemId, ...buildVaultArgs(vaultArg), "--otp"]);
  const code = totpRes.stdout.trim();
  if (!code) {
    throw new Error("1Password から OTP コードを取得できませんでした。");
  }
  secretsToScrub.push(code);
  return code;
}

const server = new McpServer({
  name: "vault-auth",
  version: "2.1.0",
});

server.tool(
  "vault_status",
  "Check whether 1Password CLI (`op`) is configured and ready across accessible vaults. Never returns secrets.",
  {},
  async () => {
    const hasMasterPass = Boolean(await lookupKeyringSecret("master-password"));
    const hasSaToken = Boolean(
      process.env.OP_SERVICE_ACCOUNT_TOKEN?.trim() ||
        (await lookupKeyringSecret("service-account-token"))
    );
    const listRes = await runOp(
      ["item", "list", ...buildVaultArgs(null), "--categories", "Login", "--format", "json"],
      { allowFail: true, timeoutMs: 15000 }
    );
    let itemCount = 0;
    let vaults = [];
    if (listRes.ok && listRes.stdout) {
      try {
        const arr = JSON.parse(listRes.stdout);
        if (Array.isArray(arr)) {
          itemCount = arr.length;
          vaults = [...new Set(arr.map((x) => x?.vault?.name).filter(Boolean))];
        }
      } catch {
        itemCount = 0;
      }
    }
    return {
      content: [
        {
          type: "text",
          text: JSON.stringify(
            {
              provider: "1password",
              vaultScope: DEFAULT_VAULT || "all",
              authMode: listRes.authMode,
              hasMasterPasswordInKeyring: hasMasterPass,
              hasServiceAccountTokenInKeyring: hasSaToken,
              ready: listRes.ok,
              loginItemCount: itemCount,
              accessibleVaultsWithLogins: vaults,
              liveViewLocal: LIVE_VIEW_LOCAL,
              liveViewTailnet: LIVE_VIEW_TAILNET,
              setupHint: listRes.ok
                ? null
                : "端末で `agent-vault-setup` を実行し、[1] 全自動モード（gnome-keyring で全 Vault 無人利用）または [2] 1Password デスクトップアプリ連携モード（ロック時に承認）を選択してください。",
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
  "List available Login items across 1Password vaults without fetching or exposing passwords or TOTP secrets.",
  {
    query: z
      .string()
      .optional()
      .describe("Optional domain or item title filter (e.g. 'amazon', 'github')."),
    vault: z
      .string()
      .optional()
      .describe("Optional vault name or ID to filter by (omit to search all vaults including Private)."),
  },
  async ({ query, vault }) => {
    const listRes = await runOp([
      "item",
      "list",
      ...buildVaultArgs(vault),
      "--categories",
      "Login",
      "--format",
      "json",
    ]);
    const rawItems = JSON.parse(listRes.stdout || "[]");
    const needle = query ? query.toLowerCase() : null;
    const items = [];

    for (const entry of rawItems) {
      if (!entry?.id) continue;
      const title = entry.title || "";
      const origins = extractOpItemUrls(entry)
        .map((u) => parseRegisteredUrl(u)?.origin)
        .filter(Boolean);
      const tags = Array.isArray(entry.tags) ? entry.tags : [];
      const vaultName = entry?.vault?.name || null;
      const haystack = `${title} ${vaultName || ""} ${tags.join(" ")} ${origins.join(" ")}`.toLowerCase();
      if (needle && !haystack.includes(needle)) continue;

      items.push({
        id: entry.id,
        name: title,
        vault: vaultName,
        vaultId: entry?.vault?.id || null,
        usernameMasked: maskUsername(entry.additional_information || ""),
        origins: [...new Set(origins)],
        tags,
      });
    }

    return {
      content: [
        {
          type: "text",
          text: JSON.stringify(
            { vaultScope: vault || DEFAULT_VAULT || "all", count: items.length, items },
            null,
            2
          ),
        },
      ],
    };
  }
);

server.tool(
  "vault_fill_login",
  "Inject username, password, and/or TOTP from 1Password directly into the active browser form after verifying the page URL origin matches the item's registered 1Password website URL. Never exposes plaintext credentials or OTP codes to the LLM.",
  {
    item: z.string().describe("Item ID (recommended) or exact title from vault_list_logins."),
    vault: z
      .string()
      .optional()
      .describe("Optional vault name or ID when multiple items share the same title."),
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
    vault,
    target,
    tabUrlIncludes,
    step,
    usernameSelector,
    passwordSelector,
    totpSelector,
    submit,
    submitSelector,
  }) => {
    const rawRes = await runOp([
      "item",
      "get",
      item,
      ...buildVaultArgs(vault),
      "--format",
      "json",
    ]);
    const entry = JSON.parse(rawRes.stdout);
    const entryId = entry.id || item;
    const entryTitle = entry.title || item;
    const entryVaultId = entry?.vault?.id || vault || null;
    const { username, password, hasTotp } = extractOpCredentials(entry);
    const regUrls = extractOpItemUrls(entry);

    if (regUrls.length === 0) {
      throw new Error(
        `1Password アイテム "${entryTitle}" に Web サイト URL が登録されていません。誤注入防止のため、1Password 側に対象サイトの URL を登録してください。`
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

      const matchedUrl = regUrls.find((u) => matchesRegisteredUrl(pageUrl, u));
      if (!matchedUrl) {
        const allowedOrigins = regUrls
          .map((u) => parseRegisteredUrl(u)?.origin)
          .filter(Boolean);
        throw new Error(
          `オリジン不一致のため認証情報の注入を拒否しました。現在のページ: ${pageUrl.origin} / 許可された登録オリジン: ${allowedOrigins.join(", ")}`
        );
      }

      const candidateFrames = page.frames().filter((f) => {
        try {
          const fu = new URL(f.url());
          return matchesRegisteredUrl(fu, matchedUrl);
        } catch {
          return f === page.mainFrame();
        }
      });

      const filledFields = [];
      let lastFilledLocator = null;
      let activeFrame = page.mainFrame();

      if (step === "totp") {
        if (!hasTotp) {
          throw new Error(
            `1Password アイテム "${entryTitle}" にはワンタイムパスワード (TOTP) が登録されていません。`
          );
        }
        const code = await fetchFreshTotpCode(entryId, entryVaultId, secretsToScrub);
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

        if (filledFields.length === 0 && step === "auto" && hasTotp) {
          const code = await fetchFreshTotpCode(entryId, entryVaultId, secretsToScrub);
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
                provider: "1password",
                vault: entry?.vault?.name || vault || DEFAULT_VAULT || null,
                item: entryTitle,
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
