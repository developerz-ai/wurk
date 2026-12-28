/**
 * Client for the Wurk HTTP API (`/v1`): docs/api-http.md, docs/api/openapi.yaml.
 *
 * One method per API operation, over the global `fetch`, with no dependencies.
 * A job you enqueue here is the Sidekiq job hash itself, sent as JSON with
 * nothing reshaped, so a Ruby worker runs it like one pushed from Ruby.
 */
import type {
  Batch, BatchSummary, CronLoop, Discovery, EnqueueBulkOptions, EnqueueOptions, EntryOptions, Flow, Health,
  Idempotent, Limiter, Page, PageOptions, Problem, Process, QueuePage, QueueSummary, Signalled, SortedSetPage,
  Stats, StatusRecord, Swarm, Time, Work,
} from "./types.ts";

export type * from "./types.ts";

export interface ClientOptions {
  /** A token registered on the server with `config.api_token`. */
  token: string;
  /** How long one request may take before it is aborted. Default 10 seconds. */
  timeoutMs?: number;
}

/** The server refused the request. Branch on `type`, never on `detail`. */
export class WurkAPIError extends Error {
  override readonly name = "WurkAPIError";
  readonly status: number;
  /** The stable slug from docs/api-http.md#errors, or `unknown` when the answer was not a problem document. */
  readonly type: string;
  readonly detail: string;
  /** Seconds to wait before a retry, from `Retry-After`. */
  readonly retryAfter: number | undefined;
  readonly problem: Problem;

  constructor(problem: Problem, retryAfter?: number) {
    super(`${problem.status} ${problem.type}: ${problem.detail ?? problem.title}`);
    this.status = problem.status;
    this.type = problem.type;
    this.detail = problem.detail ?? "";
    this.retryAfter = retryAfter;
    this.problem = problem;
  }
}

interface Call extends Idempotent {
  query?: object;
  body?: object;
  /** A non-2xx status whose plain JSON body is still an answer. */
  alsoOk?: number;
  /** What Wurk's answer has. JSON without it came from a proxy or another app. */
  field?: string;
}

export class Client {
  readonly #base: string;
  readonly #token: string;
  readonly #timeoutMs: number;

  /** @param baseUrl scheme, host and mount prefix, without `/v1`: `https://host/wurk/api`, `http://host:7433`. */
  constructor(baseUrl: string, { token, timeoutMs = 10_000 }: ClientOptions) {
    const base = baseUrl.replace(/\/+$/, "");
    if (base.endsWith("/v1")) throw new TypeError("baseUrl must not include /v1: the client adds it");

    this.#base = `${base}/v1`;
    this.#token = token;
    this.#timeoutMs = timeoutMs;
  }

  /** Which contract this server speaks, and whether it is read-only or rate-limited. */
  discover(): Promise<Discovery> { return this.#call("GET", ""); }

  // -- produce (scope: enqueue) ----------------------------------------------

  /** Enqueues one job. Null when `unique_for` or `collapse` dropped the push. */
  async enqueue(jobClass: string, args: unknown[] = [], options: EnqueueOptions = {}): Promise<string | null> {
    const { idempotencyKey, at, ...keys } = options;
    const body = { ...keys, class: jobClass, args, at: at === undefined ? undefined : seconds(at) };
    const { jid } = await this.#call<{ jid: string | null }>("POST", "/jobs", { body, idempotencyKey, field: "jid" });
    return jid;
  }

  /** Enqueues one job per entry of `args`. Jids come back in the same order, null for a dropped push. */
  async enqueueBulk(
    jobClass: string, args: unknown[][], options: EnqueueBulkOptions = {},
  ): Promise<(string | null)[]> {
    const { idempotencyKey, at, ...keys } = options;
    const times = Array.isArray(at) ? at.map(seconds) : at === undefined ? undefined : seconds(at);
    const body = { ...keys, class: jobClass, args, at: times };
    const { jids } = await this.#call<{ jids: (string | null)[] }>(
      "POST", "/jobs/bulk", { body, idempotencyKey, field: "jids" },
    );
    return jids;
  }

  // -- observe (scope: read) -------------------------------------------------

  /** Status of a job whose class sets `track: true`; any other jid is `job_not_found`. */
  jobStatus(jid: string): Promise<StatusRecord> { return this.#call("GET", `/jobs/${segment(jid)}`); }

  stats(): Promise<Stats> { return this.#call("GET", "/stats"); }

  async queues(): Promise<QueueSummary[]> {
    return (await this.#call<{ queues: QueueSummary[] }>("GET", "/queues", { field: "queues" })).queues;
  }

  /** One queue's gauges and a page of the jobs waiting in it. */
  queue(name: string, query: PageOptions = {}): Promise<QueuePage> {
    return this.#call("GET", `/queues/${segment(name)}`, { query });
  }

  retries(query: PageOptions = {}): Promise<SortedSetPage> { return this.#call("GET", "/retries", { query }); }
  scheduled(query: PageOptions = {}): Promise<SortedSetPage> { return this.#call("GET", "/scheduled", { query }); }
  dead(query: PageOptions = {}): Promise<SortedSetPage> { return this.#call("GET", "/dead", { query }); }

  batches(query: PageOptions = {}): Promise<Page & { batches: BatchSummary[] }> {
    return this.#call("GET", "/batches", { query });
  }
  batch(bid: string): Promise<Batch> { return this.#call("GET", `/batches/${segment(bid)}`); }
  flow(fid: string): Promise<Flow> { return this.#call("GET", `/flows/${segment(fid)}`); }

  swarm(): Promise<Swarm> { return this.#call("GET", "/swarm"); }
  processes(query: PageOptions = {}): Promise<Page & { processes: Process[] }> {
    return this.#call("GET", "/processes", { query });
  }
  process(identity: string): Promise<{ process: Process; work: Work[] }> {
    return this.#call("GET", `/processes/${segment(identity)}`);
  }
  busy(query: PageOptions = {}): Promise<Page & { jobs: Work[] }> { return this.#call("GET", "/busy", { query }); }

  /** Resolves for an unhealthy fleet too: read `status`, which is `down` when the server answered 503. */
  health(): Promise<Health> { return this.#call("GET", "/health", { alsoOk: 503 }); }

  limiters(query: PageOptions & { filter?: string } = {}): Promise<Page & { limiters: Limiter[] }> {
    return this.#call("GET", "/limiters", { query });
  }
  cron(query: PageOptions = {}): Promise<Page & { cron: CronLoop[] }> { return this.#call("GET", "/cron", { query }); }

  // -- operate (scope: admin) ------------------------------------------------

  /** Removes a job that has not run yet from the schedule or retry set. Does not stop a running job. */
  cancelJob(jid: string, query: EntryOptions = {}): Promise<{ jid: string; set: "schedule" | "retry" }> {
    return this.#call("DELETE", `/jobs/${segment(jid)}`, { query });
  }

  pauseQueue(name: string): Promise<{ name: string; paused: boolean }> {
    return this.#call("POST", `/queues/${segment(name)}/pause`);
  }
  unpauseQueue(name: string): Promise<{ name: string; paused: boolean }> {
    return this.#call("POST", `/queues/${segment(name)}/unpause`);
  }
  /** Deletes every job waiting in the queue. Without a key, a resend also clears jobs enqueued in between. */
  clearQueue(name: string, { idempotencyKey }: Idempotent = {}): Promise<{ name: string; cleared: true }> {
    return this.#call("POST", `/queues/${segment(name)}/clear`, { idempotencyKey });
  }

  /** Puts a retrying job back on its queue now. */
  retryRetrying(jid: string, options: EntryOptions & Idempotent = {}): Promise<Requeued> {
    return this.#requeue("retries", jid, options);
  }
  /** Puts a dead job back on its queue. */
  retryDead(jid: string, options: EntryOptions & Idempotent = {}): Promise<Requeued> {
    return this.#requeue("dead", jid, options);
  }

  /** Asks one process, or `all`, to stop fetching. Applied on its next heartbeat. */
  quietProcess(identity: string): Promise<Signalled> {
    return this.#call("POST", `/processes/${segment(identity)}/quiet`);
  }
  /** Asks one process, or `all`, to finish its jobs and exit. Applied on its next heartbeat. */
  stopProcess(identity: string): Promise<Signalled> {
    return this.#call("POST", `/processes/${segment(identity)}/stop`);
  }

  // -- transport -------------------------------------------------------------

  #requeue(set: "retries" | "dead", jid: string, options: EntryOptions & Idempotent): Promise<Requeued> {
    const { idempotencyKey, ...query } = options;
    return this.#call("POST", `/${set}/${segment(jid)}/retry`, { query, idempotencyKey });
  }

  async #call<T>(method: string, path: string, call: Call = {}): Promise<T> {
    const { query, body, idempotencyKey, alsoOk, field = "" } = call;
    const headers: Record<string, string> = { accept: "application/json", authorization: `Bearer ${this.#token}` };
    if (body !== undefined) headers["content-type"] = "application/json";
    if (idempotencyKey !== undefined) headers["idempotency-key"] = idempotencyKey;

    const response = await fetch(`${this.#base}${path}${queryString(query)}`, {
      method,
      headers,
      body: body === undefined ? undefined : JSON.stringify(body, refuseLossyValues),
      // Followed, a 301 or 302 would turn a POST into a GET and lose the job.
      redirect: "manual",
      signal: AbortSignal.timeout(this.#timeoutMs),
    });
    const text = await response.text();
    const answer = response.ok || response.status === alsoOk;
    const json = parse(text);
    const complete = isObject(json) && (field === "" || field in json);
    if (answer && complete && !isProblem(response)) return json as T;

    throw new WurkAPIError(problemFrom(response, json, text), retryAfter(response));
  }
}

export interface Requeued {
  jid: string;
  set: "retry" | "dead";
  queue: string;
}

/** One path segment: a queue name may hold `/`, `?` or `#`. The server unescapes per segment. */
const segment = (value: string): string => encodeURIComponent(value);

const seconds = (time: Time): number => (time instanceof Date ? time.getTime() / 1000 : time);

function queryString(query: object = {}): string {
  const present = Object.entries(query).filter(([, value]) => value !== undefined);
  return present.length === 0 ? "" : `?${new URLSearchParams(present.map(([key, value]) => [key, String(value)]))}`;
}

/**
 * JSON.stringify writes NaN, Infinity and an undefined array entry as null, so
 * the worker would run with a nil nobody sent. Fail where the value is instead.
 */
function refuseLossyValues(this: unknown, key: string, value: unknown): unknown {
  if (typeof value === "number" && !Number.isFinite(value)) throw new TypeError(`${key}: ${value} is not valid JSON`);
  if (value === undefined && Array.isArray(this)) throw new TypeError(`array entry ${key} is undefined`);
  return value;
}

function parse(text: string): unknown {
  try {
    return JSON.parse(text);
  } catch {
    return undefined;
  }
}

const isObject = (value: unknown): value is object => typeof value === "object" && value !== null;

const isProblem = (response: Response): boolean =>
  (response.headers.get("content-type") ?? "").startsWith("application/problem+json");

/** A proxy's HTML error page, a redirect, or a 200 from something that is not Wurk gets the type `unknown`. */
function problemFrom(response: Response, json: unknown, text: string): Problem {
  if (isProblem(response) && isObject(json)) return json as Problem;

  const location = response.headers.get("location");
  const detail = location ? `redirected to ${location}` : text.slice(0, 200);
  return { type: "unknown", title: "Not a Wurk API response", status: response.status, detail };
}

/** Wurk sends whole seconds. A proxy may send an HTTP date instead. */
function retryAfter(response: Response): number | undefined {
  const header = response.headers.get("retry-after") ?? "";
  return /^\d+$/.test(header) ? Number(header) : undefined;
}
