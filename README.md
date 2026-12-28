<p align="center">
  <img src="https://raw.githubusercontent.com/developerz-ai/wurk/main/docs/assets/wurk-logo.png" alt="Wurk — an orc ready to work" width="140">
</p>

<h1 align="center">Wurk ⚡</h1>

<p align="center"><strong>A 100% drop-in replacement for Sidekiq + Sidekiq Pro + Sidekiq Enterprise. Free forever.</strong><br><em>Wurk, wurk. Zug zug.</em> 🪓</p>

<div align="center">

[![Gem Version](https://img.shields.io/gem/v/wurk.svg)](https://rubygems.org/gems/wurk)
[![Downloads](https://img.shields.io/gem/dt/wurk.svg)](https://rubygems.org/gems/wurk)
[![CI](https://github.com/developerz-ai/wurk/actions/workflows/test.yml/badge.svg)](https://github.com/developerz-ai/wurk/actions/workflows/test.yml)
[![Coverage gate](https://img.shields.io/badge/coverage%20gate-line%20%2B%20branch%20%E2%89%A590%25-brightgreen.svg)](https://github.com/developerz-ai/wurk/actions/workflows/test.yml)
[![Ruby](https://img.shields.io/badge/ruby-%E2%89%A5%203.2-CC342D.svg)](https://www.ruby-lang.org)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](https://github.com/developerz-ai/wurk/blob/main/LICENSE)
[![Docs](https://img.shields.io/badge/docs-website-0ea5e9.svg)](https://developerz-ai.github.io/wurk/)
[![Live Demo](https://img.shields.io/badge/live%20demo-wurk.demo.developerz.ai-22c55e?logo=googlechrome&logoColor=white)](https://wurk.demo.developerz.ai/wurk)
[![AI-maintained](https://img.shields.io/badge/maintained%20by-developerz.ai-8a2be2.svg)](#ai-maintained)

</div>

Background jobs for Ruby and Rails: same Redis keys, same job JSON and same Ruby API as Sidekiq, with the Pro and Enterprise features in one MIT-licensed gem. There is no license check and no paid tier. Workers run as a swarm of forked processes, so jobs use every CPU core, and the dashboard ships inside the gem.

**Wurk is production ready.** It runs the background jobs of production apps today. What that rests on, so you can check it yourself:

- **No job lost when workers crash.** In our [crash test](https://github.com/developerz-ai/wurk/blob/main/docs/crash-test.md), nine workers were killed with `kill -9` while busy, six times over, and all 1,000 jobs finished every time.
- **Tested where you run it.** The integration tests use a real Redis, never a mock. CI runs the full suite on Ruby 3.2 and 4.0, on Rails 7.1 and 8.1, and on Redis, Valkey and Dragonfly.
- **Ready for the bad night.** Health probes, Prometheus metrics, rolling restarts, checks to run [before and after a cutover](https://github.com/developerz-ai/wurk/blob/main/docs/migrate-from-sidekiq.md#9-production-cutover), and a [runbook](https://github.com/developerz-ai/wurk/blob/main/docs/runbook.md).

Like Sidekiq Pro, Wurk runs a job at least once, so a crash can run one twice: [make jobs safe to repeat](https://github.com/developerz-ai/wurk/blob/main/docs/idempotency.md).

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://raw.githubusercontent.com/developerz-ai/wurk/main/docs/assets/dashboard-overview-dark.png">
    <img src="https://raw.githubusercontent.com/developerz-ai/wurk/main/docs/assets/dashboard-overview-light.png" alt="The Wurk dashboard: totals for processed, failed, expired and busy jobs, a chart of jobs processed and failed per minute over the last 24 hours, and counts of enqueued, retrying, scheduled and dead jobs" width="860">
  </picture>
</p>

- **New to background jobs?** The [quickstart](#quickstart) gets a job running in five steps.
- **On Sidekiq already?** Swap one line in your `Gemfile`: [migrating](#migrating-from-sidekiq).

## Quickstart

You need Ruby 3.2 or newer, a Rails app, and Redis 7.0 or newer.

**1. Start Redis.** Wurk connects to `redis://localhost:6379/0` unless `REDIS_URL` says otherwise.

```bash
docker run -d -p 6379:6379 redis:7.4   # or run your own redis-server
```

**2. Add the gem.**

```bash
bundle add wurk
```

**3. Write a job.** `Wurk::Job` is the same module, if you prefer the name.

```ruby
# app/jobs/greet_job.rb
class GreetJob
  include Sidekiq::Job

  def perform(name)
    logger.info "Hello, #{name}!"
  end
end
```

**4. Mount the dashboard.**

```ruby
# config/routes.rb
mount Wurk::Engine => "/wurk"
```

**5. Start the server, then enqueue from a second terminal.**

```bash
bin/rails server
bin/rails runner 'GreetJob.perform_async("world")'
```

`Hello, world!` appears in the server's output, and <http://localhost:3000/wurk> shows the job as processed. In development the workers start with the web server, one process per CPU core; `WURK_COUNT=1 bin/rails server` starts one.

Next: `GreetJob.perform_in(5.minutes, "later")` runs a job later, a job that raises is [retried with backoff](https://github.com/developerz-ai/wurk/blob/main/docs/retries.md), and `config.active_job.queue_adapter = :wurk` runs your [Active Job](https://github.com/developerz-ai/wurk/blob/main/docs/active-job.md) classes and mailers.

### Without Rails

```ruby
# app.rb
require "wurk"

class GreetJob
  include Sidekiq::Job

  def perform(name) = logger.info("Hello, #{name}!")
end
```

```bash
bundle exec wurk -r ./app.rb                                       # the worker
bundle exec ruby -r ./app.rb -e 'GreetJob.perform_async("world")'  # enqueue from a second terminal
```

`run Sidekiq::Web` in a `config.ru` serves [the same dashboard](https://github.com/developerz-ai/wurk/blob/main/docs/dashboard.md#without-rails-run-sidekiqweb).

## Running in production

Run the workers as their own process, and set `WURK_DISABLED=1` on the web process so it starts none:

| Command | What it runs |
|---|---|
| `bundle exec wurkswarm` | A parent that forks one worker process per CPU core (`WURK_COUNT` changes the number), restarts any that die, and replaces them one at a time on `SIGUSR1` |
| `bundle exec wurk` | One worker process |

- **Size your database pool first.** Jobs in flight = processes × threads (5 by default), and every process opens its own connections: [sizing](https://github.com/developerz-ai/wurk/blob/main/docs/migrate-from-sidekiq.md#2-concurrency-vs-parallelism-read-this).
- **Clustered Puma, Unicorn and Passenger never start workers**, because the server forks too. Use a worker process, or run worker threads inside the web process: [how](https://github.com/developerz-ai/wurk/blob/main/docs/running.md#under-a-preforking-web-server-puma-cluster-unicorn-passenger).
- **Without `fork`** (JRuby, TruffleRuby, Windows; untested in CI) only `wurk` and `config.wurk.embed_in_web` work.
- **The dashboard has no login of its own.** Put it behind your app's. With Devise:

  ```ruby
  # config/routes.rb
  authenticate :user, ->(user) { user.admin? } do
    mount Wurk::Engine => "/wurk"
  end
  ```

  [Authentication](https://github.com/developerz-ai/wurk/blob/main/docs/authentication.md) covers Basic auth, tokens, Sorcery, read-only mode and role-based access.

[Deployment](https://github.com/developerz-ai/wurk/blob/main/docs/deployment.md) covers systemd, Capistrano, Heroku, Docker, Kubernetes probes, rolling restarts and memory limits. The [runbook](https://github.com/developerz-ai/wurk/blob/main/docs/runbook.md) is for the night something breaks.

Wurk is production ready and runs background work at partner deployments, across many servers. Teams running billions of jobs a month on it recommend it; those volumes are user-reported, and no production throughput numbers are published yet.

## Migrating from Sidekiq

```diff
- gem "sidekiq"
- gem "sidekiq-pro", source: "https://gems.contribsys.com/"
- gem "sidekiq-ent", source: "https://enterprise.contribsys.com/"
+ gem "wurk"
```

Your job classes, initializers, `sidekiq_options` and `config/sidekiq.yml` stay as they are, and so does the command: Wurk ships `sidekiq` and `sidekiqswarm` executables. There is no data migration. Wurk picks up the queues, schedules, retries, batches and periodic loops Sidekiq left in Redis.

- **Cut over by draining:** stop Sidekiq's workers, confirm nothing is in flight, start Wurk. The [production cutover](https://github.com/developerz-ai/wurk/blob/main/docs/migrate-from-sidekiq.md#9-production-cutover) has every command, `wurk preflight` to check a live Redis first, and the way back. Only stock Sidekiq 8 may roll from one to the other, under the conditions listed there.
- **Keeping a `sidekiq-*` add-on gem?** It depends on `sidekiq`, which would install real Sidekiq next to Wurk. Satisfy it with the shim gem, pinned to the Wurk version you run:

  ```ruby
  gem "sidekiq", github: "developerz-ai/wurk", tag: "v1.27.0", glob: "ecosystem/sidekiq-shim/*.gemspec"
  ```

  sidekiq-cron, sidekiq-unique-jobs, sidekiq-failures, sidekiq-scheduler, sidekiq-status and sentry-sidekiq run their own test suites against Wurk in the [`ecosystem` CI job](https://github.com/developerz-ai/wurk/blob/main/.github/workflows/ecosystem.yml). sidekiq-throttled is unsupported. Treat other add-ons as untested; [the details and known limits](https://github.com/developerz-ai/wurk/blob/main/docs/idea/14-ecosystem-compat.md) are tracked.

The full guide is [docs/migrate-from-sidekiq.md](https://github.com/developerz-ai/wurk/blob/main/docs/migrate-from-sidekiq.md). On Solid Queue, GoodJob, Resque or Delayed Job today? [Start here](https://github.com/developerz-ai/wurk/blob/main/docs/migrate-from-activejob-backends.md).

## Features

Everything is in the one gem. The last column is the Sidekiq edition that has the feature; "Wurk only" means Sidekiq has no equivalent, so code that uses it does not run on Sidekiq unchanged ([what you give up by going back](https://github.com/developerz-ai/wurk/blob/main/docs/migrate-from-sidekiq.md#wurk-only-features-what-going-back-costs)).

| Feature | In Sidekiq |
|---|---|
| Threaded workers, [middleware](https://github.com/developerz-ai/wurk/blob/main/docs/middleware.md), [retries with backoff and the dead set](https://github.com/developerz-ai/wurk/blob/main/docs/retries.md) | OSS |
| Scheduled jobs, [Active Job adapter](https://github.com/developerz-ai/wurk/blob/main/docs/active-job.md), [iterable jobs](https://github.com/developerz-ai/wurk/blob/main/docs/iterable-jobs.md) | OSS |
| [Dashboard](https://github.com/developerz-ai/wurk/blob/main/docs/dashboard-guide.md), [Data API](https://github.com/developerz-ai/wurk/blob/main/docs/api.md), [testing modes](https://github.com/developerz-ai/wurk/blob/main/docs/testing.md), [profiling](https://github.com/developerz-ai/wurk/blob/main/docs/profiling.md) | OSS |
| [Reliable fetch](https://github.com/developerz-ai/wurk/blob/main/docs/reliability.md): a job survives `SIGKILL` | Pro |
| [Batches](https://github.com/developerz-ai/wurk/blob/main/docs/batches.md) with callbacks and nesting | Pro |
| [Reliable scheduler and client](https://github.com/developerz-ai/wurk/blob/main/docs/reliability.md), queue pause, job expiry | Pro |
| [StatsD / DogStatsD metrics](https://github.com/developerz-ai/wurk/blob/main/docs/metrics.md) | Pro |
| [Rate limiting](https://github.com/developerz-ai/wurk/blob/main/docs/rate-limiting.md): concurrent, bucket, window, leaky, points | Enterprise |
| [Periodic (cron) jobs](https://github.com/developerz-ai/wurk/blob/main/docs/periodic-jobs.md), fired once per tick across the fleet, on UTC unless you set a timezone | Enterprise |
| [Unique jobs](https://github.com/developerz-ai/wurk/blob/main/docs/unique-jobs.md) | Enterprise |
| [Argument encryption](https://github.com/developerz-ai/wurk/blob/main/docs/encryption.md) with key rotation | Enterprise |
| [Historical metrics](https://github.com/developerz-ai/wurk/blob/main/docs/metrics-history.md) | Enterprise |
| [Forked worker processes](https://github.com/developerz-ai/wurk/blob/main/docs/running.md) and rolling restarts | Enterprise |
| [Kubernetes probes and Prometheus `/metrics`](https://github.com/developerz-ai/wurk/blob/main/docs/deployment.md#kubernetes) | Wurk only |
| [HTTP API](https://github.com/developerz-ai/wurk/blob/main/docs/api-http.md) to enqueue and inspect from any language | Wurk only |
| [Job status, progress and results](https://github.com/developerz-ai/wurk/blob/main/docs/job-status.md) | Wurk only |
| [Flows](https://github.com/developerz-ai/wurk/blob/main/docs/flows.md): job graphs with piped results | Wurk only |
| [OpenTelemetry tracing](https://github.com/developerz-ai/wurk/blob/main/docs/telemetry.md) | Wurk only |
| [Cluster-wide concurrency cap per queue](https://github.com/developerz-ai/wurk/blob/main/docs/rate-limiting.md) | Wurk only |
| [Debounce and throttle](https://github.com/developerz-ai/wurk/blob/main/docs/unique-jobs.md) for bursts of the same job | Wurk only |
| [Per-job timeouts and deadlines](https://github.com/developerz-ai/wurk/blob/main/docs/retries.md) | Wurk only |
| [Worker topology in code](https://github.com/developerz-ai/wurk/blob/main/docs/configuration.md#topology) | Wurk only |
| [Built-in Sentry reporting](https://github.com/developerz-ai/wurk/blob/main/docs/sentry.md) | Wurk only |

The Wurk-only features that touch the job path are opt-in and cost no extra Redis round trip until you turn them on.

## Speed

Wurk is not ahead of stock Sidekiq. The published comparison (wurk 1.4.0 vs sidekiq 8.1.6, measured 2026-08-07) put it at 0.87×–1.02× of Sidekiq's throughput: parity on CPU-bound and I/O-bound jobs, behind on empty jobs and on boot time. That is a dated measurement, not a guarantee for today's gem. What forking gives you is several CPU cores under one supervisor with copy-on-write memory, not raw speed. Method, raw numbers and `bin/rake bench:vs_sidekiq` to run it yourself: [docs/benchmarks.md](https://github.com/developerz-ai/wurk/blob/main/docs/benchmarks.md).

## Documentation

- **[Running workers](https://github.com/developerz-ai/wurk/blob/main/docs/running.md)** and the **[configuration reference](https://github.com/developerz-ai/wurk/blob/main/docs/configuration.md)**: every option, environment variable, YAML key and flag.
- **[Secrets](https://github.com/developerz-ai/wurk/blob/main/docs/secrets.md)**, **[idempotency](https://github.com/developerz-ai/wurk/blob/main/docs/idempotency.md)** and **[job format](https://github.com/developerz-ai/wurk/blob/main/docs/job-format.md)**, for pushing jobs from other languages.
- **[Crash test](https://github.com/developerz-ai/wurk/blob/main/docs/crash-test.md)**: 1,000 jobs, nine workers killed, what arrived and what arrived twice, with the programs to repeat it.
- **[Website](https://developerz-ai.github.io/wurk/)**, **[wiki](https://github.com/developerz-ai/wurk/wiki)** with short orientation pages, and all of **[docs/](https://github.com/developerz-ai/wurk/tree/main/docs)**.
- **[API reference (YARD)](https://developerz-ai.github.io/wurk/api/)**, internal classes included. The supported surface is what the parity specs define: [OSS](https://github.com/developerz-ai/wurk/blob/main/docs/target/sidekiq-free.md), [Pro](https://github.com/developerz-ai/wurk/blob/main/docs/target/sidekiq-pro.md), [Enterprise](https://github.com/developerz-ai/wurk/blob/main/docs/target/sidekiq-ent.md).
- **[llms.txt](https://developerz-ai.github.io/wurk/llms.txt)**, the map for AI agents.

| Component | Minimum | Also tested in CI |
|---|---|---|
| Ruby | 3.2 | 4.0 |
| Redis | 7.0 | Redis 7.4 and 8, Valkey 8 and 9, Dragonfly 1.34 and 1.39 ([limits](https://github.com/developerz-ai/wurk/blob/main/docs/deployment.md#dragonfly)) |
| Rails (optional) | 7.1 | 8.1 |

## AI-maintained

Wurk is maintained by the [developerz.ai](https://developerz.ai) maintainer agent, the way a human maintainer looks after an open-source project, with the same rules for every author, org members included. It works in public as `developerz-ai[bot]` and marks every comment as bot-made. New features are designed and built by the team, humans and AI together.

| You open | What happens |
|---|---|
| an issue | Triaged. A bug report needs steps, expected, actual and version; the agent asks for what is missing and closes the issue after 60 days without an answer |
| a pull request | Reviewed by CodeRabbit and the agent, and merged by a maintainer once the required checks are green and nothing is left open in the review. When the next move is yours, the agent pings you, then closes it after 60 days |
| a change the project will not take: breaking the Sidekiq contract, a paid tier, an outside change to CI or release automation | Declined, with the rule quoted |
| a security report, a license question or a breaking change to Wurk's own API | A human decides |

Dependency updates go through the same checks and review. Every Monday the agent judges whether gem users would get something from a release; if so it opens the version bump, and merging that publishes the gem ([RELEASE.md](https://github.com/developerz-ai/wurk/blob/main/RELEASE.md)). The policy it runs on is committed: [`.dz/maintainer/maintainer.yml`](https://github.com/developerz-ai/wurk/blob/main/.dz/maintainer/maintainer.yml).

**Why it exists.** Reliable fetch, batches, rate limiting and cron are basics, and they should be free software. Sidekiq pays for human maintenance with its paid tiers, which is an honest trade. Wurk makes another one: maintenance by AI, checked by an independently written parity suite that blocks merges. [The longer version](https://github.com/developerz-ai/wurk/blob/main/docs/idea/01-overview.md#why-wurk-exists). If you need a commercial support contract, buying Sidekiq's is a good answer.

Also from developerz.ai: [Ultimate](https://github.com/developerz-ai/ultimate), a full-stack TypeScript framework built for coding agents.

## Contributing

Issues and pull requests are welcome. [CONTRIBUTING.md](https://github.com/developerz-ai/wurk/blob/main/CONTRIBUTING.md) has the setup, test layers and conventions. Report vulnerabilities privately: [SECURITY.md](https://github.com/developerz-ai/wurk/blob/main/SECURITY.md).

## License

MIT, see [LICENSE](https://github.com/developerz-ai/wurk/blob/main/LICENSE). Wurk is an independent reimplementation of the Sidekiq API and wire format; it neither vendors nor links against Sidekiq, which is LGPL-3.0. "Sidekiq" is a trademark of Contributed Systems, LLC. Wurk is not affiliated with or endorsed by them. The reasoning is in [docs/compatibility.md](https://github.com/developerz-ai/wurk/blob/main/docs/compatibility.md).
