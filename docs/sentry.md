# Sentry

Wurk ships a first-class, opt-in [Sentry](https://sentry.io) integration:
`Wurk::Sentry`. It reports job failures and worker-process errors, scopes every
event to the job that produced it, and reports each failing job **once** rather
than once per retry.

It is opt-in and inert by default. `sentry-ruby` is **not** a runtime dependency
of the gem. `require "wurk/sentry"` does not load or initialize the SDK. Explicit
`install!` loads `sentry-ruby` when available to register its configuration hooks;
a missing optional SDK remains inert, while an SDK dependency/load failure raises.
Reporting stays disabled until the host calls `Sentry.init`.

---

## Why not `sentry-sidekiq`?

Because it installs only with the `sidekiq` shim gem, and the native
`Wurk::Sentry` sees more. `sentry-sidekiq`'s gemspec declares:

```ruby
spec.add_dependency "sidekiq", ">= 5.0"   # sentry-sidekiq 6.6.2
```

Wurk is a drop-in *replacement*, not a plugin: you remove the `sidekiq` gem and
the `Sidekiq::*` constants come from Wurk instead. Adding `sentry-sidekiq` without the
shim pulls real Sidekiq back into the bundle, and `require "sidekiq"` then resolves to
whichever of the two Bundler put on the load path first. The result is a hybrid
process — Wurk's swarm, Sidekiq's constants, or some interleaving of both — that
fails in ways no stack trace explains.

This is the same problem every ecosystem gem has, and Wurk's general answer is
the [`ecosystem/sidekiq-shim/`](../ecosystem/sidekiq-shim/README.md) git source,
which satisfies a `sidekiq` dependency *with* Wurk:

```ruby
# Gemfile — the escape hatch for gems you must keep
gem "wurk"
gem "sidekiq", github: "developerz-ai/wurk", tag: "v1.27.0", glob: "ecosystem/sidekiq-shim/*.gemspec"
gem "sentry-sidekiq"
```

That works: against a dummy transport, not a real Sentry, it reported the right
exception on each attempt, and once with `report_after_job_retries`. Its own suite
and a real-worker boot check run against Wurk in CI. But it buys you an integration
written against Sidekiq's internals to solve a problem Wurk has natively, and it
sees none of the worker-process errors in
[What gets reported](#what-gets-reported) below. Prefer `Wurk::Sentry`.

---

## Setup

```ruby
# config/initializers/sentry.rb — unchanged; sentry-ruby only
Sentry.init do |config|
  config.dsn = ENV["SENTRY_DSN"]
  config.traces_sample_rate = 0.1
end
```

```ruby
# config/initializers/wurk.rb
require "wurk/sentry"

Wurk.configure_server do |config|
  Wurk::Sentry.install!(config)
end
```

`Gemfile`: you need `sentry-ruby` (and `sentry-rails` if you want the rest of
the Rails integration). You do **not** need `sentry-sidekiq`
(it installs only through the shim, [above](#why-not-sentry-sidekiq)).

```ruby
gem "wurk"
gem "sentry-ruby"
gem "sentry-rails"   # optional
```

`install!` is idempotent, so calling it twice (or from two initializers) never
doubles a report.

A failing job is reported on its **last** attempt, about 21 days after the first
failure on the default 25-retry schedule. To also hear about it early, pass
`report_after_attempts:` ([Hearing about it sooner](#hearing-about-it-sooner)). `1` reports
the first failure:

```ruby
Wurk::Sentry.install!(config, report_after_attempts: 1)
```

### Upgrading to 1.25.0 from an earlier Wurk

If you use `sentry-rails` and Active Job, a failing job goes quiet after this upgrade. Before
1.25.0, `sentry-rails` reported every failed attempt of an Active Job class by itself, next to
`Wurk::Sentry`. Since 1.25.0, `install!` adds Wurk's adapters to the list `sentry-rails` skips,
so `Wurk::Sentry` is the only reporter for those jobs and its rule applies: one report, on the
last attempt, about 21 days after the first failure with default retries.

| `ActiveJob` failing on every attempt | 1.24.0 | 1.25.0 and later |
|---|---|---|
| `install!(config)` | an event per attempt, as `DailyJob` | one event, on the last attempt, as `Wurk/DailyJob` |
| `install!(config, report_after_attempts: 1)` | an event per attempt, as `DailyJob` | the first attempt and the last, as `Wurk/DailyJob` |

To keep hearing about a failure the day it starts, pass `report_after_attempts: 1`. An alert
rule that matches the transaction name needs the `Wurk/` prefix.

---

## What gets reported

Two things are registered, and both are necessary.

**1. Server middleware** (`Wurk::Sentry::Middleware`) — job failures, in scope.

The middleware wraps every job in a Sentry scope (transaction name, `queue` /
`jid` tags, the `wurk` context) and captures the job's terminal failure while
that scope is still open, so the event carries the job's identity. The
exception is always re-raised: Wurk's retry pipeline, not Sentry, owns the
failure.

**2. Error handler** (`Wurk::Sentry::ErrorHandler`) — everything else.

As on Sidekiq, every job failure also reaches `config.error_handlers`, once,
with the job's own exception and `context: "Job raised exception"`. The
middleware claims each exception it saw, so the handler does not report those a
second time. It reports a job failure in two cases: the exception never passed
through the middleware (the job class failed to load, the Rails reloader or an
earlier middleware raised), under the same terminal-attempt rule; and the attempt
[`report_after_attempts:`](#hearing-about-it-sooner) asks for, once the job's retry
is booked. It also reports the failures that are *not* a job:

| `context:` | Raised by |
|---|---|
| `"Job raised exception"` | a job failure the middleware never saw (see above) |
| `"Error fetching job"` | the fetch loop (`Processor#fetch`) |
| `"!shutdown"` | an exception escaping the processor run loop |
| `"Internal exception!"` | an error escaping the retry layer itself (the job is requeued, or moved to the dead set if it can never be booked) |
| `"Error reporting a job failure to Sentry"` | the SDK raised while the middleware reported a job, for example because the exception's own `message` raises. The job keeps its own exception and its retries |
| `"Invalid JSON"` | an unparseable payload, on its way to the dead set |
| `"Error calling retries_exhausted"` / `"Failure scheduling retry via \`sidekiq_retry_in\`"` / `"Error calling death handler"` | a raising host callback inside the retry machinery |

The handler is appended, so Wurk's default logging handler keeps running — every
reported error is still in your logs.

---

## Only the terminal failure is reported

A job with the default `retry: true` gets 25 attempts spread over roughly 21
days. Reporting each one would put 25 events on a single issue and page you 25
times for one broken job. `Wurk::Sentry` reports **only the attempt that ends
the job** — the one after which the payload goes to the dead set (or is
discarded).

`Wurk::Sentry::RetryPolicy` predicts that ahead of `JobRetry`, because the
middleware's rescue runs *before* the retry layer touches the payload:

- `JobRetry#bump_retry_count` sets `retry_count = 0` on the first failure and
  `retry_count += 1` on every one after, so the post-bump count is
  `retry_count.nil? ? 0 : retry_count + 1`.
- `JobRetry#exhausted?` kills the job once that count reaches `max_attempts`.

So the last attempt is the one that arrives at the middleware with
`retry_count == max_attempts - 1`:

| `sidekiq_options` | `max_attempts` | reported when |
|---|---|---|
| `retry: true` (default) | `config[:max_retries]`, else 25 | `retry_count == 24` |
| `retry: 5` | 5 | `retry_count == 4` |
| `retry: 0` | 0 | first failure (`retry_count` absent) |
| `retry: false` | — | first failure |
| `retry_for: 1.hour` | wall clock | first failure after `failed_at + retry_for` |

One case the payload cannot predict: a `sidekiq_retry_in` block returning
`:discard` or `:kill`, a decision made after the middleware has re-raised. The
[death handler](#deaths-that-never-raised) reports those.

`Wurk::Shutdown` is never reported. A job interrupted by a deploy is not
acked: it goes back to its queue and another worker runs it. Exceptions
*caused by* a `Wurk::Shutdown` (user code that rescued it and raised something
else) are skipped too, matching `JobRetry`'s own rule.

A job settled without failing is not reported either, whatever its `retry` says: an
over-limit job the [limiter](rate-limiting.md) puts back, an iterable job interrupted
by a deploy, a job cut by its `deadline:`. An over-limit job that runs out of
reschedules has died, and is reported.

A `perform_inline` run is never retried, whatever its `retry` says, and its caller gets
what it raises. Inside a job, that is the outer job's business: rescued there, it is not
reported; let through, it is a failure of the outer job, reported by the rules above as
that job's. Outside a job, an inline run with `retry: false` or `retry: 0` is reported,
without the [`wurk_died`](#finding-every-dead-job) tag.

---

### Hearing about it sooner

A job on the default 25-retry schedule reaches its terminal attempt about 21 days
after it first fails. To also hear about one early attempt:

```ruby
Wurk::Sentry.install!(config, report_after_attempts: 3)
```

That reports the failure of attempt 3 as well as the terminal one, so a job produces at
most two reports, not one per attempt. `1` is the first run: use it to hear about every
failing job right away.

### Deaths that never raised

`install!` also adds a death handler, for the deaths the terminal-attempt rule
cannot predict: a job the reaper killed as a poison pill, a `sidekiq_retry_in`
block answering `:kill` or `:discard`, and an over-limit job out of reschedules. All
but the poison pill are reported in the scope the job left behind: the tags, contexts,
user and breadcrumbs it set are on the event. A failure already reported on its way to
the dead set is not reported twice, and a job killed through the API or the dashboard
(`Job killed by API`) is not reported.

### Finding every dead job

Every report of a job that will not run again carries the tag `wurk_died: true`, so one
search finds them all:

```text
wurk_died:true
```

It means the job died: its death handlers run, and nothing will run it again by itself.
It does not mean the payload was kept. What is in the dead set, and can be retried from
the dashboard, depends on the job:

| Death | In the dead set |
|---|---|
| retries exhausted, `sidekiq_retry_in` → `:kill`, poison pill, over-limit job out of reschedules | yes |
| `retry: false` | no: the only failure is the last one |
| `dead: false`, `sidekiq_retry_in` → `:discard`, `sidekiq_retries_exhausted` → `:discard` | no |

An event without the tag is about a job that still has retries
([`report_after_attempts:`](#hearing-about-it-sooner)), a `perform_inline` outside a
job, or no job at all, with two exceptions, both reported before the payload is moved to
the dead set: `wurk_context: "Invalid JSON"`, which has no job in it, and `"Internal
exception!"`, where Wurk may still requeue the job. A death the death handler reported
also has `wurk_context: dead`, as before.

## What each event carries

| | |
|---|---|
| Transaction | `Wurk/<JobClass>` |
| Tags | `queue`, `jid`, and `wurk_died: true` when the job [will not run again](#finding-every-dead-job) |
| Context (`wurk`) | `class`, `jid`, `queue`, `retry_count`, `created_at`, `enqueued_at` |

Sentry groups issues by transaction name, and `sentry-sidekiq` names its
transactions `Sidekiq/<JobClass>`. `Wurk/<JobClass>` mirrors that shape on
purpose: a migrating app's issue list stays legible, the same job reads the same
way before and after the swap, and history stays searchable instead of
fragmenting into unnamed transactions.

**Job arguments are never sent.** Not in the job context, and not in the error
handler's `extra:` — a job hash arriving there has its `args` stripped, and the
raw `jobstr` of an unparseable payload is dropped wholesale. Payloads routinely
carry PII, tokens, and `encrypt: true` ciphertext; Sentry is not where any of
that belongs. The context is an enumerated allow-list, so a payload key a future
Wurk release starts stamping cannot leak into it by accident.

A frozen exception is reported like any other, but the SDK cannot mark it as sent: a
handler of your own that captures the same one sends a second event. `perform_inline`
inside a job opens a scope on top of the outer job's, and leaves that one as it was.

The integration sets a scope; it does not start a Sentry **transaction**, so
jobs do not show up under Performance. Use
[`docs/metrics.md`](metrics.md) for job timing.

---

## Noise filtering

By default the error handler drops `RedisClient::ConnectionError` and
`ConnectionPool::TimeoutError`, because both are self-healing: the pool already
retried before re-raising, and the fetch loop retries again a second later.

An error the server *answered* with is not filtered: `MISCONF`, `OOM`, `READONLY`,
`NOPERM`, `WRONGPASS` and the rest of `RedisClient::CommandError` heal only when
someone acts, and every write fails until then. They are reported rate-limited:
per process, the first of each code and one a minute after that, with the count
of swallowed reports in `extra[:suppressed]`.

This matters more than it sounds. The fetch loop runs a tight
`rescue → handle_exception → sleep(1)` cycle across every thread of every forked
worker, so a backend that blips returns a report *per thread per second*. On one
production deployment against a Dragonfly backend, a single Sentry issue
accumulated ~136,000 events from fetch-loop blips while the job pipeline was
completely healthy — enough to blow through an event quota and bury the real
issues.

These stay in the logs. They just stop paging anyone.

`Wurk::JobRetry::Handled`, `Wurk::JobRetry::Skip` and `Wurk::Shutdown` are the retry
machinery's own signals and are never reported. `install!` also adds them to
`Sentry.configuration.excluded_exceptions`, because a `Rails.error` subscriber such
as sentry-rails sees what crosses the reloader without going through this handler
([below](#railserror-subscribers)).

### `Rails.error` subscribers

With `config.rails.register_error_subscriber = true`, sentry-rails also hears from
Rails' error reporter. Each job runs inside `Rails.application.reloader.wrap(source:
"job.sidekiq")`, and Rails reports whatever escapes that block, on **every
attempt**, not only the terminal one. Stock Sidekiq behaves the same way:
`test/parity/rails_error_reporting_test.rb` pins it. What escapes is:

| The job | What `Rails.error` receives |
|---|---|
| raised | `Wurk::JobRetry::Handled`, with the job's exception as its `cause` |
| raised `Sidekiq::JobRetry::Skip` (a limiter reschedule, an interrupt re-push) | the `Skip` |
| names a class that does not load (a deploy that removed it, a typo) | the `NameError` itself |

The first two are retry signals, and `install!` excludes them. The `NameError` is a
real failure, so it is reported once per attempt. To hear it once, fix or discard
the job; excluding `NameError` would hide it everywhere else in the app too.

For wrapped Active Job payloads, Wurk names the transaction after the wrapped job
class. When sentry-rails is present, `install!` adds the Wurk and Sidekiq adapters
to its Active Job exclusion list so Wurk owns retry-aware reporting for those
jobs. The host application's existing adapter exclusions are preserved.

A process that never calls `install!` (the web process, or a `Sentry.init` that
runs before Wurk's initializer) can exclude the same signals itself:

```ruby
# config/initializers/sentry.rb
require "wurk/sentry"

Sentry.init do |config|
  config.excluded_exceptions += Wurk::Sentry.excluded_exceptions
end
```

`Wurk::Sentry.excluded_exceptions` is a frozen list of class names. Sentry matches
them by ancestry, so `Handled` also covers `Skip`, its subclass. It holds only the
retry signals: whether to drop `RedisClient` errors on the web side is your call.

Turn it off, or change the list. A list you pass is matched by ancestry and taken at
its word, so one containing `RedisClient::ConnectionError` (including
`DEFAULT_FILTERED_ERROR_CLASSES + [MyError]`) also filters `READONLY` and `MASTERDOWN`:

```ruby
Wurk.configure_server do |config|
  # report everything, including transport blips
  Wurk::Sentry.install!(config, filter_transport_errors: false)

  # or extend the default list
  Wurk::Sentry.install!(
    config,
    filtered_error_classes: Wurk::Sentry::ErrorHandler::DEFAULT_FILTERED_ERROR_CLASSES + [Net::OpenTimeout]
  )
end
```

Note the filter applies to the **error handler** only — a job that raises
`RedisClient::CannotConnectError` is still reported when it exhausts its
retries. Filtering is about the infrastructure loop, not about your jobs.

---

## Other error reporters

Any reporter that registers through `Sidekiq.configure_server` and
`config.error_handlers` works unchanged. Every job failure reaches each handler
once, with the job's own exception and `context: "Job raised exception"`. None of
them gets the terminal-attempt rule above: they report every attempt, as they do
on Sidekiq.

| Reporter | Under Wurk |
|---|---|
| Bugsnag (`bugsnag` 6.30) | Works out of the box. It loads its Sidekiq integration on require, which `require "sidekiq"`s (Wurk's entry point), adds an error handler and a server middleware, and tags events with the job and queue. Read from its source; not run in Wurk's CI |
| Honeybadger, AppSignal, Rollbar, Airbrake | Untested. Each ships a Sidekiq integration; one that goes through `error_handlers` or server middleware gets the contract above |
| Anything on `Rails.error` | Sees each attempt, as described in [`Rails.error` subscribers](#railserror-subscribers) |

## API

```ruby
Wurk::Sentry.install!(config = Wurk.configuration,
                      filter_transport_errors: true,
                      filtered_error_classes: nil,
                      report_after_attempts: nil) # => config
```

| Argument | Default | Meaning |
|---|---|---|
| `config` | `Wurk.configuration` | the `Wurk.configure_server` block argument |
| `filter_transport_errors:` | `true` | drop self-healing transport errors in the error handler |
| `filtered_error_classes:` | `nil` | replaces `ErrorHandler::DEFAULT_FILTERED_ERROR_CLASSES` |
| `report_after_attempts:` | `nil` | also report the failure of attempt N, on top of the terminal one ([Hearing about it sooner](#hearing-about-it-sooner)) |

```ruby
Wurk::Sentry.enabled?               # => sentry-ruby loaded AND Sentry.init has run
Wurk::Sentry.excluded_exceptions    # => frozen class names of the retry signals
```

Nothing is auto-installed. `require "wurk/sentry"` on its own registers no
middleware and no handler — the integration touches your error stream only after
an explicit `install!`, which is the same opt-in shape as
`Wurk::Metrics::Statsd`.

---

## Migrating from `sentry-sidekiq`

1. **Remove `sentry-sidekiq` from the `Gemfile`.** Keep `sentry-ruby`. Nothing
   in `config/initializers/sentry.rb` changes.
2. **Add the two lines** from [Setup](#setup) to your Wurk initializer.
3. **Delete any `Sentry::Sidekiq::*` references.** Wurk defines no
   `Sentry::Sidekiq` constants — the namespace here is `Wurk::Sentry`.

| `sentry-sidekiq` | `Wurk::Sentry` |
|---|---|
| auto-installed on `require` | explicit `Wurk::Sentry.install!(config)` |
| `Sentry::Sidekiq::SentryContextServerMiddleware` | `Wurk::Sentry::Middleware` |
| `Sentry::Sidekiq::ErrorHandler` | `Wurk::Sentry::ErrorHandler` |
| transaction `Sidekiq/MyJob` | transaction `Wurk/MyJob` |
| `config.sidekiq.report_after_job_retries` (default `false` — reports every attempt) | terminal-only by default; `install!(config, report_after_attempts: N)` also reports attempt N |
| starts a Sentry transaction (Performance) | scope only; see [`docs/metrics.md`](metrics.md) |
| job `args` included in the event context | never included |

### Coming from `report_after_job_retries = true`

That setting is the default here, so it has no counterpart: Wurk defines no
`config.sidekiq` on Sentry's configuration, and the line raises `NoMethodError`
once `sentry-sidekiq` is gone. Delete it rather than shim it. What it promised,
and what usually sits beside it, maps like this:

| With `sentry-sidekiq` | With `Wurk::Sentry.install!(config)` |
|---|---|
| `config.sidekiq.report_after_job_retries = true`: one event, on the last attempt | the default: one event, on the last attempt (`retry: false` / `0`: the first) |
| a hand-written death handler for jobs `sidekiq_retry_in` kills (`:kill`) early, because the gem never reported them ([sentry-ruby#1556](https://github.com/getsentry/sentry-ruby/issues/1556)) | built in: `Wurk::Sentry::DeathHandler` reports an early `:kill` or `:discard` once, tagged `wurk_context: dead`, and skips a death the last attempt already reported. Delete the hand-written one, or it reports a second time |
| `config.excluded_exceptions += %w[Sidekiq::Shutdown]` | still valid (`Sidekiq::Shutdown` is `Wurk::Shutdown`), and `install!` adds the retry machinery's own signals in the server process. Keep it for the web process, or use `+= Wurk::Sentry.excluded_exceptions` |
| `Sentry.configure_scope` inside `perform` | lands on the event, an early `:kill` or `:discard` included |

The change in a Rails app:

```diff
 # config/initializers/sentry.rb
 Sentry.init do |config|
-  config.sidekiq.report_after_job_retries = true
   config.excluded_exceptions += %w[Sidekiq::Shutdown]
 end

 # config/initializers/wurk.rb (server processes)
+require "wurk/sentry"
+Wurk.configure_server { |config| Wurk::Sentry.install!(config) }
-Sidekiq.configure_server { |config| config.death_handlers << MySentryDeathHandler.new }
```

`test/unit/sentry_report_after_retries_test.rb` pins the table's first two
rows through the real retry path: a `retry: 2` job reports on its third attempt
only, an early `:kill` or `:discard` reports once, a shutdown never.

**Expect your issue volume to drop.** `report_after_job_retries` defaults to
`false` in `sentry-sidekiq`, so a stock setup reports all 25 attempts of a
failing job; Wurk reports one. Combined with the transport-noise filter, a
migrated app usually sees a large fall in event count with no loss of signal.

Issue history stays grouped per job class — only the transaction prefix changes
(`Sidekiq/` → `Wurk/`), so searching `transaction:*MyJob` spans the cutover.

---

## Troubleshooting

**No events at all.** Check `Wurk::Sentry.enabled?` inside a job: it is `false`
until `Sentry.init` has run. Initializer order matters — `Sentry.init` must
happen before the first job runs, not before `install!` (the guard is evaluated
per call, not at install time). `install!` preserves the host's exception and
adapter exclusions after each SDK initialization, including when sentry-rails
adds its configuration between installation and `Sentry.init`. Load sentry-rails
before `Sentry.init`, as its configuration is constructed during that call.

**Events, but no `wurk` context.** Something is capturing the exception before
the middleware — usually an `ActiveJob` `rescue_from`, or `sentry-rails`
catching it higher up. The Wurk scope only applies to exceptions that reach the
middleware's rescue.

**Still seeing one event per retry.** You probably also have `sentry-sidekiq`
installed through the shim, or a hand-rolled `rescue → Sentry.capture_exception`
in a job or in another server middleware. Remove one of them.

**A failing job never reports.** Its retries are not exhausted yet — that is the
design. Check `Wurk::RetrySet` / the dashboard for the pending retry, or set
`sidekiq_options retry: 3` on jobs whose failures need to be loud sooner.
