// The client against a real `exe/wurk api` and Redis.
//
// Skipped unless WURK_E2E_REDIS_URL names a Redis these tests may write to. The
// URL must select a database other than 0 (`redis://host:port/<db>`), because
// DB 0 is where real data lives. The server runs under the repo's test/dummy
// bundle, which carries a web server; WURK_E2E_BUNDLE_GEMFILE names another.
//
// Nothing here reads Redis: every assertion goes back through the API, so what
// is proved is the client and the server agreeing over a real socket.
import assert from "node:assert/strict";
import { type ChildProcess, spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { createServer } from "node:net";
import type { AddressInfo } from "node:net";
import { after, afterEach, beforeEach, test } from "node:test";
import { fileURLToPath } from "node:url";
import { Client, WurkAPIError } from "../src/index.ts";

const redisUrl = process.env["WURK_E2E_REDIS_URL"] ?? "";
const database = redisUrl === "" ? 0 : Number(new URL(redisUrl).pathname.slice(1) || 0);
const skip = redisUrl === "" ? "set WURK_E2E_REDIS_URL to a throwaway Redis database" : false;
const BOOT_TIMEOUT_MS = 60_000;

const root = fileURLToPath(new URL("../../../", import.meta.url));
const token = randomBytes(16).toString("hex");
let server: ChildProcess;
let output = "";
let origin: string;
let client: Client;
let queue: string;

const freePort = (): Promise<number> => new Promise((resolve) => {
  const probe = createServer().listen(0, "127.0.0.1", () => {
    const { port } = probe.address() as AddressInfo;
    probe.close(() => { resolve(port); });
  });
});
const isRefusal = (type: string) => (error: unknown): boolean => error instanceof WurkAPIError && error.type === type;

async function boot(): Promise<void> {
  assert.notEqual(database, 0, "WURK_E2E_REDIS_URL must select a database other than 0");

  const port = await freePort();
  server = spawn("bundle", [
    "exec", "ruby", `${root}exe/wurk`, "api", "-r", fileURLToPath(new URL("e2e_app.rb", import.meta.url)),
    "--bind", "127.0.0.1", "--port", String(port),
  ], {
    env: {
      ...process.env,
      REDIS_URL: redisUrl,
      WURK_E2E_TOKEN: token,
      BUNDLE_GEMFILE: process.env["WURK_E2E_BUNDLE_GEMFILE"] ?? `${root}test/dummy/Gemfile`,
    },
  });
  server.stdout?.on("data", (chunk: Buffer) => { output += chunk.toString(); });
  server.stderr?.on("data", (chunk: Buffer) => { output += chunk.toString(); });

  origin = `http://127.0.0.1:${port}`;
  client = new Client(origin, { token });
  const deadline = Date.now() + BOOT_TIMEOUT_MS;
  while (await client.discover().then(() => false, () => true)) {
    assert.ok(server.exitCode === null && Date.now() < deadline, `wurk api did not come up:\n${output}`);
    await new Promise((resolve) => { setTimeout(resolve, 200); });
  }
}

// Awaited here, not in a `before` hook: `bun test` gives a hook 5 seconds, and
// Ruby may need longer to boot.
if (!skip) await boot();

after(async () => {
  if (skip) return;
  const exited = new Promise((resolve) => { server.once("exit", resolve); });
  server.kill("SIGTERM");
  await exited;
});

beforeEach(() => { queue = `e2e/${randomBytes(6).toString("hex")}`; });
afterEach(async () => { if (!skip) await client.clearQueue(queue); });

test("discovery names the contract", { skip }, async () => {
  const document = await client.discover();

  assert.deepEqual([document.api_version, document.url, document.read_only], ["v1", "/v1", false]);
});

test("an enqueued job is listed on its queue as sent", { skip }, async () => {
  const args = [Number.MAX_SAFE_INTEGER, "naïve", { k: [1, null] }];
  const jid = await client.enqueue("E2EWorker", args, { queue, tags: ["ts"] });
  const page = await client.queue(queue);

  assert.equal(page.size, 1);
  assert.deepEqual([page.jobs[0]?.jid, page.jobs[0]?.class, page.jobs[0]?.args], [jid, "E2EWorker", args]);
  assert.ok((await client.queues()).some(({ name }) => name === queue));
});

test("bulk enqueues one job per args array", { skip }, async () => {
  const jids = await client.enqueueBulk("E2EWorker", [[1], [2], [3]], { queue });

  assert.equal(new Set(jids).size, 3);
  assert.equal((await client.queue(queue, { count: 2 })).jobs.length, 2);
});

test("a resend under one key enqueues once", { skip }, async () => {
  const options = { queue, idempotencyKey: randomBytes(6).toString("hex") };
  const first = await client.enqueue("E2EWorker", [1], options);

  assert.equal(await client.enqueue("E2EWorker", [1], options), first);
  assert.equal((await client.queue(queue)).size, 1);
});

test("a job scheduled with a Date can be cancelled once, by its score", { skip }, async () => {
  const at = new Date(Date.now() + 3_600_000);
  const jid = await client.enqueue("E2EWorker", [], { queue, at }) ?? "";
  const row = (await client.scheduled({ count: 200 })).jobs.find((job) => job.jid === jid);

  assert.equal(row?.at, at.getTime() / 1000);
  assert.deepEqual(await client.cancelJob(jid, { score: row.at }), { jid, set: "schedule" });
  await assert.rejects(client.cancelJob(jid), isRefusal("job_not_found"));
});

test("a burst policy schedules one job", { skip }, async () => {
  const collapse = { policy: "debounce", wait: 3600 } as const;
  await client.enqueue("E2EWorker", [queue], { queue, collapse });
  await client.enqueue("E2EWorker", [queue], { queue, collapse });
  const mine = (await client.scheduled({ count: 200 })).jobs.filter((job) => job.queue === queue);

  assert.equal(mine.length, 1);
  await client.cancelJob(mine[0]?.jid ?? "");
});

test("pause and unpause report the resulting state", { skip }, async () => {
  assert.equal((await client.pauseQueue(queue)).paused, true);
  assert.equal((await client.queue(queue)).paused, true);
  assert.equal((await client.unpauseQueue(queue)).paused, false);
});

test("retrying a job that is not in the set is job_not_found", { skip }, async () => {
  await assert.rejects(client.retryRetrying("nope"), isRefusal("job_not_found"));
  await assert.rejects(client.retryDead("nope"), isRefusal("job_not_found"));
  await assert.rejects(client.jobStatus("nope"), isRefusal("job_not_found"));
});

test("the listings answer, and health says no worker is live", { skip }, async () => {
  assert.equal((await client.stats()).processes, 0);
  assert.deepEqual((await client.processes()).processes, []);
  assert.equal((await client.dead()).name, "dead");
  assert.ok(Array.isArray((await client.batches()).batches));
  assert.deepEqual([(await client.health()).status, (await client.health()).reason], ["down", "no live processes"]);
});

test("a wrong token is unauthorized", { skip }, async () => {
  await assert.rejects(new Client(origin, { token: "not-the-token" }).queues(), isRefusal("unauthorized"));
});
