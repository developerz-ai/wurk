// The client against a stub HTTP server: what it sends, and what it makes of
// each kind of answer. test/e2e.test.ts runs it against a real `wurk api`.
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createServer, type IncomingHttpHeaders, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { after, before, beforeEach, test } from "node:test";
import { parse } from "yaml";
import { Client, WurkAPIError } from "../src/index.ts";

interface Seen { method: string; url: string; headers: IncomingHttpHeaders; body: string }
interface Answer { status: number; type?: string; headers?: Record<string, string>; body: string; delayMs?: number }

const TOKEN = "a-token-of-twenty-chars";
let server: Server;
let origin: string;
let client: Client;
let seen: Seen[];
let answer: Answer;

const json = (value: unknown, status = 200): Answer => ({ status, body: JSON.stringify(value) });
const problem = (status: number, type: string, headers: Record<string, string> = {}): Answer => ({
  status, headers, type: "application/problem+json", body: JSON.stringify({ type, title: type, status, detail: "why" }),
});
const last = (): Seen => {
  const request = seen.at(-1);
  assert.ok(request, "no request reached the server");
  return request;
};
const sentBody = (): unknown => JSON.parse(last().body);
const failure = async (call: Promise<unknown>): Promise<WurkAPIError> => {
  const error = await call.then(() => undefined, (reason: unknown) => reason);
  assert.ok(error instanceof WurkAPIError, `expected a WurkAPIError, got ${String(error)}`);
  return error;
};

before(async () => {
  server = createServer((request, response) => {
    let body = "";
    request.on("data", (chunk: Buffer) => { body += chunk.toString(); });
    request.on("end", () => {
      seen.push({ method: request.method ?? "", url: request.url ?? "", headers: request.headers, body });
      const { status, type = "application/json", headers = {}, body: text, delayMs = 0 } = answer;
      setTimeout(() => {
        response.writeHead(status, { "content-type": type, ...headers });
        response.end(text);
      }, delayMs);
    });
  });
  await new Promise<void>((resolve) => { server.listen(0, "127.0.0.1", resolve); });
  origin = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
});

after(() => {
  server.closeAllConnections();
  server.close();
});

beforeEach(() => {
  seen = [];
  answer = json({ jid: null, jids: [], queues: [] });
  client = new Client(`${origin}/wurk/api/`, { token: TOKEN });
});

test("enqueue sends the job hash with nothing reshaped", async () => {
  answer = json({ jid: "abc" }, 201);

  const jid = await client.enqueue("Billing::Charge", [1, "naïve", { k: [null] }], { queue: "critical", retry: 5 });

  assert.equal(jid, "abc");
  assert.equal(last().method, "POST");
  assert.equal(last().url, "/wurk/api/v1/jobs");
  assert.equal(last().headers.authorization, `Bearer ${TOKEN}`);
  assert.equal(last().headers["idempotency-key"], undefined);
  assert.deepEqual(sentBody(), {
    class: "Billing::Charge", args: [1, "naïve", { k: [null] }], queue: "critical", retry: 5,
  });
});

test("a dropped push is null, not an error", async () => {
  answer = json({ jid: null });

  assert.equal(await client.enqueue("Digest", [], { collapse: { policy: "debounce", wait: 5 } }), null);
});

test("a Date becomes epoch seconds, alone and per job", async () => {
  const at = new Date("2030-01-01T00:00:00.500Z");
  await client.enqueue("Later", [], { at });

  assert.deepEqual(sentBody(), { class: "Later", args: [], at: 1893456000.5 });

  answer = json({ jids: ["a", "b"] }, 201);
  await client.enqueueBulk("Later", [[1], [2]], { at: [at, 1893456001] });

  assert.deepEqual(sentBody(), { class: "Later", args: [[1], [2]], at: [1893456000.5, 1893456001] });
});

test("the idempotency key travels as a header, never in the job", async () => {
  await client.enqueue("Once", [], { idempotencyKey: "order-42" });

  assert.equal(last().headers["idempotency-key"], "order-42");
  assert.deepEqual(sentBody(), { class: "Once", args: [] });

  await client.retryDead("abc", { idempotencyKey: "again", score: 1.5 });

  assert.equal(last().headers["idempotency-key"], "again");
  assert.equal(last().url, "/wurk/api/v1/dead/abc/retry?score=1.5");
});

test("a value JSON would silently turn into null is refused before the request", async () => {
  await assert.rejects(client.enqueue("Job", [Number.NaN]), TypeError);
  await assert.rejects(client.enqueue("Job", [undefined]), /array entry 0 is undefined/);
  await assert.rejects(client.enqueue("Job", [{ deep: [1, undefined] }]), TypeError);
  await assert.rejects(client.enqueue("Job", [], { at: new Date("nonsense") }), TypeError);

  assert.equal(seen.length, 0);
});

test("names are encoded as one path segment and unset query keys are left out", async () => {
  await client.queue("a/b?c#d", { page: 2 });

  assert.equal(last().url, "/wurk/api/v1/queues/a%2Fb%3Fc%23d?page=2");
});

test("a problem document becomes a typed error", async () => {
  answer = problem(404, "job_not_found");
  const error = await failure(client.jobStatus("abc"));

  assert.deepEqual([error.status, error.type, error.detail, error.retryAfter], [404, "job_not_found", "why", undefined]);
  assert.equal(error.problem.title, "job_not_found");
  assert.ok(!JSON.stringify(error).includes(TOKEN) && !error.message.includes(TOKEN));
});

test("a refusal that says when to come back carries retryAfter", async () => {
  answer = problem(429, "rate_limited", { "retry-after": "7" });

  assert.equal((await failure(client.stats())).retryAfter, 7);
});

test("a Retry-After that is not a number of seconds leaves retryAfter undefined", async () => {
  for (const value of ["Wed, 23 Dec 2026 18:00:00 GMT", "", "-1", "soon"]) {
    answer = problem(503, "unavailable", { "retry-after": value });

    assert.equal((await failure(client.stats())).retryAfter, undefined, value);
  }
});

test("an undefined object property is left out, as JSON.stringify does", async () => {
  await client.enqueue("Job", [{ a: undefined, b: 1 }]);

  assert.deepEqual(JSON.parse(last().body).args, [{ b: 1 }]);
});

test("an answer that is not Wurk's is an error, whatever its status", async () => {
  for (const status of [200, 502]) {
    answer = { status, type: "text/html", body: "<html>not here</html>" };
    const error = await failure(client.stats());

    assert.deepEqual([error.status, error.type, error.detail], [status, "unknown", "<html>not here</html>"]);
  }
});

test("JSON without the field that was asked for is not Wurk's answer", async () => {
  answer = { status: 200, body: '{"ok":true}' };
  for (const call of [() => client.enqueue("Job"), () => client.enqueueBulk("Job", [[1]]), () => client.queues()]) {
    const error = await failure(call());

    assert.deepEqual([error.status, error.type, error.detail], [200, "unknown", '{"ok":true}']);
  }
});

test("a redirect is reported, not followed", async () => {
  answer = { status: 301, headers: { location: `${origin}/elsewhere` }, body: "" };
  const error = await failure(client.enqueue("Job"));

  assert.equal(error.detail, `redirected to ${origin}/elsewhere`);
  assert.equal(seen.length, 1);
});

test("health resolves for a fleet that is down and still throws for a refusal", async () => {
  answer = json({ status: "down", redis: { ok: true, rtt_ms: 1 }, processes: null, reason: "no live processes" }, 503);

  assert.equal((await client.health()).status, "down");

  answer = problem(503, "redis_unavailable");

  assert.equal((await failure(client.health())).type, "redis_unavailable");
});

test("a request that outlives timeoutMs is aborted", async () => {
  answer = { ...json({}), delayMs: 500 };
  const impatient = new Client(origin, { token: TOKEN, timeoutMs: 50 });

  await assert.rejects(impatient.stats(), { name: "TimeoutError" });
});

test("a base URL that already ends in /v1 is refused", () => {
  assert.throws(() => new Client(`${origin}/v1/`, { token: TOKEN }), /must not include \/v1/);
});

// docs/api/openapi.yaml is held to the server's routes by
// test/unit/api_openapi_parity_test.rb; this holds the client to that file.
test("every operation in the OpenAPI contract is a method that sends its verb and path", async () => {
  type Operation = { operationId: string };
  const spec = parse(readFileSync(new URL("../../../docs/api/openapi.yaml", import.meta.url), "utf8")) as {
    paths: Record<string, Record<string, Operation>>;
  };
  const operations = Object.entries(spec.paths).flatMap(([path, item]) =>
    ["get", "post", "delete"].filter((verb) => verb in item)
      .map((verb) => ({ id: item[verb]?.operationId ?? "", verb: verb.toUpperCase(), path })));

  assert.ok(operations.length > 20, `read only ${operations.length} operations`);
  for (const { id, verb, path } of operations) {
    const method = (client as unknown as Record<string, ((...args: unknown[]) => Promise<unknown>) | undefined>)[id];
    assert.ok(method, `Client has no ${id}() for ${verb} ${path}`);
    answer = json({ jid: null, jids: [], queues: [] });
    await (path.includes("{") ? method.call(client, "x") : id.startsWith("enqueue") ? method.call(client, "Job", []) : method.call(client));

    assert.equal(last().method, verb, id);
    assert.equal(last().url, `/wurk/api/v1${path === "/" ? "" : path.replace(/\{\w+\}/, "x")}`, id);
  }
});
