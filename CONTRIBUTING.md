# Contributing to Wurk

Thanks for helping make Wurk better. This guide covers local setup, the test
layers, and the conventions a change has to follow to merge.

## Setup

```sh
git clone https://github.com/developerz-ai/wurk
cd wurk
bin/setup          # gem + frontend (bun) deps + dashboard bundle + dummy app db:prepare
```

You'll need **Redis ≥ 7.0** (tests use real Redis, never a mock) and
[**bun**](https://bun.sh). `eval "$(bin/redis env)"` starts a private Redis for this
checkout and points `REDIS_URL` at it, so the tests never touch data on `:6379`. Bun is not only for frontend work: the engine
tests render the dashboard shell, so the SolidJS SPA under `frontend/` has to be
built before they can run. `vendor/assets/dashboard/` is gitignored rather than
committed, so a fresh clone has no bundle — `bin/setup` installs the frontend
deps and builds the bundle whenever bun is on PATH, re-stamping it after a
version bump; only when bun was absent does the first `bin/rake test` build it.

Consumers of the published gem run neither Node nor bun: the bundle is baked
into `vendor/assets/` at release time and ships inside the gem.

`bin/setup` installs the dummy app's gems where the root bundle already lives, so Rails
is not installed twice. Only when that place cannot be written does it fall back to a
project-local path, `test/dummy/vendor/bundle`.

## Dashboard development (live reload)

```sh
bin/dev            # Redis + Vite (SolidJS HMR) + the dummy Rails host
```

Open <http://localhost:3000/wurk>. `bin/dev` uses `REDIS_URL` when it is set, or else
starts a private Redis for this checkout (never the shared `:6379`; `bin/redis down dev`
removes it), runs the Vite dev server, and boots
`test/dummy` with `WURK_VITE_DEV=1` so the dashboard shell pulls modules and the
HMR client straight from Vite. Edit anything under `frontend/src` and the browser
updates instantly — no rebuild, no gem repackage.

- `NO_VITE=1 bin/dev` serves the prebuilt bundle instead (run
  `bin/rake frontend:build` first) — useful to sanity-check the shipped artifact.
- `PORT` / `VITE_PORT` override the defaults (3000 / 5173).
- A version bump leaves the built bundle stamped with the old version. `bin/rake test`
  stops and says so, and `NO_VITE=1 bin/dev` warns: run `bin/rake frontend:build`
  (re-running `bin/setup` heals a stale bundle too).

Frontend unit + integration tests (Vitest, SolidJS Testing Library) run with
`bun run test` in `frontend/`.

## Running the tests

`bin/doctor` lists what this machine is missing. **`bin/check` is the one to
remember.** On 4 cores or more it runs lint, the suite and parity side by side, prints
a line per stage with its wall clock, and shows the whole log of each stage that failed.
On fewer cores the stages take turns:

```sh
bin/check changed  # what the files changed since main can break, matched by name; quicker, not the gate
bin/check fast     # rubocop + anchors + unit tests    — the inner loop
bin/check          # rubocop + anchors + frontend + full suite + parity  — run this before opening a PR
bin/check full     # ...plus the ecosystem suites and the two python-client
                   # stages: the unittest suite, then the build in an isolated
                   # venv. Both are skipped with a notice when python3 is not on
                   # PATH, and the venv build is skipped with a notice of its own
                   # when the venv cannot bootstrap pip
```

It refuses to start without a local Redis and tells you how to get one. A green
`bin/check` is close to the answer CI will give you — the equivalence is not
total, so here is exactly where it stops. CI's `python-client` job in
`.github/workflows/test.yml` and the ecosystem suites are matched only by
`bin/check full`, and the python stages only on a box where python3 is on PATH.
CI's `spec-docs` job does have a local equivalent: the suite stage runs
`test/unit/spec_docs_test.rb`, which asserts the same three spec docs exist
and are non-empty. `typescript-client` has one only in `bin/check changed`, when
`clients/typescript/` changed. These CI jobs have no local equivalent: the two clients'
`e2e` jobs, `actionlint`
(workflow lint), `zizmor` (workflow security audit), the `compat` legs (the gemspec Ruby
floor on a PR; on `main` and weekly also the oldest supported Rails, Redis 8, Valkey 8 and
9, Dragonfly 1.34 and 1.39), `mixed fleet` (stock Sidekiq next to Wurk), `dragonfly-native`,
the weekly `canary`, the `topology` leg in `.github/workflows/topology.yml`
(Valkey 8, TLS, ACL, Sentinel) and the `bench vs base` job in
`.github/workflows/bench.yml` (the head-vs-base benchmark comparison —
`bin/rake bench` runs the benchmarks, not the comparison). They report on the
PR next to the gate; a green `bin/check` says nothing about them.

### Guards and docs-only changes

`test/guards.txt` lists every test that reads docs, policy or workflow files.
`bin/rake test:guards` runs just those, in about a minute, and it is the first thing
worth running after editing a doc or a workflow. A pull request that touches only docs,
policy, `clients/` or `examples/` (the exact list is `DOCS` in
`test/unit/guard_manifest_test.rb`) runs those instead of the full suite. On a code change
a `guards` job answers first; nothing waits for it.
`test/unit/guard_manifest_test.rb` fails if a test that reads docs is missing from
the list.

### Two runs on one machine

Each run holds a lock on the Redis DBs it uses, `WURK_TEST_DB_OFFSET + 1` up to
`WURK_TEST_DB_OFFSET + NCPU`. A second run that overlaps stops with exit 75 and names
the holder. Keeping keys apart does not keep CPU apart, so a run that shared the
server also says so when it ends: re-run a wall-clock failure from such a run on an
idle box before debugging it.

### Exit codes

`bin/check` exits with one of four codes — CI treats anything but `0` as a
failed run.

With no argument, mode defaults to `pr` (the same path `bin/check pr` takes).

| Exit | Trigger |
|---|---|
| `0` | Every stage passed, OR `-h` / `--help` / `help` printed the help block without running any stage. |
| `1` | At least one stage reported failure. |
| `64` | Unrecognised mode argument — anything other than `''`, `pr`, `fast`, `changed`, `full`, `-h`, `--help`, or `help`. |
| `75` | No bundler on `PATH` — the environment cannot run the Ruby gate at all. |
| `75` | Bundler is on `PATH` but the gems are not installed — `bin/setup` has never run here. |
| `75` | No Redis at `REDIS_URL`. When that is unset, the private server from `bin/redis` is used, and never `:6379`. |
| `75` | No `bun` on `PATH` — frontend gate cannot execute. |
| `75` | `changed` only: no `main` to compare with, or no `node` on `PATH` for a change to `clients/typescript/`. |

`75` is the platform's "preconditions unmet" code, and all five triggers share it
on purpose: none of them says anything about the diff. A gate that cannot reach its Redis,
or cannot find the bundler it runs every stage through, has established NOTHING —
so it must not exit `1`, which means "the gate ran and judged the change". An
automated maintainer reads `1` as a red diff and sends its agent hunting a bug
nobody wrote.

### Env knobs

- `SKIP_LINT=1` — drop the rubocop stage.
- `SKIP_PARITY=1` — drop the parity oracles stage.
- `SKIP_FRONTEND=1` — drop the frontend stage (typecheck + oxlint + vitest in `frontend/`).
- `CHECK_SERIAL=1` — one stage at a time, output as it comes.
- `NCPU=<n>` — see [Worker count](#worker-count) below for the trade-off (ceiling 14).

The individual tasks, when you want one:

| Task | Command |
|---|---|
| Full suite (parallel) | `bin/rake test` |
| A single file | `bin/rake test TEST=test/path/to/file_test.rb` |
| A single test by name | `bin/rake test TEST=test/foo_test.rb TESTOPTS="--name=/pattern/"` |
| Parity suite (independently written oracles) | `bin/rake test:parity` |
| Ecosystem compatibility | `bin/rake test:ecosystem` |
| Python client tests | `python3 -m unittest discover -s clients/python/tests -v` |
| Python client build | `venv="$(mktemp -d)" && python3 -m venv "$venv/v" && "$venv/v/bin/python" -m pip install ./clients/python` — always a throwaway venv, never a bare `pip install` into the active interpreter (`bin/check` builds the same venv, with `--quiet`) |
| Coverage gate | `COVERAGE=1 bin/rake test` |
| Benchmarks | `bin/rake bench` |
| Lint | `bundle exec rubocop --parallel` |

### Worker count

The suite forks half the machine's cores as parallel workers — floored at 1,
capped at 4 (`Wurk::Test::DEFAULT_NCPU` in `test/test_helper.rb`) — each on its
own Redis logical DB. That is deliberately below the core count: the integration layer boots real
swarms (4 children × 5 threads apiece), so one worker per core oversubscribes and
starts failing on wall clock rather than on assertions. `NCPU=<n>` raises it if
your machine has headroom (ceiling 14, the number of isolated DBs); `NCPU=1` is
how to chase an ordering flake.

**Lower it on a machine that is doing something else.** The default is sized for
a machine this suite has to itself, and a host that is also running other work is
not that machine: the cores the default leaves free are already taken, and the
suite starts reporting the host's load as red tests. The
measured case is the platform's coding boxes — 4 cores at 1.80 GHz, several agent
sessions at once, this suite taking 366-734s against 209s on a quiet machine, and
a baseline on the unmodified checkout going red while CI on the same SHA was green
(measured at the old flat 4 workers). The default
now resolves to 2 there; `NCPU=1` lowers it further, and that belongs in the host's
environment rather than in this repo, which cannot see it.

The engine tests render the dashboard shell, which needs the precompiled SPA.
That bundle is built rather than committed, so a fresh clone has none — `bin/setup`
builds it, and only when bun was absent does the first `bin/rake test` build it
once (roughly 4s) and say so. Later runs skip it. If you change anything under
`frontend/src`, rebuild explicitly with `bin/rake frontend:build`; the automatic
rake build still covers only "no bundle at all" — `bin/setup` covers staleness.

## Profiling a slow path

```sh
bin/profile                 # fetch+execute, CPU samples, real Redis
bin/profile enqueue         # the client push path
bin/profile fetch --alloc   # allocation counts — what feeds the GC
bin/profile fetch --dump    # keep tmp/profile.dump for `stackprof --method ...`
```

`bin/rake bench` tells you *that* something regressed; this tells you *where*.
Both drive the real fetcher, processor, and round trips — a stubbed hot path
only profiles the stub.

Test layers:

- **unit** — plain Ruby classes in isolation.
- **engine** — boots the dummy Rails app in `test/dummy/`.
- **integration** — real forks + real Redis.
- **parity** (`test/parity/`) — independently written oracles for the documented
  Sidekiq behaviour, pinned to the upstream revision in `test/parity/.sidekiq_sha`.
  These are **oracles**: if Wurk diverges, Wurk is wrong unless the divergence
  is explicitly documented as intentional.
- **ecosystem** — third-party Sidekiq gem suites run against Wurk.

Never mock Redis in integration or parity tests. Each parallel worker runs on
its own Redis logical DB (1–14; 15 is reserved for fixed-DB tests, 0 is never
touched) and `teardown` runs `FLUSHDB`, so concurrent test classes never see
each other's keys.

## Conventions

Agent rules live in `CLAUDE.md` (`AGENTS.md` is a symlink), with detail in `lib/CLAUDE.md`,
`test/CLAUDE.md`, `.github/CLAUDE.md` and `frontend/CLAUDE.md`. Keep the root under 12,000
chars. `.claude/README.md` covers the hooks, and what to do when one refuses something
legitimate.

These are non-negotiable — they're what keep Wurk a true drop-in:

- **Wire-compat is sacred.** Never change a Redis key, JSON field, or
  sorted-set score format. If an optimization would break compatibility, drop
  the optimization.
- **SOLID, especially SRP.** One reason to change per class — Manager owns
  lifecycle, Fetcher owns the Redis pop, Processor owns middleware + perform,
  Client owns enqueue.
- **Match the spec.** Any public Sidekiq surface must match
  `docs/target/sidekiq-{free,pro,ent}.md` exactly.
- **Frozen string literals everywhere**; per-fork Redis pools (never share a
  socket across a fork).
- **Comments explain non-obvious _why_**, never restate the code.
- **Coverage**: SimpleCov **line** and **branch** coverage on `lib/` must both
  stay ≥ 90%, and both are blocking. The floors are in
  `test/support/coverage_profile.rb`. In CI three shards each measure a part and
  `rake test:coverage_gate` merges them. Branch was ratcheted from ~78% to ≥90%
  in #67 — keep new code at parity.

## How this project is maintained

Wurk is AI-managed. The [developerz.ai](https://developerz.ai) maintainer agent
triages issues, reviews pull requests, and lands dependency updates;
every comment it posts is marked as coming from a bot. What that means for you:

- **Issues.** A bug report needs steps, expected, actual and version. If the
  agent asks for one of them and hears nothing, it reminds you and closes
  the issue after 60 days. Answer on the closed issue and it reopens. Separately,
  issues quiet for 60 days are swept: the agent posts a comment before closing,
  never closes first. As the reporter, reply to keep your issue open.
  <!-- Updated by editor:policy[bot]. -->
- **Pull requests.** A maintainer merges your PR when the required checks are green and the
  review has nothing left open, provided every commit is attributed to a
  GitHub account (step 1 under [Pull requests](#pull-requests)).
  The `main-protection` ruleset is the single authority for which checks a merge
  requires — read the live list with `gh api repos/developerz-ai/wurk/rulesets`
  rather than trusting any copy in the docs. When the next move is yours (a red
  required check, an open review thread, a conflict), the agent pings you and
  closes the PR after 60 days without a move from you. Push or reply and it picks
  the PR back up.
- **A "no" comes early and with a reason.** A change the project will not take
  (see [Conventions](#conventions) and the `non_goals` list in
  `.dz/maintainer/maintainer.yml`) is closed with the rule it ran into, not left
  open.
- **Not every comment gets a reply.** A "+1" or a thanks is read and left alone.
- **A human decides** on security reports, license questions and breaking changes. Report a
  vulnerability privately through the repository's Security tab, not in an
  issue.

New features are still designed and built by the team, humans and AI together.
Open an issue before a large feature PR so the direction is agreed first.

## Pull requests

1. Commit with an email linked to your GitHub account
   (`git config user.email` matches the address on
   <https://github.com/settings/emails>). The repo's `main-protection` ruleset
   sets `require_extra_approval_for_unattributed_changes: true`, so any commit
   in your PR not attributed to a GitHub account adds a human approval
   requirement on top of the zero the ruleset otherwise asks for — this repo
   otherwise never asks for one, so the PR will silently park instead of
   auto-merging. See `.dz/maintainer/maintainer.yml` for the ruleset citation.
2. Branch off `main`.
3. Keep the change focused; add tests at the right layer.
   A user-visible change adds its line to `docs/changelog/unreleased.md`.
4. Run `bin/check` (or `bin/check full` if you touched the compat surface or
   anything under `clients/python/`). For `clients/typescript/`, run `bun test` and
   `bun run typecheck` there.
5. Open the PR — the suite runs on the newest Ruby + Rails, split over three shards
   with the coverage gate in the job after them, plus the parity oracles, rubocop,
   the frontend suite, and one compat leg that runs the same suite on the gemspec
   Ruby floor. The other compat legs (Rails 7.1, the oldest supported; Redis 8; Valkey
   8 and 9; Dragonfly 1.34 and 1.39) run after the merge, on pushes to `main`, and weekly. The bench bot comments per-benchmark deltas. A
   regression past the noise-adjusted 5% threshold (or a baseline benchmark
   missing on head) is flagged in that comment and fails the `bench vs base`
   job, so the PR shows a red job. Bench is advisory all the same: that job is
   not a required check, because hosted-runner noise would make a hard gate
   flaky, so it does not block the merge — it is yours to explain or fix.
6. Don't `--no-verify` past a failing hook — fix the hook.

By contributing you agree your work is licensed under the project's
[MIT License](LICENSE), and to follow the
[Code of Conduct](CODE_OF_CONDUCT.md).
