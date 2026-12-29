import assert from "node:assert/strict";
import test from "node:test";

import { createBridge } from "./mcp-bridge.mjs";

test("createBridge forwards initialize, notifications, tools/list, and negotiates protocol version", async () => {
  const calls = [];
  const bridge = createBridge({
    url: "https://discord-mcp.example/mcp",
    token: "secret-tok",
    async fetchImpl(url, init) {
      calls.push({ url, headers: init.headers, body: JSON.parse(init.body) });
      const req = JSON.parse(init.body);
      if (req.method === "initialize") {
        return new Response(
          JSON.stringify({ jsonrpc: "2.0", id: req.id, result: { protocolVersion: "2025-11-25" } }),
          { status: 200 }
        );
      }
      if (req.method === "notifications/initialized") {
        return new Response(null, { status: 202 });
      }
      if (req.method === "tools/list") {
        return new Response(
          JSON.stringify({ jsonrpc: "2.0", id: req.id, result: { tools: [{ name: "list_channels" }] } }),
          { status: 200 }
        );
      }
      return new Response("upstream error", { status: 502 });
    },
  });

  const r1 = JSON.parse(await bridge(JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: {} })));
  assert.equal(r1.result.protocolVersion, "2025-11-25");
  assert.equal(calls[0].headers.Authorization, "Bearer secret-tok");
  assert.equal(calls[0].headers["MCP-Protocol-Version"], undefined);

  const r2 = await bridge(JSON.stringify({ jsonrpc: "2.0", method: "notifications/initialized" }));
  assert.equal(r2, null);
  assert.equal(calls[1].headers["MCP-Protocol-Version"], "2025-11-25");

  const r3 = JSON.parse(await bridge(JSON.stringify({ jsonrpc: "2.0", id: 2, method: "tools/list", params: {} })));
  assert.equal(r3.result.tools[0].name, "list_channels");
  assert.equal(calls[2].headers["MCP-Protocol-Version"], "2025-11-25");

  const r4 = JSON.parse(await bridge(JSON.stringify({ jsonrpc: "2.0", id: 3, method: "unknown", params: {} })));
  assert.equal(r4.id, 3);
  assert.match(r4.error.message, /HTTP 502/);
});
