# Overview

## What

A Ruby background job processor implementing the complete public API of Sidekiq OSS + Sidekiq Pro + Sidekiq Enterprise. Wire-compatible: same Redis keys, same job JSON, same Ruby DSL.

Not "Sidekiq-compatible enough." Bit-for-bit on the public surface.

## The value prop (one sentence)

**100% API-compatible with Sidekiq + Pro + Enterprise, free forever.**

That's the entire pitch. Every other claim in this project exists to support it — including the third pillar below, which is how the first two are kept honest rather than a selling point of its own.

## The three pillars (must all be true)

1. **100% drop-in.** Swap one gem line. Existing jobs, batches, limiters, cron entries, Redis data — all continue to work untouched. Third-party gems built on Sidekiq's API should work against Wurk through its `sidekiq` shim gem. sidekiq-cron, sidekiq-unique-jobs, sidekiq-failures, sidekiq-scheduler, sidekiq-status and sentry-sidekiq run their own suites against Wurk in CI; the rest are tracked in [14-ecosystem-compat.md](14-ecosystem-compat.md).
2. **Free.** Pro features (batches, reliable fetch, queue pause, statsd, search). Enterprise features (rate limiters, cron, unique jobs, encryption, historical metrics, swarm, rolling restart, leader election). No license fees, ever.
3. **Measured and optimized.** Real multi-process parallelism. Optimized Redis path with BLMOVE, Lua bulk ops, pipelining. Per-fork connection pools. Hot-path allocations minimized. Two benchmark suites, and only one of them gates: `rake bench` compares Wurk against its own past self and flags a >5% regression on the PR (bench bot comment; not a required check); `rake bench:vs_sidekiq` compares against stock Sidekiq and gates nothing, so a green CI says nothing about Sidekiq. Wurk is **not** currently faster than stock Sidekiq — roughly 0.87×–1.02× depending on workload shape and process configuration, with parity on CPU- and I/O-bound jobs and still behind on framework overhead (noop) and boot time. See 06-performance.md and `docs/benchmarks.md`.

## Who it's for

- Teams paying for Sidekiq Pro ($995/yr) and/or Enterprise ($3,000+/yr) who want $0.
- Rails apps that don't want a separate worker deployment — Wurk forks workers from the existing Rails process.
- Anyone hitting Sidekiq's throughput ceiling and ready to use real forks instead of just threads.

## Non-goals

- A new job DSL. We implement Sidekiq's.
- A different Redis schema. Wire-compat is the whole point.
- Replacing ActiveJob. We sit underneath it.

## Why Wurk exists

Infrastructure this basic should be free software. A Rails app shouldn't need a licence key to get reliable fetch, batches, rate limiting, or cron. Those are table stakes, not a premium tier, and the free-software tradition is that the best tools belong to everyone who runs them.

What has made that hard is maintenance: someone has to be paid to do it. Sidekiq funds a decade of *human* maintenance through its paid tiers, which is an honest trade. Wurk makes a different one: it is maintained **by AI**. Every author's issues and pull requests, the team's own included, and dependency updates are handled end to end by the developerz.ai maintainer agent, which also judges each Monday whether a release is due. The implementation, parity suite, docs and benchmarks are written and kept current by AI agents working with the team, which designs the features. A fix, a doc update, or a version bump is no longer somebody's week, which is what makes it practical to:

- ship the entire Pro + Enterprise surface with no tier, no flag gate, and no license check;
- keep parity honest mechanically rather than by hand: an independently written oracle suite, pinned to a documented Sidekiq revision, plus the upstream suites of four ecosystem gems;
- keep adding surface Sidekiq doesn't have;
- publish the measured comparison against stock Sidekiq [as measured](../benchmarks.md), including the unflattering numbers. It is a published measurement, not a per-release CI run.

DHH makes the broader version of this argument in [Let the agents democratize open source](https://world.hey.com/dhh/let-the-agents-democratize-open-source-9fd630a9): open source fought for everyone's right to change the software they run, and refusing agent-written code re-erects the gate it spent decades tearing down. His subject is contributions; ours is maintenance, which is the same economics from the other end. The reason a licence key guards batches and cron is not that the code is precious, it's that somebody had to be paid to keep it working. Drop that cost and the tier stops being necessary.

What makes it work in practice is that the agents run inside machinery built to check them:

- The parity suite is a merge-blocking check.
- The four gems' upstream suites run against Wurk on pushes to `main`, weekly, and on pull requests that change their harness. They report; they do not gate a merge.
- The `rake bench` regression check flags deltas past a noise-adjusted threshold as an advisory comment on the pull request.
- The release lane derives its own tag from `Wurk::VERSION`, so the two can't drift apart, and publishes the gem before it cuts the tag ([RELEASE.md](../../RELEASE.md)).

When a gate catches something, the fix is to make that class of mistake structurally impossible rather than to slow the agents down.

Wurk is MIT and stays that way. If what you need is a commercial support contract and a human on the other end of an email, buying that is a perfectly good answer.

## "AOSP for Sidekiq"

Public API + behavioral spec, independent implementation (not a clean room: see [compatibility.md](../compatibility.md)). Same end-user surface, independent code.

## Drop-in means

Every Sidekiq class name continues to work via aliases inside Wurk. Existing `include Sidekiq::Worker`, `Sidekiq::Batch.new`, `Sidekiq.configure_server`, `Sidekiq::Limiter.concurrent(...)` — all unchanged. Existing Redis data picked up on first boot. Third-party Sidekiq gems keep their code and need one extra `Gemfile` line, the shim. Migration is: change gem name, drain Sidekiq, start Wurk.
