# wurk-client (TypeScript)

A client for the [Wurk](https://github.com/developerz-ai/wurk) HTTP API (`/v1`): enqueue
jobs and inspect queues from any runtime with `fetch`. It has no dependencies and is tested
on bun and Node. One method per API operation, typed from
[the OpenAPI contract](https://github.com/developerz-ai/wurk/blob/main/docs/api/openapi.yaml);
the routes and scopes are explained in
[docs/api-http.md](https://github.com/developerz-ai/wurk/blob/main/docs/api-http.md).

It is not on npm yet. Build and install it from a checkout:

```bash
cd clients/typescript && bun install && bun pm pack   # writes wurk-client-0.1.0.tgz
bun add ./path/to/wurk-client-0.1.0.tgz               # or: npm install, in your project
```

## Usage

```ts
import { Client } from "wurk-client";

// The mount prefix, without /v1: the client adds it.
const wurk = new Client("https://jobs.example.com/wurk/api", { token: process.env.WURK_API_TOKEN! });

// Enqueue one job: the Ruby class to run, its arguments, its options.
const jid = await wurk.enqueue("HardWorker", [1, "two"], { queue: "default", retry: 5 });

// Later: a Date, or epoch seconds.
await wurk.enqueue("Reminder", [42], { at: new Date(Date.now() + 60_000) });

// Many at once: one job per inner array, jids in the same order.
const jids = await wurk.enqueueBulk("HardWorker", [[1], [2], [3]]);

// A tracked job's state, progress and result (its class must set `track: true`).
const record = await wurk.jobStatus(jid!);

// Observe.
await wurk.queues();                          // name, size, latency, paused
await wurk.queue("default", { count: 50 });   // one queue and a page of its jobs
await wurk.stats();                           // processed, failed, enqueued, …

// Operate (needs an admin token).
await wurk.cancelJob(jid!);
await wurk.pauseQueue("default");
```

`enqueue` resolves to `null` when the server dropped the push because of `unique_for` or
`collapse`. Job options keep the wire's snake_case names, and a name Wurk does not know is
a compile error.

The other methods: `discover`, `retries`, `scheduled`, `dead`, `batches`, `batch`, `flow`,
`swarm`, `processes`, `process`, `busy`, `health`, `limiters`, `cron`, `unpauseQueue`,
`clearQueue`, `retryRetrying`, `retryDead`, `quietProcess`, `stopProcess`.

### Resending safely

When a connection drops you cannot tell a lost request from a lost answer. Send a key, and
a resend replays the first answer instead of enqueuing twice:

```ts
await wurk.enqueue("ChargeCard", [orderId], { idempotencyKey: `charge-${orderId}` });
```

### Errors

A refusal rejects with `WurkAPIError`. Branch on `type`, the stable slug from
[the error table](https://github.com/developerz-ai/wurk/blob/main/docs/api-http.md#errors),
never on `detail`:

```ts
import { WurkAPIError } from "wurk-client";

try {
  await wurk.jobStatus(jid);
} catch (error) {
  if (error instanceof WurkAPIError && error.type === "job_not_found") return null;
  throw error;
}
```

`error.retryAfter` is the number of seconds to wait when the server said so. An answer that
did not come from Wurk (a proxy's error page, a redirect, a wrong base URL) has the type
`unknown`. A network failure keeps `fetch`'s own error, and a request that takes longer than
`timeoutMs` (10 seconds by default) rejects with a `TimeoutError`.

### Two JavaScript limits

- **Integers above 2^53** lose precision before they reach the client. Send such ids as strings.
- **`NaN`, `Infinity` and an `undefined` array entry** in `args` would become `null` in JSON.
  The client throws a `TypeError` instead of enqueuing a job with a missing argument. An object
  property that is `undefined` is left out, as `JSON.stringify` always does.

## Development

```bash
bun install
bun run typecheck
bun test             # unit tests; `bun run test:node` runs the same files on Node
```

The end-to-end tests run against a real `wurk api` and are skipped unless
`WURK_E2E_REDIS_URL` names a Redis database they may write to, never database 0. They need
Ruby and the repo's `test/dummy` bundle:

```bash
(cd ../../test/dummy && bundle install)
WURK_E2E_REDIS_URL="$(../../bin/redis up)/3" bun test
```
