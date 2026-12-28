// Wire types of the /v1 API, field for field as docs/api/openapi.yaml describes
// them. Names stay in snake_case because they are the wire's names.

/** Epoch seconds, or a Date, which the client converts. */
export type Time = number | Date;

/** The optional job keys. Durations are in seconds. */
export interface JobOptions {
  queue?: string;
  retry?: boolean | number;
  backtrace?: boolean | number;
  tags?: string[];
  dead?: boolean;
  retry_for?: number;
  retry_queue?: string;
  expires_in?: number;
  track?: boolean;
  timeout?: number;
  deadline?: number;
  encrypt?: boolean;
  /** Seconds the lock is held; `false` turns uniqueness off for this push. */
  unique_for?: number | false;
  unique_until?: "success" | "start";
  log_level?: "debug" | "info" | "warn" | "error" | "fatal" | "unknown";
  locale?: string;
  wrapped?: string;
  jid?: string;
}

/** A burst policy. Refused next to `unique_for`, and by `enqueueBulk`. */
export type Collapse =
  | { policy: "debounce"; wait: number; max_wait?: number }
  | { policy: "throttle"; slot: number };

export interface Idempotent {
  /** A resend under the same key and body replays the first response. */
  idempotencyKey?: string;
}

export interface EnqueueOptions extends JobOptions, Idempotent {
  at?: Time;
  collapse?: Collapse;
}

export interface EnqueueBulkOptions extends JobOptions, Idempotent {
  /** One time for every job, or one per entry of `args`. */
  at?: Time | Time[];
  batch_size?: number;
  spread_interval?: number;
}

/** `page` is 0-based; `count` is clamped to 1..200 and defaults to 25. */
export interface PageOptions {
  page?: number;
  count?: number;
}

/** `score` is the `at` of a listing row; it saves the server a scan. */
export interface EntryOptions {
  score?: number;
}

/** An RFC 9457 problem document, plus whatever members the problem adds. */
export interface Problem {
  type: string;
  title: string;
  status: number;
  detail?: string;
  instance?: string;
  [member: string]: unknown;
}

export interface Page {
  total: number;
  page: number;
  count: number;
}

export interface Discovery {
  api_version: string;
  wurk_version: string;
  url: string;
  read_only: boolean;
  rate_limit: { limit: number; interval_seconds: number } | null;
}

export interface StatusRecord {
  jid: string;
  state: string;
  queue: string | null;
  class: string | null;
  enqueued_at: number | null;
  started_at: number | null;
  finished_at: number | null;
  progress: number | null;
  total: number | null;
  message: string | null;
  result: unknown;
  result_truncated: boolean;
  result_withheld: boolean;
  error_class: string | null;
  error_message: string | null;
  attempt: number | null;
}

export interface QueueSummary {
  name: string;
  size: number;
  latency: number;
  paused: boolean;
}

export interface QueuePage extends QueueSummary {
  page: number;
  count: number;
  jobs: JobRecord[];
}

export interface Stats {
  processed: number;
  failed: number;
  expired: number;
  enqueued: number;
  busy: number;
  scheduled: number;
  retries: number;
  dead: number;
  processes: number;
  default_queue_latency: number;
  queues: QueueSummary[];
}

/** A field that cannot be read from the stored job is null. */
export interface JobRecord {
  jid: string | null;
  class: string | null;
  args: unknown[] | null;
  queue: string | null;
  enqueued_at: number | null;
  created_at: number | null;
}

export interface SortedEntry extends JobRecord {
  /** Pass it back as `score`. */
  at: number;
  retry_count: number | null;
  error_class: string | null;
  error_message: string | null;
  failed_at: number | null;
  retried_at: number | null;
  error_backtrace: string[] | null;
}

export interface SortedSetPage extends Page {
  name: "retry" | "schedule" | "dead";
  jobs: SortedEntry[];
}

interface BatchHeader {
  bid: string;
  total: number;
  pending: number;
  failures: number;
  created_at: number | null;
  complete_at: number | null;
  success_at: number | null;
  death_at: number | null;
  complete: boolean;
  invalidated: boolean;
  description: string | null;
  parent_bid: string | null;
  tags: string[];
  child_count: number;
}

export interface BatchSummary extends BatchHeader {
  failed_count: number;
  dead_count: number;
}

export interface Batch extends BatchHeader {
  failed_jids: string[];
  dead_jids: string[];
}

export interface FlowNode {
  index: number;
  name: string | null;
  class: string;
  queue: string;
  jid: string | null;
  bid: string | null;
  state: string;
  depends_on: number[];
  dependents: number[];
  remaining: number;
  piped: boolean;
  error: unknown;
}

export interface Flow {
  fid: string;
  state: string;
  terminal: boolean;
  total: number;
  pending: number;
  succeeded: number;
  depth: number;
  width: number;
  created_at: number | null;
  finished_at: number | null;
  failed_at: number | null;
  abandoned_at: number | null;
  dead_nodes: number[];
  nodes: FlowNode[];
}

export interface Process {
  identity: string;
  hostname: string;
  pid: number;
  tag: string | null;
  version: string | null;
  embedded: boolean;
  concurrency: number;
  queues: string[];
  weights: unknown;
  labels: string[];
  started_at: number | null;
  uptime_seconds: number | null;
  busy: number;
  rss_kb: number | null;
  rtt_us: number | null;
  beat: number;
  beat_age_seconds: number;
  stale: boolean;
  quiet: boolean;
  leader: boolean;
}

export interface Work {
  process_id: string;
  thread_id: string;
  queue: string;
  jid: string | null;
  class: string | null;
  args: unknown[] | null;
  run_at: number;
  elapsed_seconds: number;
}

export interface Swarm {
  processes: { total: number; quiet: number; stale: number };
  concurrency: number;
  busy: number;
  utilization: number;
  rss_kb: number;
  queues: string[];
  versions: string[];
  leader: unknown;
  hosts: unknown;
  slots: unknown;
  beat: unknown;
}

export interface Signalled {
  signal: string;
  signalled: string[];
  /** Embedded processes a broadcast left alone. */
  skipped: string[];
}

export interface Health {
  status: "ok" | "down";
  redis: { ok: boolean; rtt_ms: number | null };
  processes: { total: number; live: number; stale: number; quiet: number } | null;
  stale_after_seconds: number;
  /** Why the status is `down`. */
  reason?: string;
}

export interface Limiter {
  name: string;
  type: string;
  fingerprint: string;
  options: Record<string, unknown>;
  status: { used: number; limit: number; reset_at: number | null; available: boolean } | null;
}

export interface CronLoop {
  lid: string;
  schedule: string;
  class: string;
  queue: string;
  args: unknown[];
  tz: string | null;
  paused: boolean;
  last_fired_at: number | null;
  next_fire_at: number | null;
}
