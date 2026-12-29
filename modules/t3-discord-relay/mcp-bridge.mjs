#!/usr/bin/env node
/**
 * homelab の Streamable HTTP MCP サーバー（discord-mcp）を stdio MCP として中継する薄いブリッジ。
 * Bearer トークンは fnox 経由で環境変数 DISCORD_MCP_BEARER_TOKEN から受け取り、ファイルには保存しない。
 */
import fs from "node:fs";
import readline from "node:readline";
import { pathToFileURL } from "node:url";

const DEFAULT_URL = "https://discord-mcp.tailae6c2.ts.net/mcp";

export function createBridge({ url, token, fetchImpl = fetch }) {
  let negotiatedProtocolVersion = null;

  return async function forwardLine(line) {
    const trimmed = (line || "").trim();
    if (!trimmed) return null;

    let message;
    try {
      message = JSON.parse(trimmed);
    } catch {
      return JSON.stringify({
        jsonrpc: "2.0",
        id: null,
        error: { code: -32700, message: "Parse error" },
      });
    }

    const isNotification = message.id === undefined || message.id === null;
    const headers = {
      Authorization: `Bearer ${token}`,
      "Content-Type": "application/json",
      Accept: "application/json",
    };
    if (negotiatedProtocolVersion && message.method !== "initialize") {
      headers["MCP-Protocol-Version"] = negotiatedProtocolVersion;
    }

    try {
      const res = await fetchImpl(url, {
        method: "POST",
        headers,
        body: JSON.stringify(message),
      });

      if (res.status === 202 || res.status === 204 || isNotification) {
        return null;
      }

      const text = await res.text();
      if (!res.ok) {
        return JSON.stringify({
          jsonrpc: "2.0",
          id: message.id,
          error: {
            code: -32000,
            message: `Upstream MCP HTTP ${res.status}: ${text.slice(0, 300)}`,
          },
        });
      }

      const parsed = JSON.parse(text);
      if (message.method === "initialize" && parsed?.result?.protocolVersion) {
        negotiatedProtocolVersion = String(parsed.result.protocolVersion);
      }
      return JSON.stringify(parsed);
    } catch (err) {
      if (isNotification) return null;
      return JSON.stringify({
        jsonrpc: "2.0",
        id: message.id,
        error: {
          code: -32000,
          message: `Upstream MCP request failed: ${String(err)}`,
        },
      });
    }
  };
}

function main() {
  const token = (process.env.DISCORD_MCP_BEARER_TOKEN || "").trim();
  if (!token) {
    console.error("DISCORD_MCP_BEARER_TOKEN is not set");
    process.exit(1);
  }
  const url = (process.env.DISCORD_MCP_URL || DEFAULT_URL).trim();
  const forwardLine = createBridge({ url, token });

  const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
  let chain = Promise.resolve();

  rl.on("line", (line) => {
    chain = chain
      .then(() => forwardLine(line))
      .then((out) => {
        if (out !== null) {
          process.stdout.write(`${out}\n`);
        }
      })
      .catch((err) => {
        console.error(`[t3-discord-mcp] ${String(err)}`);
      });
  });

  rl.on("close", () => {
    chain.finally(() => process.exit(0));
  });
}

const isEntrypoint =
  Boolean(process.argv[1]) &&
  import.meta.url === pathToFileURL(fs.realpathSync(process.argv[1])).href;
if (isEntrypoint) {
  main();
}
