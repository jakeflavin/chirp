#!/usr/bin/env node
// Plays an AI agent for Scripts/e2e.sh (ONLY=agents): starts chirp-mcp, says hello as MCP clients do, sends each
// request in turn and waits for its answer, then prints every answer as one line of JSON. Progress notifications
// are printed too, so the checks can see them.
//
// Usage: node Scripts/mcp-check.mjs <path to chirp-mcp> <data dir> '<JSON list of [method, params]>'
// Example: node Scripts/mcp-check.mjs .../chirp-mcp /tmp/x/data '[["tools/call", {"name": "search", "arguments": {"query": "budget"}}]]'

import { spawn } from "node:child_process";
import readline from "node:readline";

const [relay, dataDir, list] = process.argv.slice(2);
if (!relay || !dataDir || !list) {
  console.error("usage: mcp-check.mjs <chirp-mcp> <data dir> '<[[method, params], ...]>'");
  process.exit(2);
}
const requests = JSON.parse(list);
const child = spawn(relay, ["--data-dir", dataDir], { stdio: ["pipe", "pipe", "inherit"] });
const lines = readline.createInterface({ input: child.stdout });
const waiting = new Map();
let nextID = 1;

lines.on("line", (line) => {
  if (!line.trim()) return;
  const message = JSON.parse(line);
  if (message.method) {
    console.log(JSON.stringify(message));
    return;
  }
  const done = waiting.get(message.id);
  if (done) {
    waiting.delete(message.id);
    done(message);
  }
});

function send(method, params, notification = false) {
  const message = { jsonrpc: "2.0", method, params };
  if (notification) {
    child.stdin.write(JSON.stringify(message) + "\n");
    return Promise.resolve(null);
  }
  const id = nextID++;
  message.id = id;
  return new Promise((resolve) => {
    waiting.set(id, resolve);
    child.stdin.write(JSON.stringify(message) + "\n");
  });
}

const timeout = setTimeout(() => {
  console.log(JSON.stringify({ timedOut: true }));
  process.exit(1);
}, Number(process.env.MCP_CHECK_TIMEOUT ?? 240) * 1000);

const hello = await send("initialize", {
  protocolVersion: "2025-11-25",
  capabilities: {},
  clientInfo: { name: "chirp-e2e", version: "1" },
});
console.log(JSON.stringify(hello));
if (!hello.error) await send("notifications/initialized", {}, true);
for (const [method, params] of requests) {
  if (hello.error) break;
  let answer = await send(method, params);
  // A long call hands back a job: follow it with get_job, as an agent would, and print the finished answer.
  let job = answer.result?.structuredContent?.job;
  while (job && ["waiting", "running"].includes(answer.result?.structuredContent?.state)) {
    await new Promise((r) => setTimeout(r, 2000));
    answer = await send("tools/call", { name: "get_job", arguments: { job } });
  }
  console.log(JSON.stringify(answer));
}
clearTimeout(timeout);
child.stdin.end();
child.kill();
process.exit(0);
