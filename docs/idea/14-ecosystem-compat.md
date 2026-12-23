# Ecosystem Compatibility

Drop-in for Sidekiq is not just the Sidekiq gem itself. A 100% drop-in claim means the **Sidekiq ecosystem** of third-party gems built on top of Sidekiq's API also works unchanged against Wurk.

This is testable, and it's the strongest possible proof of compat.

## Status today

| Gem | Upstream suite runs against Wurk in CI? |
|---|---|
| sidekiq-cron | **Yes** — on PRs that change a filtered path (the workflow is path-gated), in the [`ecosystem` job](../../.github/workflows/ecosystem.yml), pinned in [`test/ecosystem/sidekiq-cron/PIN`](../../test/ecosystem/sidekiq-cron/PIN) |
| sidekiq-unique-jobs | **Yes**, same job, pinned in [`PIN`](../../test/ecosystem/sidekiq-unique-jobs/PIN). Leaves out the one spec file that needs a Toxiproxy service. |
| sidekiq-failures | **Yes**, same job, pinned in [`PIN`](../../test/ecosystem/sidekiq-failures/PIN). Leaves out the test for upstream's ERB home page under a bare Rack `Sidekiq::Web`, adds `Sec-Fetch-Site` to the suite's requests, and uses a [test-only adapter](../../test/ecosystem/sidekiq-failures/adapter.rb) for one assertion on Processor internals. |
| sentry-sidekiq | **Yes**, same job, pinned in [`PIN`](../../test/ecosystem/sentry-sidekiq/PIN). A [test-only adapter](../../test/ecosystem/sentry-sidekiq/adapter.rb) covers the suite's reach into a private ivar. |
| sidekiq-scheduler | **Yes**, same job, pinned in [`PIN`](../../test/ecosystem/sidekiq-scheduler/PIN). Leaves out the example for upstream's ERB home page, adds `Sec-Fetch-Site` to the suite's requests, and uses a [test-only adapter](../../test/ecosystem/sidekiq-scheduler/adapter.rb) for a config it builds with no queues and assigns to a private ivar. |
| sidekiq-status | **Yes**, same job, pinned in [`PIN`](../../test/ecosystem/sidekiq-status/PIN), with nothing left out. [What the harness prepares, and what its tab cannot do inside the dashboard](#sidekiq-status). |
| sidekiq-throttled | **Unsupported**, [and why](#sidekiq-throttled). |
| every other gem below | **No**, untested on Wurk in CI. opentelemetry-instrumentation-sidekiq and rspec-sidekiq were measured by hand and are not in the job: the first needs a password-protected Redis and asserts `BRPOP`, the second's failing matchers assume stock's Enterprise and ActiveJob internals. |

Each gem in the job also runs a [`boot_check.rb`](../../test/ecosystem/boot_check_support.rb): the gem loaded into the real `sidekiq` and `wurkswarm` executables, with the swarm preload on and off and with fake testing mode switched on at load. A gem's suite passing does not prove the gem runs. sidekiq-cron's suite stayed green while Wurk's Launcher overwrote the `@cron_poller` the gem's prepend had just set, so no cron job ever fired in a real server: the suite never boots a Launcher. `test/ecosystem/sidekiq-cron/boot_check.rb` starts the real `sidekiq` executable with the gem loaded and asserts ticks. Any gem that hooks process lifecycle needs a check like it.

Keeping any add-on gem needs the git-only [`sidekiq` shim gem](../../ecosystem/sidekiq-shim/README.md), because every one of them declares `add_dependency "sidekiq"`. A user keeping an untested gem should prove it in staging before production. The native replacements Wurk ships (periodic loops, `unique_for:`, `track:`, rate limiters) are the supported path, and the migration guide documents how to move live sidekiq-cron schedules and sidekiq-unique-jobs locks across a cutover ([`docs/migrate-from-sidekiq.md` §6](../migrate-from-sidekiq.md#6-third-party-gem-mappings)).

## What we aim to test against

The gems below are widely used and depend on Sidekiq's public surface in ways that exercise different parts of the API. If they work, Wurk is genuinely drop-in. This is the target matrix, not the current one — see [Status today](#status-today).

| Gem | What it exercises |
|---|---|
| sidekiq-cron | Periodic jobs built on Sidekiq scheduler — uses Sidekiq::Worker, scheduler enqueue, Web UI extension hooks |
| sidekiq-unique-jobs | Unique-job middleware — exercises client and server middleware chains, sidekiq_options |
| sidekiq-scheduler | Alternative scheduler — exercises Sidekiq.configure_server, internal API |
| sidekiq-status | Job status tracking — middleware chains, Sidekiq::Worker hooks |
| sidekiq-failures | Failure tracker — Sidekiq::Failures hook, Web UI extension |
| sidekiq-batch (the OSS one) | Batches without paying Pro — Redis key schema |
| activejob-uniqueness | ActiveJob layer uniqueness — verifies the ActiveJob adapter shape |
| sidekiq-pro-like gems / sidekiq-grouping | Bulk patterns — client middleware, Redis bulk ops |

This list grows over time. New ecosystem gems are added when they demonstrate Wurk is missing a Sidekiq behavior.

## How we test

A dedicated CI job runs each ecosystem gem's own test suite **against Wurk** instead of Sidekiq. Mechanism:

- A small wrapper sets up a bundle with the ecosystem gem and points it at Wurk via the same require alias trick that makes Wurk drop-in for end users.
- The wrapper runs the gem's published test suite.
- The job passes only if the suite passes unchanged.

If a gem's suite fails, the failure is the spec — we either fix Wurk to match Sidekiq's behavior the gem relies on, or document the divergence as an intentional incompatibility (rare and a last resort).

A harness is added to `test/ecosystem/` only when it is green. `test:ecosystem` is not a required merge check (the live required set belongs to the `main-protection` ruleset) — it runs on PRs that touch a filtered path and reports there, but it never gates a merge. A permanently red suite would still train everyone to ignore the signal, so until the gap is closed the pin and the exact blocker live here instead.

## sidekiq-status

Pinned at `kenaniah/sidekiq-status` v4.0.0, not `utgarda/sidekiq-status`: that repo is archived, its last release (v1.1.4, 2019) drives Sidekiq 5 APIs Sidekiq 7 removed (`Sidekiq.options`, `Sidekiq::RedisConnection.create`, `Sidekiq::CLI.instance.run`), and it fails against real modern Sidekiq too, so it cannot be an oracle for Wurk. All 50 examples run, without an adapter. [`prepare`](../../test/ecosystem/sidekiq-status/prepare) edits four things:

- `FLUSHALL` becomes `FLUSHDB`, as the harness owns one DB.
- The web spec's requests get `Sec-Fetch-Site`, as sidekiq-failures' and sidekiq-scheduler's do ([why](#behaviour-a-gems-suite-cant-pin)).
- `start_server`, the helper that forks a worker around an example, waits for the queues to drain (at most 30s) before it sends TERM. Upstream sleeps 0.2s, to let the jobs be picked up. Wurk took about 0.85s from fork to first job on a loaded machine, so TERM reached a worker that had fetched nothing: the `.stop!` example found its job still queued, and the example for the worker's `:expiration` read the TTL the client had set, which passes on a fast machine whether or not the job ran. No job was lost, and `.stop!` works; the boot check stops a running job in a real worker.
- The example for "Remove" waits for the worker's `complete` as well as `queued` and `working`. Without that, `complete` could be written after the delete and bring the status back; it did once in four full runs on a loaded machine. The race is in the example, whatever runs the job.

**Its tab.** Opened in a browser with a job in every state:

- On a standalone `Sidekiq::Web` mount (`/sidekiq/statuses`), in Rails or bare Rack, all of it works: list, detail, sorting, filter, "Retry Now", "Remove", styles.
- Embedded in the dashboard's own tab, the list and the detail page render, unstyled. Sorting, the status filter and both buttons do not work. The gem writes page-relative URLs (`action="statuses"`), which the browser resolves against the dashboard's address instead of the embedded page's, serves its stylesheet from a `/assets` middleware that only a standalone mount reaches, and needs its script for the filter, which the dashboard never runs. Use the standalone page for those.

Wurk's native `track:` (`Wurk::Status`) is a separate feature on separate keys ([job status](../job-status.md#coexistence-with-sidekiq-status)).

## sidekiq-throttled

Not supported, and not a target. Measured on v2.1.0 (`c799ca301876efef9dc76c870536df684d3ed53c`):

- A job class that includes it raises `NoMethodError` for `sidekiq_class_attribute`, which upstream has and Wurk does not. Wurk leaves that gap open on purpose: a loud failure at boot is better than what follows it.
- With a stand-in for that method, the gem does patch the fetcher (`Sidekiq::BasicFetch` is Wurk's reliable fetcher), and its default `requeue: { with: :enqueue }` pushes a throttled job back without taking it off the process's private list. It cleans up only for a unit of work whose class is `Sidekiq::Pro::SuperFetch::UnitOfWork`, by name. Twenty throttled jobs left 1,253 and 639 stale private-list entries in two runs. To the reaper each of those is an orphan once that process dies, and goes back on its queue: a job that already ran would run again (read from the reaper's rules, not run to that point).

Use [`Sidekiq::Limiter`](../rate-limiting.md), or `config.global_concurrency` to cap a whole queue across processes. `wurk preflight` names the gem when a bundle holds it.

## sidekiq-unique-jobs

In the job since this harness landed, pinned at v8.1.0. The suite hardcodes `localhost:6379`, DB 0, and flushes it before every example, so [`prepare`](../../test/ecosystem/sidekiq-unique-jobs/prepare) points every connection at the harness's DB. Its `rake rspec` task names darwin-only formatters, so [`COMMAND`](../../test/ecosystem/sidekiq-unique-jobs/COMMAND) runs upstream CI's own command. Leaves out `spec/integration/until_and_while_executing_spec.rb`, which needs a Toxiproxy service. `lib/wurk/job_set.rb` and `lib/wurk/sorted_entry.rb` carry the two behaviours this gem depends on and that used to lose jobs.

Wurk also carries the gem natively (`Wurk::UniqueJobs`, `docs/unique-jobs.md` §13). The [`sidekiq-unique-jobs-native`](../../test/ecosystem/sidekiq-unique-jobs-native/COMMAND) harness bundles no gem and runs this harness's real-worker `lock_scenarios.rb` and `boot_check.rb` on the native copy, unchanged, then `interop.rb`: a pod on the real gem (pinned here) and a pod on the native copy on one Redis, each held to the other's digests and locks. The gem's own rspec suite is not run against the native copy: its support files drive the gem's internals (its Lua scripts by name with their ARGV layout, a redis-rb style connection, `SimulateLock`), not the `lock:` DSL, so passing it would mean reimplementing those internals, not the gem's behaviour.

## Behaviour a gem's suite can't pin

sidekiq-cron 2.3.1's web suite sets `c[:csrf] = false` and POSTs with no `Sec-Fetch-Site`, and 9 of its tests fail on Wurk for that. Stock 8.1.5 answers those same requests with 403 when probed from outside, so Wurk keeps the gate: the pinned 2.4.0 is green, and a browser on plain HTTP sends no such header, so that posture would open real CSRF.

## Why this matters

- It's the most credible "100% drop-in" claim possible — verified against real third-party consumers.
- It catches subtle API drift that pure self-tests would miss (private-ish methods third parties came to depend on).
- It surfaces decisions: when a third-party gem relies on Sidekiq internals, we either expose those internals as a public Wurk API or deprecate the dependence with the gem's author.

## Tracking

Planned, not built: a status page on the docs site listing every gem in the matrix, its current pass/fail state, and the Wurk version it last passed against. Until it exists, [Status today](#status-today) above and `test/ecosystem/` are the record.
