#!/usr/bin/env node
// 難所サイト用: Camoucat（旧 Camoufox、C++ レベルで改変された Firefox）を
// 最初のツール呼び出し時にオンデマンドで仮想ディスプレイ (:99) 上へ起動する MCP サーバー。
// 待機時はブラウザを起動しないためメモリを消費せず、起動中は noVNC Live View で人間がそのまま操作できる。
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { createRequire } from "node:module";
import { StdioServerTransport } from "@modelcontextprotocol/sdk/server/stdio.js";

const require = createRequire(import.meta.url);
const camoucat = require("camoucat");
const { tools } = require("playwright-core/lib/coreBundle");

const dataRoot =
  process.env.AGENT_BROWSER_DATA_DIR ||
  path.join(os.homedir(), ".local", "share", "agent-browser");
const profileDir =
  process.env.AGENT_CAMOUCAT_PROFILE_DIR || path.join(dataRoot, "camoucat-profile");
const outputDir = process.env.AGENT_BROWSER_OUTPUT_DIR || "/tmp/agent-browser-artifacts";

fs.mkdirSync(profileDir, { recursive: true });
fs.mkdirSync(outputDir, { recursive: true });

function ensureCamoucatBinary() {
  try {
    const ver = camoucat.installedVerStr?.();
    if (ver) return;
  } catch {
    // 未取得の場合は下で fetch する
  }
  const cliPath = require.resolve("camoucat/cli.js");
  execFileSync(process.execPath, [cliPath, "fetch"], {
    stdio: ["ignore", "ignore", "pipe"],
  });
}

ensureCamoucatBinary();

// DISPLAY=:99 上で Headed 起動することで、ヘッドレス検知を避けつつ noVNC から人間が介入できるようにする。
const camouOpts = await camoucat.launchOptions({
  headless: false,
  locale: ["ja-JP", "ja", "en-US"],
  humanize: true,
});

const server = await tools.createConnection({
  outputDir,
  timeouts: {
    action: 10000,
    navigation: 60000,
  },
  browser: {
    browserName: "firefox",
    isolated: false,
    userDataDir: profileDir,
    bind: "agent-camoucat",
    launchOptions: {
      ...camouOpts,
      headless: false,
      env: {
        ...process.env,
        ...(camouOpts.env || {}),
        DISPLAY: process.env.DISPLAY || ":99",
      },
    },
    contextOptions: {
      locale: "ja-JP",
      timezoneId: "Asia/Tokyo",
      viewport: { width: 1366, height: 820 },
    },
  },
});

const transport = new StdioServerTransport();
await server.connect(transport);
