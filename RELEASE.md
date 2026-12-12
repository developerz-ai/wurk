# Releasing Wurk

Wurk follows [Semantic Versioning](https://semver.org/). The version of record is
`Wurk::VERSION` in `lib/wurk/version.rb`; the gemspec reads it directly.

The dashboard bundle under `vendor/assets/dashboard/` is **built, not committed**
(it's git-ignored). It must be freshly baked before the gem is packaged so the
precompiled SPA ships inside the gem — consumers never run Node.

Releases publish from CI via **RubyGems Trusted Publishing (OIDC)** — there is no
long-lived `GEM_HOST_API_KEY` secret anywhere. The release workflow exchanges
GitHub's short-lived OIDC token for a scoped RubyGems credential at push time.

## The one rule: the tag is an output, not an input

**Nobody tags a release — CI does, and only after the gem is live.**

`Wurk::VERSION` is the single source of truth. Bumping it on `main` is the
trigger; the tag name is *derived* from it
(`ReleaseHelpers.git_tag_for`), and it is cut last, once RubyGems has accepted
the `.gem`. Three properties fall out of that ordering, and each one closes a
failure this repo actually hit:

- **A tag and a version can never disagree**, because one is computed from the other.
- **Every tag has a gem behind it**, so GitHub's "Latest" can never contradict RubyGems.
- **A run that fails before the push leaves nothing behind, and one that fails after it can be finished by a re-run.** No tag is ever force-moved. See [What a re-run does](#what-a-re-run-does).

A stray `v*` tag from any source — a bot, a mistake, a fork — is **inert**. It
triggers nothing. See [If a release fails](#if-a-release-fails) for why that
matters more than it sounds.

## Cutting a release

1. **Bump the version** in `lib/wurk/version.rb` (e.g. `1.0.0` → `1.1.0`). For a
   prerelease use RubyGems' dot form: `1.0.0.rc1` (not `1.0.0-rc1`) — CI converts
   it to git's hyphenated `v1.0.0-rc1` for the tag. Then **re-lock the demo**:
   ```bash
   bundle exec rake release:relock_demo   # rewrites demo/Gemfile.lock's wurk (path) version
   ```
   The demo image installs `demo/Gemfile.lock` frozen, and that lock pins the
   path-sourced `wurk` at `Wurk::VERSION`. A stale lock would fail the demo
   build inside the release run — *after* the gem is already published — so
   `release:check` refuses it up front. Commit the lock with the bump.

2. **Move the notes.** Pull requests add their lines to
   `docs/changelog/unreleased.md`, grouped under the Keep a Changelog headings
   already in use (Added, Changed, Fixed). Cutting `1.1.0`:
   ```bash
   git mv docs/changelog/unreleased.md docs/changelog/1.1.0.md
   printf '# Unreleased\n' > docs/changelog/unreleased.md
   ```
   Retitle the moved file `# 1.1.0 — YYYY-MM-DD` (the file name and title use
   the RubyGems form, `1.0.0.rc1` for a prerelease). In `CHANGELOG.md`, the
   index, add `## [1.1.0] - YYYY-MM-DD` on top with a one-line summary and a
   link to the notes, add its `[1.1.0]: …/compare/v1.0.0...v1.1.0` line, and
   move the `[Unreleased]:` link to `compare/v1.1.0...HEAD`. The release
   workflow lifts the notes body verbatim into the GitHub Release
   (`bin/changelog-section`), so write it for readers.

3. **Build the dashboard bundle and run the gate locally:**
   ```bash
   bundle exec rake frontend:build
   bundle exec rake release:check
   bundle exec rake release:package   # builds the .gem, asserts the SPA is inside it
   ```

4. **Commit** the version + changelog + demo-lock bump on a branch, open a PR,
   and merge to `main` once green.

**That's it.** Merging step 4 is the release. The `release` workflow fires on
`push: branches: [main], paths: ["lib/wurk/version.rb"]` and does the rest,
end-to-end, with no human-held secret and no tag to push.

No rake task publishes. `rake release`, `rake release:source_control_push`
and `rake release:rubygem_push` (Bundler's tag-and-push tasks) are redefined to
abort with a pointer back here, because each would cut a tag or push a gem from
a workstation — the input-tag path this lane exists to close.

Keep the version bump in its own PR, or at least its own commit — anything that
touches `lib/wurk/version.rb` on `main` wakes the release lane.

**Who merges doesn't matter.** The lane is triggered by the push, and every gate
downstream is keyed to the repository and the workflow rather than to the actor:
RubyGems trusted publishing authenticates the *workflow's* OIDC identity, the
GitHub Release uses `github.token`, and the demo deploy is waived past its actor
allowlist by `trusted: true`. So a release merged by the developerz.ai bot
publishes and deploys exactly as one merged by a human.

## What the release workflow does

| # | Job / step | Detail |
|---|---|---|
| 1 | **`preflight`** | Reads `Wurk::VERSION`, derives the tag, then reads what has already shipped: the gem on RubyGems, the tag, the GitHub Release and whether the `.gem` is attached. It emits `publish` and `finish` separately ([What a re-run does](#what-a-re-run-does)). A probe that answers neither yes nor no fails the run instead of guessing, and a tag already pointing at another commit is refused here, before anything irreversible. |
| 2 | **`build`** | Runs only when `publish=true`. Everything that executes third-party code lives here: the unlocked dev bundle, `bun install`, the dummy app's bundle and the suite. It holds `contents: read` only, so a compromised dev dependency cannot mint a RubyGems credential. Ruby is pinned to 3.4 (the `.gem` is pure Ruby and identical whichever interpreter packs it; the compatibility statement is made by the `test` job). |
| 3 | **build dashboard SPA** | Precompiles the Vite SPA into `vendor/assets/` (`rake frontend:build`). |
| 4 | **dummy app setup** | Installs the dummy application's bundle and prepares its database (`bundle install`, `bin/rails db:prepare`) before the release gate. |
| 5 | **install redis-server binary** | Copies `redis-server` out of the `redis:7.4` image, the same step `test.yml` runs on every PR: the suite's soak harness and zero-loss tests spawn private servers, and `WURK_REQUIRE_REDIS_SERVER` makes a missing binary fail rather than skip. |
| 6 | **release gate** | `rake release:check` — see the table below. |
| 7 | **build & verify gem** | `rake release:package` packages into `pkg/` and asserts the precompiled dashboard is *inside* the `.gem`; the step records the file's SHA-256. |
| 8 | **upload the packed gem** | The one thing `build` hands on: artifact `wurk-gem`. |
| 9 | **`publish`** | The only job with `id-token: write`. Pinned actions and shell from the workflow file only: no checkout, no bundle, no bun. Enters the `rubygems` environment ([Binding the publisher](#binding-the-publisher-to-the-environment)). |
| 10 | **refuse any ref but main** | Second `refs/heads/main` guard: preflight already refused a non-main ref, but this job must not depend on that staying true. |
| 11 | **download the packed gem** | Fetches the artifact into `pkg/`. |
| 12 | **verify the packed gem** | Checks it against the SHA-256 `build` recorded. |
| 13 | **install Ruby** | For `gem push`; no bundle. |
| 14 | **configure RubyGems trusted publishing** | Exchanges GitHub's short-lived OIDC token for a scoped RubyGems credential via `rubygems/configure-rubygems-credentials` — no API key anywhere. |
| 15 | **gem push** | `gem push "pkg/wurk-${VERSION}.gem"`. Irreversible — once RubyGems accepts the version, that number is burned. If the version is already live (a re-run after a lost response) it says so and does not push again. |
| 16 | **await RubyGems propagation** | A bounded curl of the version endpoint. Non-fatal: the gem is already accepted, and `release` waits for it again before relying on it. |
| 17 | **install Ruby** | First step of **`release`**, the only job with `contents: write`. It runs after a successful push, or alone when preflight found the gem live and the tag or Release still owed. |
| 18 | **fetch the published gem** | Downloads the `.gem` from RubyGems and checks it against the digest RubyGems publishes. It is what consumers get, and the only copy a finishing run has. This is the wait that keeps a tag from existing without a gem behind it, so it is fatal; a re-run finishes. |
| 19 | **tag & create GitHub Release** | `gh release create <tag> --target <sha>` creates the tag *and* the Release in one call, with `docs/changelog/<version>.md` as notes (`bin/changelog-section`) and the `.gem` attached (marked pre-release automatically for `Gem::Version#prerelease?`). When a release for the tag already exists, the reconcile branch finishes it via `gh release edit` + `upload --clobber` instead of abandoning — the one case that still aborts is a tag pointing at a different commit. **Last, deliberately** — see [the one rule](#the-one-rule-the-tag-is-an-output-not-an-input). |
| 20 | **`demo`** | Ships the released tag to `wurk.demo.developerz.ai` via the `demo` environment (a deployment record and URL; it carries no protection rules, so nothing pauses for a reviewer). It passes `trusted: true`, which waives deploy-demo's `DEMO_DEPLOYERS` actor allowlist — that allowlist guards the hand-dispatched door, and has nothing to add once this workflow has already published the commit's gem. Waiving it is also what lets a release merged by the developerz.ai bot deploy the demo, rather than stranding it after the irreversible publish. The waiver is honoured only from the `release` workflow running on `main`; anything else passing `trusted: true` is rejected. It waits for the demo to serve this commit or a confirmed descendant at `/demo/build`, so a frozen rollout goes red, and it pushes nothing if the demo is already past this commit. |
| 21 | **`smoke`** | Calls the reusable `release-smoke.yml` workflow with the released version. It installs that version into a throwaway minimal Rails app, asserts the mounted engine serves `/wurk` with HTTP 200, boots `wurkswarm` and requires an enqueued job to land its Redis marker, and checks the demo's `/wurk/api/meta` reports the same version. This is bounded post-publish evidence, not a gate: it runs only after the irreversible `gem push`, so a failure changes nothing — no rollback or compensation is implemented. |

### What a re-run does

`gem push` cannot be undone, and steps follow it, so "is the gem live?" alone cannot
decide what a run owes. Preflight reads all of it. "Release complete" below means
published with `wurk-<version>.gem` attached and fully uploaded; a zero-byte `starter` asset
left by a failed upload does not count, and the finishing run replaces it.

| Gem live? | Tag? | Release complete? | `publish` / `finish` | Jobs that run | Run |
|---|---|---|---|---|---|
| no | none | no | true / true | all | green once demo and smoke pass |
| no | at this commit | any | true / true | all (the tag and any Release are adopted) | green once demo and smoke pass |
| no | at another commit | any | refused | preflight only | **red**, before the push |
| yes | none, and this is the newest commit touching `lib/wurk/version.rb` | no | false / true | `release`, `demo`, `smoke` | green, having finished the release |
| yes | none, and main has moved past that commit | no | refused | preflight only | **red**: tagging here would name code the gem never held |
| yes | at this commit | no | false / true | `release`, `demo`, `smoke` | green, having finished the release |
| yes | at another commit | no | refused | preflight only | **red** |
| yes | any | yes | false / false | preflight only | green no-op, announced by a notice and the job summary |
| probe failed (not 200 or 404) | any | any | none | preflight only | **red** |

Any failing job goes red and skips what follows: a failed `build` skips `publish` and
everything after it, so no green run can come from a publish that did not happen.

"Re-run failed jobs" keeps preflight's earlier answer, and `gem push` copes with a
version that went live meanwhile. "Re-run all jobs" and `workflow_dispatch` read the state
afresh. A release whose only failure was `demo` or `smoke` is complete, so a fresh read is
a no-op: use "Re-run failed jobs", or dispatch `deploy-demo` or `release-smoke`.

A release is finished from its own commit. A dispatch from a later `main` is refused with
the commit to use: open that commit's release run and use "Re-run all jobs". If that run is
gone, a maintainer creates the tag and Release by hand from that commit (`gh release create
vX.Y.Z --target <sha>` with the version's changelog notes and the `.gem` attached).

A red `demo` job does not mean a failed publish. The gem and tag are live by then, and the
job's error says so. It passes when the demo serves the released commit or a descendant
GitHub's compare API confirms, since a later push can overtake the release's own deploy.

### Smoke-checking a published release

After `demo`, release.yml calls the reusable `release-smoke.yml` workflow: it installs the
released version into a throwaway minimal Rails app, asserts the mounted engine serves `/wurk`
with HTTP 200, boots `wurkswarm` and requires an enqueued job to land a Redis marker, and
checks the demo's `/wurk/api/meta` reports the same version. It is bounded post-publish
evidence, not a gate — it only runs after the irreversible `gem push`, so a failure rolls
nothing back (no rollback is implemented). `release-smoke.yml` also accepts `workflow_dispatch`
with an explicit `version`, so any published release can be smoke-checked ad hoc.

`workflow_dispatch` runs the same lane by hand — use it to retry a release whose
run failed after the bump was already merged. See [What a re-run does](#what-a-re-run-does).

To smoke-check a published release by hand, dispatch `release-smoke.yml` with the
exact released version as the `version` input (for example `1.7.6`). The workflow
first queries RubyGems for that version, then installs it into the throwaway
consumer app and performs the engine, worker and demo checks above.

Verifiable inputs and expected diagnostics:

- `1.7.6` is a published version, so the RubyGems versions API returns it and the
  smoke workflow proceeds to the consumer-app checks.
- A nonexistent version has no RubyGems version record, so the workflow stops at
  that precondition with the exact diagnostic
  `::error::wurk <version> is not on RubyGems — a smoke test needs a published gem.`

A `workflow_dispatch` run uses the workflow definition on the default branch, so
these checks can only be executed after this workflow has merged there. This
document records the procedure and expected diagnostics; it does not claim an
Actions run URL, run id or log excerpt.

## What `rake release:check` validates

| Check | Detail |
|---|---|
| **On `main`** | In CI (`GITHUB_REF` set), the ref must be `refs/heads/main` — backs up release.yml's own main-only guard so a hand-dispatched run from a branch can't publish it. No-ops locally. |
| **Tag ↔ version** | The workflow passes its derived tag as `WURK_RELEASE_TAG`; it must match `Wurk::VERSION`. Git's hyphenated prerelease (`v1.0.0-rc1`) maps to RubyGems' dotted form (`1.0.0.rc1`). Falls back to `GITHUB_REF_NAME`, and no-ops for local runs. |
| **Dashboard bundle present** | `vendor/assets/dashboard/` has `index.html`, a non-empty `wurk-manifest.json`, and a non-empty `assets/*.js`. Run `rake frontend:build` if missing. |
| **Version ↔ changelog** | `docs/changelog/<Wurk::VERSION>.md` exists with notes under its title, and `CHANGELOG.md` has its `## [<Wurk::VERSION>] - <date>` index entry. |
| **Unreleased link** | `CHANGELOG.md`'s `[Unreleased]:` compare link starts at `v<Wurk::VERSION>` (the tag about to be cut). |
| **Demo lock ↔ version** | `demo/Gemfile.lock` pins the path-sourced `wurk` at `Wurk::VERSION`. Run `rake release:relock_demo` if not. |
| **Clean tree** | `git status --porcelain` is empty, ignoring `vendor/assets/` (built output). |
| **Tests green** | `rake test` (unit + integration + engine) passes. |

(The raising assertions live in `tasks/release_helpers.rb` — testable, and not
packaged into the gem. Covered by `test/unit/release_helpers_test.rb`, including
a round-trip test asserting `git_tag_for` and `tag_matches_version!` are exact
inverses — the release lane derives a tag and then re-asserts it through the
gate, so a drift between those two would reject a tag CI had just built.)

## If a release fails

A `startup_failure` publishes nothing: a called workflow wants a permission its caller lacks (`demo` must grant `deployments: write`, wurk#859). Fix the lane, revert the bump, re-land `release: <next>`: a `workflow_dispatch` retry tags a later commit, which fails the baseline check. A run that fails after `gem push` is different: re-run it, see [What a re-run does](#what-a-re-run-does).

### The failure this lane was built to end

Until 2026-08-11 a **tag push** was the trigger. That made the release lane
writable by anything that could push a tag — and the `developerz-ai[bot]`
maintainer agent could, cutting a `vX.Y.Z` tag and GitHub Release on feature
merges with `Wurk::VERSION` unbumped. Each time:

- `release:check` correctly refused to publish (**no bad gem ever shipped** — the
  gate did its job every single time);
- the release run went **red**, on a tag nobody meant to cut;
- a **GitHub Release marked `Latest` with no gem behind it** was left standing,
  while `gem install wurk` quietly kept serving the previous version.

It happened seven times in three weeks — v1.2.1, v1.5.0, v1.6.0, v1.7.0, v1.8.0,
v1.7.1, v1.7.2 — which is what moved it from "incident" to "design defect". Two
changes retired it:

- **`.dz/maintainer/maintainer.yml`** sets `release.channels: []`. `manager: none` was *not*
  enough on its own: the `github-release` channel authorized the agent to cut
  releases independently of the manager setting.
- **`release.yml`** no longer listens to tags at all. Even if the agent (or
  anything else) cuts one, nothing fires and nothing goes red.

Defense in depth on purpose: the first is configuration a remote platform has to
honor — this file was once silently discarded for being schema-invalid — and the
second holds regardless of whether it does.

### Recovering a gem-less release

Should one appear anyway, it is cosmetic (no gem shipped) but it lies about the
latest version, so clear it — a maintainer-only manual runbook an agent only ever points at via a filed ask; the agent reports, it never executes. This is the gem-less release recovery path:

```bash
# This removes a gem-less release: drops the Release and the remote tag,
# then fetches tags so the local one is removed too.
gh release delete vX.Y.Z --cleanup-tag --yes   # drops the Release and the remote tag
git fetch --prune-tags                         # and the local one
```

Then release normally: bump `lib/wurk/version.rb` and cut the changelog, merge to
`main`, and let CI cut the tag itself.

Deleting and re-cutting is only safe because **no gem was ever published** for
that version — RubyGems forbids re-pushing a version, so once a `.gem` is live
that number is burned and the next release must take the following one.

The gem-less marker above (`gh release view` showing **zero assets** — the author
never decides it) is how the scheduled release-due checkup recognises one of
these: it reads that as a gem-less release, not a real one.

### Release states

A release without a gem behind it is a gem-less release. A GitHub Release for a
`vX.Y.Z` tag can be in one of four states. The table below classifies each one
and, in its own column, says what may be done to it. **Classification is not
permission**: the first column says what the state IS, the second says what the
runbook allows, and a state is never recoverable on the strength of its first
column alone.

| State | What it is | Destructive recovery |
|---|---|---|
| A Release exists, author `github-actions[bot]`, the `.gem` attached | A CI-published release — `release.yml` created the Release after RubyGems accepted the gem | **None.** A real release; leave it alone |
| A Release exists, **zero assets**, any author | The gem-less stray release — the 2026-08-11 failure mode, or a Release whose upload never completed | **The only state the [gem-less runbook](#recovering-a-gem-less-release) may touch.** Maintainer-only, and only after the RubyGems probe below shows no gem was published |
| A Release exists, the `.gem` attached, author `developerz-ai[bot]` (or a human) | A sanctioned manual / break-glass release — the [break-glass publish](#break-glass-manual-publish-maintainers-only) path | **None.** A real release; never delete it. Its author is not the defect |
| No Release for the tag | **Unclassified** — one of three possibilities, not yet decided: (a) a `release.yml` preflight no-op from before the lane could finish a release (the version was already on RubyGems), (b) a break-glass publication (the gem went up by hand and the Release was never created), (c) a failure before the Release was created | **None until corroborated.** Probe RubyGems for the version and read the last `release.yml` run; only the zero-asset row above is ever recoverable |

Two rules the table encodes, because both have been got wrong:

- **Neither the author nor the mere absence of a Release establishes publication.** RubyGems is the authority: probe the v2 per-version endpoint below. A `developerz-ai[bot]`-authored Release that carries the `.gem` is a *sanctioned manual release*, not a defect — the author is never the trigger. And a tag with no Release at all does not mean nothing shipped: it is one of the three unclassified possibilities, and it must not be classified — or recovered — until the RubyGems probe and the last `release.yml` run corroborate which one it is.
- **The asset count is the trigger.** A Release with zero assets is gem-less whichever author it carries; a Release with the `.gem` attached is real whichever author it carries.

### Verifying a release actually shipped

A green run is necessary, not sufficient. The authority is RubyGems, not GitHub.

There is ONE availability probe, and it is the same one the release lane itself
runs (preflight in `release.yml`, the existence check in `release-smoke.yml`) —
the RubyGems API v2 per-version endpoint:

```bash
curl -fsS https://rubygems.org/api/v2/rubygems/wurk/versions/<version>.json
```

- **HTTP 200** — RubyGems serves that exact version.
- **HTTP 404** — RubyGems has no such version record (yet): the release did not
  ship, or propagation has not finished.
- **A curl/network failure** (no HTTP status at all) means the PROBE failed, not
  that the version is absent — retry before concluding anything.

The other commands answer different questions and are not availability checks:

```bash
curl -s https://rubygems.org/api/v1/versions/wurk.json | head    # human overview: every published version
gem fetch wurk -v X.Y.Z                                          # artifact-content check: the gem ships the SPA
gh release view vX.Y.Z --json author,assets                      # github-actions[bot], .gem attached
```

Zero assets means you are looking at a gem-less release, not a real one; the
author never decides it — a Release carrying the `.gem` is real, whoever wrote it.

### v1.8.0: stray tag reconciliation

v1.8.0 is listed at line 130 as one of the seven pre-2026-08-11 stray tags the
`developerz-ai[bot]` agent cut on feature merges with `Wurk::VERSION` unbumped.
The legitimate `## [1.8.0] - 2026-10-05` release landed on `main` that day.
Verifying which one survives on the remote, by reading the tag ref against the
release record:

```
$ gh api repos/developerz-ai/wurk/git/ref/tags/v1.8.0
{"ref":"refs/tags/v1.8.0","node_id":"REF_kwDOSi_O67ByZWZzL3RhZ3MvdjEuOC4w","url":"https://api.github.com/repos/developerz-ai/wurk/git/refs/tags/v1.8.0","object":{"sha":"2917967b5abb3ece75a5726d5cbd41c6c2518902","type":"commit","url":"https://api.github.com/repos/developerz-ai/wurk/git/commits/2917967b5abb3ece75a5726d5cbd41c6c2518902"}}

$ gh release view v1.8.0 --json targetCommitish,author,assets
{"assets":[{"apiUrl":"https://api.github.com/repos/developerz-ai/wurk/releases/assets/612064341","contentType":"application/x-tar","createdAt":"2026-10-05T09:09:48Z","digest":"sha256:9479e3a6905347f4f7a07d7f776fa8f27e79d4f86eb79afafef5eea75707705d","downloadCount":0,"id":"RA_kwDOSi_O684ke1xV","label":"","name":"wurk-1.8.0.gem","size":1726464,"state":"uploaded","updatedAt":"2026-10-05T09:09:48Z","url":"https://github.com/developerz-ai/wurk/releases/download/v1.8.0/wurk-1.8.0.gem"}],"author":{"id":"MDM6Qm90NDE4OTgyODI=","login":"github-actions[bot]"},"targetCommitish":"2917967b5abb3ece75a5726d5cbd41c6c2518902"}
```

**Outcome: clean.** The tag's object SHA `2917967b5abb3ece75a5726d5cbd41c6c2518902`
matches the release's `targetCommitish`; the author is `github-actions[bot]`
(`MDM6Qm90NDE4OTgyODI=`); and `assets` contains `wurk-1.8.0.gem`
(`RA_kwDOSi_O684ke1xV`, 1,726,464 bytes, `sha256:9479e3a6…770705d`). All three
of the 2026-10-05 release conditions hold: the tag points at the 2026-10-05
release commit, the release was authored by the release workflow, and the
gem asset is attached. The 2026-10-05 release lane therefore succeeded — the
older stray-tag SHA is no longer on the remote and the earlier `release:check`
refusals are superseded by the legitimate publication. Because the gem, the tag and
the Release are all in place, the lane's preflight would now treat `1.8.0` as
already released and no-op on any rerun, so the stray tag has no future effect.

## Trusted publishing setup (one-time, already configured)

The RubyGems trusted publisher for the `wurk` gem is **already registered** to
this repository's `release` workflow, and the gem exists on
[rubygems.org/gems/wurk](https://rubygems.org/gems/wurk). No API key, no MFA
prompt — publishing is gated entirely on the OIDC identity of the workflow.

If it ever needs to be re-created (new gem, new repo, or rotated publisher), on
rubygems.org → the gem's **Trusted Publishers** → add a GitHub Actions publisher
pointing at:

| Field | Value |
|---|---|
| Repository | `developerz-ai/wurk` |
| Workflow filename | `release.yml` |
| Environment | _(leave blank)_ |

The `publish` job requests `id-token: write`, which is what the OIDC exchange needs.

### Binding the publisher to the environment

The `publish` job already names `environment: rubygems`, and that alone changes nothing:
GitHub creates the environment on the first run, with no protection rules, and a publisher
registered with a blank environment accepts a token whose claims name one. RubyGems looks
publishers up by matching environment *or* blank
([`for_claims`](https://github.com/rubygems/rubygems.org/blob/master/app/models/oidc/trusted_publisher/github_action.rb)),
and adds an environment condition to the access policy only when the publisher has one.

While it stays blank, anyone who can push a branch can dispatch an edited `release.yml`
from that branch and mint a publish credential: RubyGems matches the repository and the
workflow filename, not the ref. To close that, an owner does both sides, in this order:

1. **GitHub:** Settings → Environments → `rubygems` → Deployment branches and tags →
   Selected branches and tags → add `main`. Optionally add required reviewers (every
   release then waits for one). Nothing else changes: the publisher is still blank.
2. **RubyGems:** the gem's Trusted Publishers → add a second GitHub Actions publisher with
   the fields above and Environment `rubygems`. A token naming `rubygems` now matches this
   one first, so it can be verified on the next release while the blank one remains.
3. **After one release has published through it,** delete the blank publisher. Only then
   does a run that drops `environment:` lose its credential. If the release fails at
   `configure RubyGems trusted publishing`, nothing has been pushed; fix it and re-run.
4. Change the Environment row above to `rubygems`.

## Break-glass manual publish (maintainers only)

Only when CI is unavailable and a release cannot wait. `bin/gem-build` builds the
dashboard and the `.gem`; `bin/gem-push` then runs `rake release:check` (the same
gate CI runs) and only on green pushes with a local API key (`bin/gem-login`
first; MFA enforced via `rubygems_mfa_required`).

The version must still be bumped on `main` first, exactly as above. Once the gem
is on RubyGems, the release lane's preflight skips the push and finishes the rest:
while `main` is still at the version commit, dispatch `release.yml` on `main` and it cuts
the tag and GitHub Release, attaches the `.gem` and runs `demo` and `smoke`. Past that
commit, see [What a re-run does](#what-a-re-run-does).

Every step in this section is a maintainer-only manual action. An agent only
ever points at this runbook via a filed ask — it reports; it never executes a publish, a tag operation or a release create
itself.

## Upgrade notes in the release notes

When a release asks anything of an app upgrading to it, its notes
(`docs/changelog/<version>.md`) end with an `### Upgrade notes` block: one bullet
per item, each starting with a tag, so an adopter can grep every release since the
one they run instead of auditing each changelog by hand.

```markdown
### Upgrade notes

- `behaviour-change:` job log `elapsed` is in seconds, as Sidekiq's (was ms).
- `removable-workaround:` the `unless Wurk.server?` guard around `configure_client` is no longer needed.
- `action-required:` raise `TimeoutStopSec` above `-t` + 5s; the example unit now says 35.
```

- `behaviour-change:` something works differently with no code change.
- `removable-workaround:` a workaround an earlier release forced can now go.
- `action-required:` a step without which the upgrade misbehaves.

A release that asks nothing has no block. Each bullet names the setting, method or
file it is about, so one line reads on its own:

```bash
grep -h -- '- `removable-workaround:`' docs/changelog/*.md
```
