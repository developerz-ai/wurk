# Middleware

Wurk runs every enqueue and every job execution through an ordered chain of
middleware. There are two chains, and they are completely separate:

| Chain | Runs in | Wraps | Registered on |
|---|---|---|---|
| **Client** | whatever process calls `perform_async` (web, console, another worker) | the Redis write in `Wurk::Client#push` | `config.client_middleware` |
| **Server** | the worker process | `instance.perform(*args)` in `Wurk::Processor` | `config.server_middleware` |

Both chains are `Wurk::Middleware::Chain` instances with an identical
manipulation API. The middleware contract is Sidekiq's, unchanged: an existing
`Sidekiq.configure_server { |c| c.server_middleware.add … }` initializer keeps
working on the one-line gem swap, because `Sidekiq::Middleware`,
`Sidekiq::ServerMiddleware`, and `Sidekiq::ClientMiddleware` are aliases of the
`Wurk::*` constants.

---

## The two `call` signatures

**They differ by one argument.** Client middleware takes four; server
middleware takes three. Getting this wrong is the most common authoring bug.

### Client middleware

```ruby
# config/initializers/wurk.rb
class MyClientMiddleware
  include Wurk::Middleware::ClientMiddleware

  def call(job_class, job, queue, redis_pool)
    yield
  end
end
```

- `job_class` — the job class **as the caller gave it**, as in Sidekiq: a Class
  from `perform_async`, a String from `Sidekiq::Client.push('class' => 'MyJob', …)`
  and when a scheduled job moves to its queue. When you need the name, use
  `job['class']`, which is always a String.
- `job` — the normalized job hash, string keys, mutable. Anything you write
  here is what lands in Redis.
- `queue` — the queue name String (already stringified and validated
  non-empty).
- `redis_pool` — the pool the push will use.

**The return value decides whether the push happens.** `Wurk::Client#push`
does:

```ruby
payload = invoke_chain(item['class'], normed) { normed }
return nil unless payload
```

So `yield`'s value must be returned for the push to proceed. Returning `nil` or
`false` **halts the push** — the job is silently dropped and `perform_async`
returns `nil` instead of a jid. In `push_bulk`, a halted job contributes a `nil`
entry to the returned jid array. `Wurk::Unique::ClientMiddleware` uses exactly
this to drop duplicates.

### Server middleware

```ruby
# config/initializers/wurk.rb
class MyServerMiddleware
  include Wurk::Middleware::ServerMiddleware

  def call(job_instance, job, queue)
    yield
  end
end
```

- `job_instance` — the **instantiated** worker, with `jid` (and `bid` when
  batched) already assigned. Not the class.
- `job` — the parsed job hash.
- `queue` — the queue name String.

There is no fourth argument and no `redis_pool` parameter — reach for the pool
through the `redis_pool` / `redis` helpers the mixin gives you (below).

A server middleware that returns without yielding **skips `perform`** without
raising. The processor sees a clean exit and acks the unit of work.
`Wurk::Middleware::Expiry` does this.

### The mixin

`include Wurk::Middleware::ServerMiddleware` (or `ClientMiddleware` — they are
the same module; `ClientMiddleware = ServerMiddleware`) gives you:

| Method | Returns |
|---|---|
| `config` / `config=` | the bound `Wurk::Configuration` or `Wurk::Capsule` |
| `redis_pool` | `config.redis_pool` |
| `redis(&)` | `config.redis(&)` — checkout + yield a connection |
| `logger` | `config.logger` |

`config=` is assigned by the chain at instantiation time (`Entry#make_new`),
only if the instance responds to it. The chain captures the config (or
capsule) at registration and `copy_for` rebinds duplicated entries to the
capsule, so middleware always resolve the capsule they run under. Including
the mixin is the supported way to get it.

---

## Registering middleware

### Where to register

Register at **boot**, from an initializer, before swarm preparation and fork.
The boot order is:

1. Host app boots; `config/initializers/*` run — this is where you register.
2. The railtie's boot initializer runs, after your `after_initialize` hooks.
3. The swarm closes parent-side Redis/DB sockets.
4. In the parent, `Configuration#prepare_for_fork!` calls each capsule's
   `prepare_shared!`, materializing its middleware chains and refreshing its
   server copy with newly registered global classes.
5. The swarm forks N children, which inherit those prepared chains.
6. Each child reconnects, completes capsule preparation, and starts fetching.

**Late global server registration does not update a running worker's server
chain.** The processor uses its capsule's prepared copy, not the mutable global
`config.server_middleware`. Calling `add`, `prepend`, `insert_before`, or
`insert_after` on the global server chain warns when a prepared capsule snapshot
in the current process lacks the registered middleware. The warning identifies
the middleware class and affected capsules. Registration still succeeds on the
global chain, but existing worker snapshots remain unchanged: invoking an
affected worker's chain will not execute the added middleware.

Register global server middleware in an initializer **before worker boot and
preparation**, then **restart workers** to pick up the corrected configuration.
The warning is diagnostic only: it does not install middleware into existing
workers, discover snapshots in other processes, or synchronize other processes.
Registering from inside a job body therefore does not update that worker's
execution chain, let alone its siblings.

An early capsule copy is not yet a final worker snapshot: preparation refreshes
it with newly registered global classes (see [Capsules](#capsules)). Registering
before preparation remains supported and does not trigger this warning. The
diagnostic applies only to the global server chain, not global client chains,
standalone `Wurk::Middleware::Chain` instances, or capsule-local live chains.
Copies made with `dup` or `copy_for` do not inherit the global server diagnostic.
A capsule-local registration changes that capsule's chain in the current process;
it does not update other capsules or processes.

Client middleware differs: by default, `Wurk::Client.new` keeps a reference to
`config.client_middleware`, not a snapshot. Mutating that live chain can affect
subsequent enqueues using it in the same process, including clients already
constructed with it. It does not propagate across forks or update already-copied
capsule chains or independent custom client chains. Register both kinds of
middleware at boot rather than relying on runtime mutation.

The fork-safety rule follows from the same place: the chain stores a **klass
plus constructor args**, not a live instance, and `Chain#retrieve` builds a
fresh instance per job. So middleware never carries a Redis connection, a file
handle, or any other fork-hostile state across the fork boundary — provided you
don't open one in `initialize`. Open connections lazily inside `call`, or use
`redis_pool`, which resolves through the per-fork pool.

### `configure_server` vs `configure_client`

Both blocks yield the same global `Wurk::Configuration`; the difference is a
gate on `config.server?`:

```ruby
def configure_server(&block)
  return unless block
  return run_server_block(block) if server?  # block.call(self), noting it ran

  @deferred_server_blocks << block
  return if @configure_server_skip_warned

  @configure_server_skip_warned = true
  logger.debug { 'configure_server block skipped: server? is false' }
  nil
end

def configure_client
  return unless block_given?
  return yield self if !server? || @options[:client_in_server]
  return if @configure_client_skip_warned

  @configure_client_skip_warned = true
  logger.debug { 'configure_client block skipped: server? is true and client_in_server is false or nil' }
  nil
end
```

A skipped `configure_client` block is never yielded. A skipped `configure_server`
block is kept and runs if the process later enters server mode: gems call it at
load time, which under the railtie comes before the server-mode initializer. The
skip logs one DEBUG line naming the gate and the condition that failed (`server? is false`, or `server? is true and
client_in_server is false or nil`), once per gate per `Wurk::Configuration`
instance, as Sidekiq skips both silently. A worker that boots with a
`configure_client` block but no `configure_server` block gets one boot WARN,
since its server middleware is likely in the wrong block. A call the gate allows
logs nothing and returns whatever the block returned.

`client_in_server` covers a process that is both server and client: the railtie
sets it whenever a Rails web process boots the swarm
(`Wurk::RailsBoot.enter_server_mode_if_serving`, `lib/wurk/rails_boot.rb:33`),
because that process's request-path enqueues are client work. Set
`config[:client_in_server] = true` for the same behavior elsewhere.

So:

```ruby
# config/initializers/wurk.rb
Sidekiq.configure_server do |config|
  config.server_middleware do |chain|
    chain.add MyServerMiddleware
  end
  config.client_middleware do |chain|
    chain.add MyClientMiddleware   # jobs enqueued *from* jobs
  end
end

Sidekiq.configure_client do |config|
  config.client_middleware do |chain|
    chain.add MyClientMiddleware   # web/console enqueues
  end
end
```

Client middleware you want on **both** sides must be registered in both blocks,
or outside either block entirely (a bare
`Wurk.configuration.client_middleware.add …` always runs).

Server mode is entered *before* `config/initializers` load — the railtie's
`wurk.server_mode` initializer calls `Wurk.enter_server_mode`, and the
standalone CLI does the same before booting the app. That ordering is
load-bearing: if it were reversed, every `configure_server` block would be
skipped (logged once at DEBUG) and your server middleware would never register.

Both chain readers accept a block *or* return the chain, so
`config.server_middleware.add(X)` and `config.server_middleware { |c| c.add X }`
are equivalent.

### The chain API

Every method is available on both chains:

| Method | Effect |
|---|---|
| `add(klass, *args)` | Remove any existing entry for `klass`, then **append**. Appended = innermost. Exception: a class that declares an `outer_of` anchor is placed **before** the first registered anchor instead of at the tail. |
| `prepend(klass, *args)` | Remove any existing entry, then insert at index 0 = **outermost**. |
| `insert_before(oldklass, newklass, *args)` | Move/insert `newklass` immediately before `oldklass`. If `oldklass` isn't registered, falls back to index 0. |
| `insert_after(oldklass, newklass, *args)` | Move/insert `newklass` immediately after `oldklass`. If `oldklass` isn't registered, falls back to the end. |
| `remove(klass)` | Delete every entry for `klass`. |
| `exists?(klass)` / `include?(klass)` | Membership test. |
| `empty?` | No entries. |
| `clear` | Drop everything, including the built-ins. |
| `entries` | The raw `Entry` array (`entry.klass` is the registered class). |
| `each` / any `Enumerable` method | Iterate entries. |
| `retrieve` | Build a fresh instance per entry. Called once per job. |
| `invoke(*args, &block)` | Walk the chain around `block`. |
| `copy_for(capsule)` | Duplicate the chain bound to a capsule. |

`*args` are passed straight to `klass.new`, which is how parameterized
middleware works:

```ruby
chain.add MyMiddleware, { threshold: 500 }
# → MyMiddleware.new({ threshold: 500 }) per job
```

The Hash arrives as one positional argument, as in Sidekiq. Take it as
`def initialize(options)`: with keyword arguments every job raises `ArgumentError`.

**Ordering:** entry 0 is outermost. `add` appends (unless the class declares
an `outer_of` anchor — see below), so a later `add` sits *inside* an earlier
one and runs closer to `perform`. `prepend` puts you outermost — use it when
you must see exceptions that inner middleware would otherwise swallow (that's
why `InterruptHandler` prepends).

#### Ordering anchors: `outer_of`

A middleware class MAY declare an **ordering anchor**: a class method
`outer_of` returning the Array of the classes that middleware must stay
**outside** of.

```ruby
class MyServerMiddleware
  include Wurk::Middleware::ServerMiddleware

  def self.outer_of
    [Wurk::Middleware::Expiry]
  end
end
```

`Chain#add` consults it:

- If one of the named anchors is **registered**, the entry is placed **before
  the first registered anchor** instead of at the tail.
- If the class is **already registered** at an index before that anchor, it
  **keeps that index** — only its constructor args are refreshed. Moving it
  would be a relocation the caller did not ask for.
- With **no anchor registered**, `add` behaves exactly as before: remove the
  old entry, append the new one at the tail.

A class that declares no `outer_of` **always** appends. That is Sidekiq's
documented behaviour — "`add(klass, *args)` appends (removes existing first)"
(spec §10.1) — and it is unchanged. The anchor is an opt-in *for the class that
declares it*: it constrains that class's own registration and nothing else.

`prepend`, `insert_before`, `insert_after` and `remove` are untouched: they
still relocate middleware deliberately, exactly as before. A host that wants a
middleware outside an anchored one still gets there with `prepend` or
`insert_before`.

The anchors are resolved when `add` runs, not when the declaring class is
loaded — so an anchor may name a constant that is loaded later. Wurk's own
batch middleware names `Wurk::Middleware::Expiry`, which is loaded after it.

`invoke` raises `ArgumentError` without a block, and short-circuits to a plain
`yield` when the chain is empty.

### Capsules

Capsules get their own chains via `copy_for`, which duplicates the entries array
and rebinds `@config` to the capsule — so `redis_pool` / `logger` inside
middleware resolve against that capsule, not the global config. Each copy is
memoized lazily on first access; it is not a live view of the global chain.
Capsule-local changes do not mutate the global chain.

An early server-chain copy is not necessarily final: during preparation,
`Capsule#prepare_shared!` refreshes it with global middleware classes not seen
by that capsule before, preserving capsule-local removals. This is not a full
resynchronization of global ordering, removals, or constructor arguments. The
client copy is not refreshed this way.

For a swarm, shared preparation happens **in the parent before fork** through
`Configuration#prepare_for_fork!`. The child launcher completes `Capsule#prepare!`
and freezes configuration before processing. Without a swarm (standalone or
embedded launcher), `Capsule#prepare!` performs shared preparation in that
process before configuration freezes. Once running, the capsule's server chain
is a separate prepared snapshot: later global mutations do not update it.
Complete global registration and ordering in initializers before preparation;
configure capsule-specific middleware there too.

```ruby
# config/initializers/wurk.rb
Sidekiq.configure_server do |config|
  config.capsule("critical") do |cap|
    cap.server_middleware { |chain| chain.add CriticalOnlyMiddleware }
  end
end
```

---

## A worked example

Fail a job fast when it has been sitting in the queue too long, and log the
latency — a server middleware that needs the job hash, the config, and clean
composition with retries:

```ruby
# config/initializers/wurk.rb
class QueueLatencyGuard
  include Wurk::Middleware::ServerMiddleware

  def initialize(options = {})
    @max_seconds = options.fetch(:max_seconds, 300)
  end

  def call(_job_instance, job, queue)
    enqueued_at = job["enqueued_at"]
    latency = enqueued_at ? Time.now.to_f - (enqueued_at.to_f / 1000.0) : 0.0

    if latency > @max_seconds
      logger.warn { "dropping stale #{job['class']} on #{queue} (#{latency.round}s old)" }
      return   # no yield → perform never runs, processor acks cleanly
    end

    yield
  end
end

Sidekiq.configure_server do |config|
  config.server_middleware do |chain|
    chain.add QueueLatencyGuard, { max_seconds: 600 }
  end
end
```

Two things to notice. `enqueued_at` is epoch **milliseconds** — the client
stamps it with `Process.clock_gettime(CLOCK_REALTIME, :millisecond)`. And
returning instead of raising means no retry is booked; raise instead if you want
the job to go through the normal retry pipeline.

A client-side counterpart, tagging every job with the request id:

```ruby
# config/initializers/wurk.rb
class RequestIdTagger
  include Wurk::Middleware::ClientMiddleware

  def call(_job_class, job, _queue, _redis_pool)
    job["request_id"] ||= Current.request_id
    yield
  end
end

Sidekiq.configure_client { |c| c.client_middleware { |chain| chain.add RequestIdTagger } }
Sidekiq.configure_server { |c| c.client_middleware { |chain| chain.add RequestIdTagger } }
```

Note the `||=`. Client middleware runs again when a scheduled or retried job is
promoted, so an unconditional write would clobber the original value.

---

## Built-in middleware

On a default boot the chains look like this (outermost first):

**Client:** `Wurk::Collapse::ClientMiddleware` → `Wurk::Batch::ClientMiddleware`

**Server:** `Wurk::Middleware::InterruptHandler` → `Wurk::Batch::ServerMiddleware`
→ `Wurk::Middleware::Expiry` → `Wurk::Limiter::ServerMiddleware`
→ `Wurk::Middleware::Timeout` → `Wurk::Metrics::Statsd` → `Wurk::Metrics::History`
→ `Wurk::Middleware::Status`

| Middleware | Chain | Default | Enable / disable |
|---|---|---|---|
| `Wurk::Middleware::InterruptHandler` | server | **on** (prepended at load) | `chain.remove Wurk::Middleware::InterruptHandler` |
| `Wurk::Collapse::ClientMiddleware` | client | **on** (prepended at load) | no-op unless the job sets `collapse` |
| `Wurk::Batch::ClientMiddleware` | client | **on** (prepended at load) | no-op without a `bid`; `chain.remove` to strip |
| `Wurk::Batch::ServerMiddleware` | server | **on** | no-op without a `bid` |
| `Wurk::Middleware::Expiry` | server | **on** | no-op unless the job carries `expiry` |
| `Wurk::Limiter::ServerMiddleware` | server | **on** | only acts on `Wurk::Limiter` errors |
| `Wurk::Middleware::Timeout` | server | **on** | no-op unless the job sets `timeout` or `deadline` |
| `Wurk::Metrics::Statsd` | server | **on** | no-op unless `config.dogstatsd` is set |
| `Wurk::Metrics::History` | server | **on** | `chain.remove Wurk::Metrics::History` |
| `Wurk::Middleware::Status` | server | **on** | no-op unless the job sets `track: true` |
| `Wurk::Encryption::Client/ServerMiddleware` | both | off | registered by `Wurk::Encryption.enable(active_version:) { … }`; acts only on `encrypt: true` jobs |
| `Wurk::Unique::Client/ServerMiddleware` | both | off | registered by `Wurk::Unique.enable!` (`Sidekiq::Enterprise.unique!`); acts only on `unique_for:` jobs |
| `Wurk::Middleware::I18n::Client/Server` | both | off | `require "wurk/middleware/i18n"` |
| `Wurk::Middleware::CurrentAttributes::Save/Load` | both | off | `require` + `CurrentAttributes.persist(…)` |
| `Wurk::Middleware::PoisonPill` | *neither* | n/a | not a chain middleware — see below |

The auto-registered set is deliberately wider than stock Sidekiq's: Batch,
Expiry, Limiter, and Statsd are Pro/Ent features, and Wurk ships them enabled in
the free gem rather than behind a flag. All of them short-circuit on jobs that
don't opt in, so the cost on an unrelated job is one hash lookup.

### `InterruptHandler`

Catches `Wurk::Job::Interrupted` (raised by an `IterableJob` that hit its
interruption checkpoint, or any cooperatively cancelled job), `LPUSH`es the
unchanged job JSON back to the **head** of its queue so it's fetched next, and
raises `Wurk::JobRetry::Skip` so the retry layer books no retry and the
processor acks. Cursor state lives in the `it-<jid>` hash, not the payload —
which is why re-pushing the original JSON resumes rather than restarts.

It **prepends**, deliberately: a middleware registered inside it must not
swallow `Interrupted` before it's seen. If you add your own outermost
middleware with a broad `rescue`, you will break iterable-job resumption.

Aliased as `Wurk::Job::InterruptHandler` (hence `Sidekiq::Job::InterruptHandler`).

### `Expiry` — `expires_in`

```ruby
class ReportJob
  include Sidekiq::Job
  sidekiq_options expires_in: 1.hour
end
```

At push time `Wurk::JobUtil#stamp_expiry` converts `expires_in` into an
absolute `expiry` (epoch float) on the job hash, so the server does no date
math. Clock origin is `at` for scheduled jobs and `created_at` otherwise —
`perform_in(2.hours)` with `expires_in: 1.hour` expires at 3h, not immediately.

At execution time, if `Time.now.to_f > expiry`, the middleware:

- increments `Wurk::Processor::EXPIRED`, which the heartbeat flushes to
  `stat:expired` and `stat:expired:YYYY-MM-DD` (visible in `Wurk::Stats` and the
  dashboard),
- emits `jobs.expired` to statsd,
- returns **without yielding** — no exception, so the job is acked and no retry
  is booked.

Expiry only preempts *before* `perform` starts. A long job that started in time
runs to completion. Expired jobs still count toward `PROCESSED`
(`executed = processed - failed - expired`).

### `Limiter::ServerMiddleware`

Catches `Wurk::Limiter::OverLimit` (and anything in
`Wurk::Limiter.config.errors`), bumps `job['overrated']`, then either re-raises
(when `reschedule: 0`), re-enqueues at `Time.now + backoff` and raises
`Limiter::Rescheduled`, or — once `overrated` reaches the cap (default 20) —
routes the job to the dead set tagged `rate_limited`. Termination is bounded:
exactly `reschedule` attempts, then dead.

### `Metrics::Statsd` and `Metrics::History`

`Statsd` emits `jobs.count`, success/failure, and a perform duration
distribution. It calls `safe_client` first and yields straight through when
`config.dogstatsd` is unset, so leaving it registered costs nothing.

`History` records per-class processed / failed / total-ms into the same Redis
time buckets Sidekiq 8.1 uses (`j|YYMMDD|H:MM` per minute, `j|YYMMDD|H:M` per
10 minutes, plus an `h|…` runtime histogram) so the dashboard history pane has
data on a default boot. Both wrap their bookkeeping in a rescue — a metrics write failure never
propagates into the job result. `Wurk::Metrics::Middleware` is an alias of
`History`, matching `Sidekiq::Metrics::Middleware`.

### `I18n` — locale propagation

Opt in with a `require`. The file registers itself on load:

```ruby
# config/initializers/wurk.rb
require "wurk/middleware/i18n"
```

`I18n::Client` writes `job['locale'] ||= I18n.locale.to_s`; `I18n::Server` runs
`perform` inside `I18n.with_locale`, restoring the previous locale in an
`ensure` so nothing leaks between jobs on the same thread. Both are no-ops when
the `I18n` constant is undefined — and the client deliberately does **not**
introduce a `nil` `"locale"` key in that case, because that would change the
wire shape.

`Sidekiq::Middleware::I18n` resolves via the `Sidekiq::Middleware` alias.

### `CurrentAttributes` — request state propagation

Off by default and needs two steps — a `require` plus an explicit `persist`:

```ruby
# config/initializers/wurk.rb
require "wurk/middleware/current_attributes"

Sidekiq::CurrentAttributes.persist(Current)
# or several:
Sidekiq::CurrentAttributes.persist([Current, AuditContext])
```

`persist(klass_or_array, config = Wurk.configuration)` adds `Save` to the
client chain and `Load` to **both** the client and server chains. It raises
`ArgumentError` on an empty list. Calling it twice with the same classes is
safe — `add` dedupes by class.

**ActiveJob is required.** `persist` does `require "active_job"` and raises
`LoadError` if the gem is missing: the attributes are written with
`ActiveJob::Arguments.serialize`, as Sidekiq writes them. A Rails app has it
already; a non-Rails app using this middleware needs `activejob` in its
Gemfile.

Wire keys are Sidekiq's exactly: the first registered class uses `"cattr"`, the
rest `"cattr_1"`, `"cattr_2"`, … `Save` uses `job[key] ||= …`, so a
caller-supplied value wins.

The value is Sidekiq's too: `ActiveJob::Arguments.serialize(attributes)`, an
array of `[name, value]` pairs with each value in ActiveJob's argument format.

```json
"cattr": [["tenant_id", 42], ["locale", {"_aj_serialized": "ActiveJob::Serializers::SymbolSerializer", "value": "en"}]]
```

So a Symbol, a Time or a record (GlobalID) comes back in the job as itself, not
as the String or Hash plain JSON would leave, and a job enqueued by Sidekiq
restores under Wurk and the reverse. An attribute value ActiveJob cannot
serialize raises `ActiveJob::SerializationError` at enqueue.

`Load` also reads the plain JSON object (`"cattr": {"tenant_id": 42}`) that
Wurk wrote before it matched this shape, so jobs already in Redis keep their
attributes across the upgrade. The other direction is not covered: a worker
still running the older Wurk reads the new pairs without deserializing them,
so during a rolling upgrade a job enqueued by the new version can fail there
and succeed once its retry lands on an upgraded worker.

An attribute the job carries that the class no longer defines is skipped, not
raised on, so a deploy that drops an attribute does not fail the jobs already
queued.

`Load` **saves and restores** the surrounding attribute state rather than
resetting it. That matters because `Load` also runs on the client chain, where
an enqueue happens mid-request with request-scoped attributes already set —
blanket-resetting there would wipe the caller's state right after
`perform_async`. The restore runs in an `ensure`, so it survives both raises and
`JobRetry::Skip`.

`Load#call` takes an **optional fourth argument** (`def call(_job_or_class,
job, _queue, _redis_pool = nil)`) precisely because it is registered on both
chains, which pass different arities. If you write your own dual-chain
middleware, do the same.

The alias is the top-level `Sidekiq::CurrentAttributes`, set when the file is
required — not `Sidekiq::Middleware::CurrentAttributes`.

### `PoisonPill` — not a chain middleware

`Wurk::Middleware::PoisonPill` keeps its Pro constant but lives at
`lib/wurk/fetcher/poison_pill.rb`, and it is **never registered on either chain**. It's a module the orphan reclaim
(`Fetcher::OrphanReclaim`, used by the reaper and by a live worker's own
private-list check) calls via
`PoisonPill.recovered!(payload, job, count:, queue:, config:)`.

The decision is not the module's. One Lua script (`lib/wurk/lua/reclaim_orphan.lua`)
takes each recovered job off the private list and bumps
`super_fetch:recovered:<jid>` (written with `SET … EX`, a 72h TTL — wire-compatible
with Sidekiq Pro's tooling). Recoveries up to `RECOVERY_THRESHOLD` (3) go back onto
the public queue; the next one (the 4th orphaning, as in Sidekiq Pro) goes straight
into the dead set, or is discarded if it sets `dead: false`, and never reaches the queue. Once the script returns,
`recovered!` does the notifying: on a kill, `jobs.poison` is emitted, death
handlers fire with a `PoisonPill::Poisoned` error, and `on_poison` callbacks fire.
It returns `:poison` or `:recovered`.

The counter is retired by the ACK: `Fetcher::Reliable::UnitOfWork#acknowledge`
pipelines the `DEL` next to its `LREM`, so an attempt that finished — returned,
or raised and booked a retry — resets the count without costing a round trip.
Only an attempt that never acked (the process died under it) leaves the counter
standing.

```ruby
# config/initializers/wurk.rb
Wurk::Middleware::PoisonPill.on_poison do |pill|
  Bugsnag.notify("poison pill: #{pill[:klass]} #{pill[:jid]} x#{pill[:count]}")
end
```

`on_poison` callbacks receive a Hash `{jid:, klass:, count:, queue:}`. The Pro
`config.super_fetch! { |jobstr, pill| … }` callback also fires on every
`recovered!` — with `nil` for the second argument on plain recovery, and a
`PoisonPill::Pill` struct (`.jid` / `.klass` / `.count` / `.queue`) on the kill
path. Callback exceptions are caught and routed to the configured error
handlers. Introspection: `PoisonPill.recovery_count(jid)`, `PoisonPill.clear!(jid)`.

---

## Interaction with retries, batches, and unique jobs

The server chain sits **inside** the retry onion. `Wurk::Processor#dispatch`
builds it as: job logger → `retrier.global` → job logger → stats → profiler →
reloader → instantiate → `retrier.local` → **server middleware chain** →
`perform`. Consequences:

- **An exception you raise from middleware is a job failure** and is booked as a
  retry by `JobRetry`, exactly as if `perform` had raised.
- **Returning without yielding is a clean exit.** No retry, no failure count,
  the unit of work is acked.
- **`Wurk::JobRetry::Skip`** (and its subclasses, e.g.
  `Wurk::Limiter::Rescheduled`) is the "I already handled this job" signal: it is
  acked with no retry and no error report. `Rescheduled` still counts as a failed run
  ([what a wait costs](rate-limiting.md)).
  Raise `Skip` when your middleware has re-enqueued the job itself.
- **`Wurk::Shutdown`** must propagate. If you `rescue Exception` and swallow it,
  the unit of work gets acked during shutdown and the job is lost — the whole
  point of reliable fetch is that an unacked payload survives in the private
  list.

Batches are visible in the ordering. `Batch::ServerMiddleware` is registered
**before** `Expiry` and `Limiter`, so batch is the outer onion and those two are
inner. That is why:

- An expired job (which *returns*) unwinds outward through batch's `yield`, so
  `ack_success` still runs and it counts as a batch success.
- A rate-limited job **raises** `Rescheduled` instead of returning, because a
  plain return would make batch ack success for a job that never ran. Batch
  rescues `JobRetry::Handled` and `Job::Interrupted` and re-raises them
  untouched — acking neither success nor failure.

That position is load-bearing, so it is **anchored**.
`Wurk::Batch::ServerMiddleware` declares
`outer_of` → `[Wurk::Middleware::Expiry, Wurk::Limiter::ServerMiddleware]`, and
`Chain#add` honours it: re-registering the batch middleware on a chain — in a
boot-time `configure_server` block or a test helper, for example — cannot move
it **inside** `Expiry` or the Limiter on that chain. The anchor puts it back
before the first of them. This ordering rule does not make a late mutation of
the global configuration chain update a running worker's server snapshot. (A plain
`add` appends, so before the anchor existed the same re-registration silently
relocated batch inside both, and the accounting broke with it: an expired job
never unwound through the batch's `ack_success`, so the batch's `pending` never
dropped, the batch never completed, and its callbacks never fired; a
rate-limited job booked a failure for a job that never ran.)

The anchor names **only** those two. Middleware you place outside the batch
middleware on purpose still skips batch accounting: if you insert middleware
**outside** `Batch::ServerMiddleware` (via `prepend` or `insert_before`), a
skip-by-return in your middleware will bypass batch accounting entirely and the
batch will never complete. Register inside it (`add`, or
`insert_after Wurk::Batch::ServerMiddleware`) unless you specifically need the
outer position.

Unique jobs are a two-chain protocol: `Unique::ClientMiddleware` does
`SET NX EX` on the lock key and returns `nil` (halting the push) when another
jid holds it; `Unique::ServerMiddleware` releases it — before `perform` for
`unique_until: :start`, after a successful return for the default `:success`,
which is why a raising job keeps its lock until the TTL. Client middleware
registered **after** the unique middleware never runs for a dropped duplicate.

---

## Job-hash parsing and performance

The processor parses the payload once, eagerly:
`Processor#parse_or_kill` calls `Wurk.load_json(jobstr)` before the dispatch
onion, and malformed JSON goes straight to the dead set. Server middleware
therefore always receives a fully materialized `job` hash — there is no lazy
`args` wrapper to force, and no cost to reading `job['args']`.

What that means for authors: the hash is real, mutable, and shared by the whole
chain. Mutating `job['args']` in middleware changes what `perform` receives —
`Wurk::Encryption::ServerMiddleware` decrypts the last argument exactly this
way. Mutating it in *client* middleware changes what is written to Redis.

The cost you control is per-job allocation. `Chain#retrieve` instantiates every
registered middleware **on every job** — that's what makes middleware
thread-safe by construction, and it's why the chain stores ctor args rather than
a live object. Keep `initialize` trivial: no Redis calls, no file IO, no
`Rails.application.config` walks. Hoist expensive constants to the class level,
and prefer a cheap early `return yield` guard over work that only some jobs
need. The built-ins are all written this way.

---

## Gotchas

- **Client middleware runs again on retry and on scheduled promotion.** Anything
  that must be captured once at enqueue time needs `||=`, not `=`.
- **Wrong arity fails at runtime, not at registration.** `add` accepts any
  class. A three-argument `call` on the client chain raises `ArgumentError`
  inside the first push.
- **Returning falsy from client middleware silently drops the job.** Always
  return `yield`'s value. `def call(...) = yield` is fine; a trailing
  `logger.info(...)` that returns `nil` is not.
- **`add` removes before appending.** Calling `add(X)` on an already-registered
  `X` moves it to the end of the chain. Use `exists?` if you mean "register
  once, keep position" — that's what `Wurk::Unique` and `Wurk::Encryption` do.
  The one exception is a class that declares an
  [ordering anchor](#ordering-anchors-outer_of): `add` places it before the
  first registered anchor instead of at the tail.
- **`insert_before`/`insert_after` with an unregistered `oldklass` silently fall
  back** to index 0 and the end of the chain respectively. They don't raise, so
  a typo'd class name produces a wrong-position middleware, not an error. (That
  `oldklass` is Sidekiq's own "anchor" for the insertion — not the `outer_of`
  ordering anchor above.)
- **`chain.clear` removes the built-ins too** — including `InterruptHandler`,
  batch accounting, and metrics. Prefer `remove(klass)`.
- **`Wurk::Testing` uses a separate chain.** Inline test mode
  (`Sidekiq::Testing.inline!`) invokes `Wurk::Testing.server_middleware`, which
  starts **empty** — the production server chain does not apply. Register test
  middleware with `Sidekiq::Testing.server_middleware { |c| c.add … }`.
- **`Wurk::Client.new(chain:)`** lets you construct a client with a custom
  chain, and `client.middleware { |c| … }` yields a *duplicate* (leaving the
  original untouched) while `client.middleware` with no block returns the live
  chain.
- **Don't hold a Redis connection in an instance variable.** Instances are
  per-job, but the underlying pool is per-fork; check out through `redis_pool` /
  `redis` each time.

---

## Related

- [Migrating from Sidekiq](migrate-from-sidekiq.md) — the drop-in alias contract.
- [Running Wurk](running.md) — capsules, concurrency, and the boot sequence.
- [Active Job](active-job.md) — where the adapter sits relative to these chains.
