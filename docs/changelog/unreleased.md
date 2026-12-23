# Unreleased

## Added

- **Dashboard: failures grouped by error.** Retries and Dead have a "By error" view: one row per error with its count, its job classes and when it was first and last seen. A whole group can be retried, killed or deleted.
- **Dashboard: spread retries over time.** A retry of many jobs can be spread over 5, 15 or 60 minutes, so that a service that just recovered is not hit all at once.
- Dashboard: the Queues page shows whether each queue grows or drains, and an estimate of when it is empty.
- Dashboard: the job details show when a job first failed and was last retried.
- A TypeScript client for the HTTP API, in `clients/typescript`. It is not on npm.
- `wurk --help` lists the `api` command.
- **sidekiq-scheduler and sidekiq-status run on Wurk**: their own test suites (6.0.2 and 4.0.0) pass in CI, next to sidekiq-cron, sidekiq-unique-jobs, sidekiq-failures and sentry-sidekiq, now tested at 7.3.0. sidekiq-throttled is not supported, and `wurk preflight` says why.
- Active Job works on the coming Rails 8.2, with and without the `sidekiq` shim gem.

## Changed

- Dashboard: bulk and filtered kills, retries and deletes need about 25 to 40 times fewer Redis round trips (1,000 filtered kills: 101, was 4,021). "Retry all" is unchanged.
- Dashboard: a filter is part of the URL, counts every match in the entries it read, says how far it read and can go on from there. Search ignores case, and its results can be opened and acted on.
- Dashboard: Retries, Scheduled, Dead and Batches refresh on their own. "Quiet all" asks first.
- Dashboard: charts have a labelled axis and leave out the period that is still filling, which used to end every line in a drop.
- Dashboard: a filter or a search can be 500 characters long, and one request reads at most 20,000 entries or 32 MB.
- Enqueueing allocates less: about 40% fewer objects per job in a bulk push, and the first push of a process no longer loads the unique-jobs code.
- Fetching from more than 17 queues costs Redis far less when most of them are empty.
- `/metrics` and the Queues page no longer read every process's queue list again on each request. The Metrics page reads only the newest buckets again.
- Unique jobs: `on_conflict: :replace` no longer blocks Redis for the length of a long queue.
- Limiters: waiters poll Redis less.
- Swarm logs name leader changes, the signal that killed a child, and where an interrupted job was stuck.
- `wurk` loads 10 fewer files at boot.
- `Queue#find_job` and `WorkSet#find_work` parse only the payloads that contain the jid.
- `Sidekiq::VERSION` is 8.1.8.

## Fixed

### Jobs lost, stuck or run twice

- An outage no longer costs buffered jobs when their replay is interrupted.
- A push that Redis refuses gives back its unique lock and its throttle slot. Before, the caller's retry was dropped as a duplicate.
- `unique_for` never drops a retry or a scheduled job that holds its own lock. The orphan reaper finds orphans behind many older held locks.
- A scheduled job that client middleware puts off during its promotion is no longer deleted.
- A scheduled job that runs, and is rescheduled, before the scheduler's sweep ends is no longer lost.
- Unique jobs: with `on_conflict: :replace`, duplicates pushed at the same moment no longer delete each other. One of them always stays.
- A batch no longer stays open, or closes early, after one of its jobs was killed, deleted, delivered twice, dropped by middleware or pushed again inside `batch.jobs`. Deleting a dead child batch lets the parent succeed, and one dead child no longer slows a large parent.
- `Batch::Status#complete?` waits for child batches, and a batch that lives longer than its expiry keeps its data.
- A finished job no longer runs again because its metrics could not be recorded, or because its limiter lost Redis after the work was done.
- A kill from the dashboard no longer loses a job when the process dies midway, except where a gem hooks the removal of jobs.
- A manual retry that client middleware halts is logged and no longer leaves its batch waiting, and a dead job retried inside `batch.jobs` is no longer lost when the block raises.
- An odd `backtrace`, `retry_for` or `retry_queue` no longer costs a failing job its retries. An unknown `unique_until` uses `:success` and logs one warning per class.

- An interrupted iterable job no longer skips rows of a relation with `order: :desc` or with an order of its own, nor of a loaded one on Rails 7.1.

### Periodic jobs

- Schedules of the native sidekiq-cron with `L`, `last`, `mon#1`, a leading zero or a seconds field of `0` were skipped without a word. They run now, and an entry that still cannot be read is logged, reported and listed by `wurk preflight`.
- Periodic jobs are enqueued within about 5 seconds of their minute, whatever second the process booted at. An occurrence passed over by a late tick is logged.

### Dashboard

- Search and filters no longer confirm a guess of an argument that `redact_args` hides.
- One job with an odd value, such as a text in `failed_at`, no longer breaks the page that lists it.
- The queue page shows job classes and custom rows again, charts no longer dip below zero, and the language picker works when the session already has a locale.
- "Queue Depth" adds up all queues (was the first 25), and "vs last hour" always compares two full hours.
- A limiter in use stays listed past its `ttl`. Limiter status and Reset use the Redis clock.

### Metrics and logs

- Job metrics no longer count a period again after a lost reply or a refused command.
- `/metrics` counts the jobs that the swarm parent returned to their queue or took for poison pills.
- statsd `queue.size` covers every queue, not only those the leader serves.
- `wurk_process_redis_rtt_seconds` no longer reads 0 on a fast Redis, and `wurk_job_duration_seconds` no longer goes down.
- Workers inside a Rails process log as they run when stdout is a pipe or a file. Their lines used to appear at exit, and a SIGKILL lost them.

### Web extensions

- `require "sidekiq/web/helpers"`, `Sidekiq::Web.new`, `style_tag`, `script_tag` and `add_to_head` work, an extension's assets load on every mount, and views with UTF-8 text render under `LANG=C`. With a `root_dir:`, a relative entry of `asset_paths:` is a folder of `<root_dir>/assets/<name>`, as in Sidekiq (was relative to the working directory).

### Client

- Arguments are stored as they were at the push, also when the caller reuses the objects in `Batch#jobs` or with `reliable_push!`.
- `push_bulk` accepts Symbol keys for `at`, `spread_interval` and `batch_size`, options that are `nil`, and lazy arguments. `Client.via` can be nested. `set(sync: true)` applies to `perform_in`, and `set(client_class:)` to `perform_bulk`.
- NaN and Infinity raise an `ArgumentError` that names the job.
- `cancel!` keeps the time of the first call and lasts 30 days, as in Sidekiq.

### Boot and signals

- `config.wurk.embed_in_web = true` in `config/application.rb` no longer keeps `wurk`, `wurkswarm` or `wurk boot-check` from booting.
- `wurk -r ./config/environment.rb` boots a Rails app as `wurk -r .` does, with the `:wurk` queue adapter and the Rails reloader, when `config/application.rb` defines a `Rails::Application` and Rails is in the bundle. Any other file is loaded as it is.
- A mistake in `config/wurk.yml`, `RAILS_MAX_THREADS` or `WURK_HEALTH_PORT` is reported by file and key, or by variable, without a backtrace. A misspelt key gets a suggestion. A quoted `timeout:` no longer breaks the shutdown.
- `cron_tick_interval` accepts a quoted number, which used to stop periodic jobs while the process ran on. `0` (accepted before), a negative number or text is refused at boot and by `wurk boot-check`, by name.
- Unique jobs, the profiler and the dashboard search load on Ruby 3.3.0, whose parser refused four of their files. Other Ruby versions were not affected.
- `USR2` during the boot of a swarm child no longer kills it, and `TTIN` and `USR2` work while a swarm drains.
- `wurk boot-check` fails on settings it used to pass although the runner it checks refuses them: with `--runner wurk` a bad `WURK_HEALTH_PORT`; for `wurkswarm` a `config.topology` with no slots, a `swarm_heartbeat_timeout` below 20 in the config file and an unknown `WURK_MAXMEM_METRIC` next to a memory limit; for both a concurrency of 0, an unknown Redis `driver:` and a `fetch_class`, `job_logger` or `cron_tick_interval` that cannot be used. A CI step that passed with one of these now exits 1, as the deploy did.
- A single `wurk` process answers `TTIN` (thread dump) and `USR2` (reopen logs) while it drains after a `TERM`, when the dump shows which job holds it up. They went unanswered until the process exited. The shutdown timeout, the exit code and a second `TERM` are unchanged.
- `wurkswarm -r ./config/environment.rb` boots a Rack app that has a `config/application.rb` but no Rails. It exited with `cannot load such file -- rails`.

### HTTP API

- Requests that ended in a 500 get `400 invalid_request`: a number too large for JSON, text that is not UTF-8, a `batch_size` that is not a number, or, with unique jobs on, a `unique_for` below one second. A job scheduled for `1e400`, which could never run, is refused too. Every value that ran before is still accepted.
- Queues with spaces, non-ASCII characters or long names can be read, paused and cleared, percent-encoded in the path.

### Dragonfly

- `Queue#delete_by_class` no longer leaves junk entries in the queue on Dragonfly 1.39 and 2.2.

### Upgrade notes

- `behaviour-change:` a periodic loop with a Rails zone name, such as `tz: "Eastern Time (US & Canada)"`, runs in that zone (was UTC). If you shifted its hour to make up for that, shift it back. A loop that has run before keeps its stored next run, so the first one after the upgrade still comes at the old time.
- `behaviour-change:` a leading zero in a cron field is ignored: `0 010 * * *` runs at 10:00 (was 08:00, `010` read as octal). Here too the first run after the upgrade can still come at the old time.
- `behaviour-change:` when clocks go back, a schedule with set hours runs once for each time it names: `0,30 1 * * *` runs twice (was four times). A schedule for every hour still runs in both.
- `behaviour-change:` `/live` of a draining swarm child answers 200 (was 503), so a rolling restart with long jobs no longer fails the probe. A single process still answers 503.
- `behaviour-change:` numbers can move. Job metrics can drop where Redis was near `maxmemory` or an ACL refused a command. "Failed" can rise: a job that cannot be decrypted, and one over its limiter's reschedule cap, now count. `wurk_jobs_reclaimed_total`, `wurk_reaper_reclaimed_total` and `wurk_poison_kills_total` have a new `source="swarm"` series for jobs the swarm parent took off dead children, so the example alert `WurkOrphansReclaimed` now fires when a killed child held jobs. `wurk_cron_*` include periodic jobs, under `scheduler="periodic"`. New `queue.size` series appear in statsd.
- `behaviour-change:` an iterable job that a deploy interrupts neither counts nor logs as failed, as in Sidekiq 8.1.8.
- `behaviour-change:` `max_iteration_runtime` is enforced: a job over its limit goes to the back of its queue and resumes there. `on_stop` also runs when an iterable job completes, as in Sidekiq 8.1.7. `throw :abort, false` sends the job to the back of its queue to resume there, `nil` and `true` complete it, and any other value raises.
- `behaviour-change:` `build_enumerator` runs before `on_start` and `on_resume`, as in Sidekiq. A job that sets something up in `on_start` for its enumerator has to do it in `build_enumerator`.
- `behaviour-change:` inside `Sidekiq::Client.via(pool)`, that pool wins over the `pool:` option of the job class, as in Sidekiq.
- `behaviour-change:` a job with `dead: false` that keeps killing its worker is discarded (was put in the dead set). Its death handlers and batch callbacks still run.
- `behaviour-change:` a flow that pipes a result while `status_retention` is 0 raises `InvalidGraph` when it is built. It could never have worked.
