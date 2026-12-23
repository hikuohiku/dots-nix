#!/usr/bin/env node
// 常駐 Chrome (CDP) に Patchright 経由で接続する MCP サーバー。
// Runtime.enable / Console.enable 漏洩を避けつつ、公式 Playwright MCP と互換のツールを提供する。
import fs from "node:fs";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);
const { program } = require("patchright-core/lib/utilsBundle");
const { tools } = require("patchright-core/lib/coreBundle");
const pkg = require("patchright-core/package.json");

const defaultCdp = process.env.AGENT_BROWSER_CDP_ENDPOINT || "http://127.0.0.1:9222";
const defaultOut = process.env.AGENT_BROWSER_OUTPUT_DIR || "/tmp/agent-browser-artifacts";
fs.mkdirSync(defaultOut, { recursive: true });

const userArgs = process.argv.slice(2);
const extraArgs = [];

if (!userArgs.some((a) => a === "--cdp-endpoint" || a.startsWith("--cdp-endpoint="))) {
  extraArgs.push("--cdp-endpoint", defaultCdp);
}
if (!userArgs.some((a) => a === "--output-dir" || a.startsWith("--output-dir="))) {
  extraArgs.push("--output-dir", defaultOut);
}
if (!userArgs.some((a) => a === "--redact-url-params" || a.startsWith("--redact-url-params="))) {
  extraArgs.push(
    "--redact-url-params",
    "access_token,code,id_token,refresh_token,token,key,secret,password,otp"
  );
}

const p = program.version(`Version ${pkg.version}`).name("Patchright MCP");
tools.decorateMCPCommand(p, pkg.version);
await p.parseAsync([process.argv[0], process.argv[1], ...extraArgs, ...userArgs]);
