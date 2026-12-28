# Unreleased

## Added

- **A worker whose memory jumps says what it was running.** When a process grows by more than 256 MB and a quarter of its peak between two heartbeats, one WARN names the jobs in flight and those that just ended, by class and jid.
- Rails' `:job` query log tag names native jobs, so a slow query in `pg_stat_activity` leads to the job that sent it.
- Unique jobs: a conflict says who holds the lock. The `on_conflict: :log` line names the job's class and queue and the holder's jid, `Conflict#holder` has it for `:raise`, and a strategy of your own reads `holder`.
- Sentry: every report of a job that will not run again has the tag `wurk_died: true`, so one search finds them all.
- Limiters: `reschedule:` works on concurrent, leaky and points limiters too, and options take ActiveSupport durations (`ttl: 2.weeks`).

## Changed

- `WURK_WEB_READ_ONLY` and `WURK_API_READ_ONLY` turn read-only on for `true`, `yes` and any other value but `0`, `false`, `no`, `off` or an empty one. Only `1` did before, so `WURK_WEB_READ_ONLY=true` left the dashboard writable without a word.
- Dashboard API routes no longer answer with a `.json` suffix, which was never documented (see Security below).
- HTTP API: with `api_enqueue_classes` set, the `wrapped` class of a job must be on the list too. Under an Active Job wrapper it may also be the class the job's arguments name.
- Python client: it raises on a redirect and on an answer that is not Wurk's. Both clients also raise when `enqueue`, the bulk call or `queues` gets JSON from something else, which read as "dropped" or "no queues".
- Unique jobs: a job that dies or is deleted gives back its own lock only, never one that another job holds by now.
- Unique jobs: a WARN names the job when `on_conflict: :reschedule` cannot push it, and when an accepted job is dropped because it lost its lock. Both were silent.
- A batch keeps its data for at least 30 seconds after it succeeds, whatever its `linger`, as in Sidekiq Pro 8.1.4. The job that closes an empty batch goes to the configured default queue.
- Sentry: `report_after_attempts` reports once the retry is booked, so a failure in `perform_inline` no longer counts as an attempt. A test of your own that calls only the server middleware no longer sees that report: run the job through a processor.
- Sentry: a failure in `perform_inline` inside a job is reported only when it ends that job, as that job's. One the job rescues is no longer reported, also with `retry: false`.
- Unique jobs: the reaper deletes no orphaned lock in a run that cannot read every open flow within `reaper_timeout`.
- `/metrics`: a swarm child's own counters start at its first scrape. When the port passed to a sibling, its old totals looked like new events.

## Fixed

### Jobs lost, stuck or run twice

- Retrying, killing or enqueueing jobs from the retry, scheduled or dead set no longer loses them when the connection drops before Redis answers, or when the request is cut off during the push. If Redis takes neither the push nor the job back, the log has its payload.
- A periodic job is no longer skipped without a word when the reply to its claim is lost. This covers both Wurk's own periodic jobs and the native sidekiq-cron.
- An interrupted or rate-limited job that Redis will not take back is requeued, whatever its `retry:`, and does not count as a failure of its batch. With `retry: false` it was lost, and with `reliable_push!` its only copy was in the memory of the process.
- An interrupted or rate-limited job comes back with the arguments it was pushed with, not with what `perform` made of them.
- Unique jobs: a job with `lock: :until_and_while_executing` is no longer dropped, for up to five seconds after an unlock, with nobody holding the lock.
- Unique jobs: an iterable job that stops to go on later keeps its runtime lock. It gave the lock up and could then be dropped.
- Unique jobs: a job cut off while it waited for a lock is no longer refused that lock for good.
- Unique jobs: the reaper no longer deletes a lock that was taken again while it was reading, nor that of a job waiting in a flow.
- A debounced job whose `expires_in` is no longer than its `wait` runs. A flow no longer succeeds without a job whose `expires_in` or `deadline` passed while the job waited for others: both count from the job's release now.
- A child batch with `linger = 0` no longer leaves its parent waiting for ever.
- `transactional_push!`: a job keeps the arguments it was pushed with when the caller edits them before the commit, and one hash pushed twice makes two jobs.
- A job that finished just as the shutdown deadline passed is no longer put back in its queue when its acknowledgement gets through late, with Redis stalled.

### Locks and slots left behind

- A job skipped because its `expires_in` or `deadline` passed, or because its batch was cancelled, gives its unique lock back. Before, the next push of the same work was dropped as a duplicate until the TTL.
- A job retried on a `retry_queue`, one deleted from a queue in the dashboard, and one deleted while interrupted give their locks back.
- A flow that is refused gives back the locks and throttle slots of its jobs.
- Points limiters: a charge above the estimate is no longer forgotten when points refill.

### Dashboard and HTTP API

- One job scheduled impossibly far ahead no longer breaks the Scheduled page.
- Metrics: a short backlog shows in Queue Depth (a peak of 40,000 could read as 50), the 1h range covers one hour, and charts longer than a day show dates.
- Every time uses the picked timezone, and "yesterday" and "last year" follow the calendar.
- A failed refresh keeps the flow and batch pages on screen, and Dashboard and Metrics say that their numbers are old.
- Refreshing and paging keep the keyboard focus, long dialogs scroll by keyboard, and each queue opens on its first page.
- An idle tab uses about a tenth of the CPU: a status dot repainted the whole page all the time. Long job and queue names no longer run out of their boxes.
- A request whose JSON body is no object is refused. Its filter was not seen, and a filtered "delete all" then deleted everything. The dashboard without Rails (`run Sidekiq::Web`) also refuses a body that cannot be parsed, for the same reason.
- The dashboard without Rails: a refused live stream gives its slot back, and one broken extension no longer takes every page down.
- Extensions: a route parameter is decoded once, so `C++` and `eu/us` arrive as sent.
- HTTP API: one unreadable job no longer fails a whole list, a path that is not UTF-8 is a 404 (a 400 where it is a queue name or a jid), and a queue clear whose reply was lost is not repeated under the same `Idempotency-Key`.

### Errors, logs and metrics

- `wurkswarm` stops within its time when Redis is unreachable. It waited seconds more for every child (six children: 32 s, now 10 s).
- Sentry: a frozen exception, or one whose `message` raises, no longer replaces the job's own error in the retry record.
- Sentry: a job ended early by `sidekiq_retry_in` (`:kill`, `:discard`) is reported with the tags and user the job set, and with what your own death handler adds. Jobs that were rescheduled, interrupted, cut off at a deadline or killed through the API are not reported as failures. `perform_inline` keeps the scope of the job or web request it runs in.
- `/metrics` survives a queue name that is not UTF-8 (its label spells the bytes out, `caf\xE9`) and a job with a text in `enqueued_at`.
- `/metrics`: the duration histogram of a swarm child starts at zero. It was missing from the child's first scrape, which could hide a counter reset.
- A `Statsd.options` proc that raises no longer fails the job.
- The log takes binary text, and names the class and jid of a job whose error cannot say what went wrong.
- Metrics no longer grow without bound in a process that runs jobs but never flushes them.
- OpenTelemetry: the span of a job that went to the dead set has an error status.

### Security

- The dashboard's authorization hook sees the path the router will match. Hooks that decide by path could be passed with a doubled slash or an encoded letter (`//api/retries/all/delete`) when the dashboard runs without a Rails `mount`, and with a `.json` suffix (`/api/busy/stop.json`) on every mount. A hook that decides by user or method was not affected.
- The dashboard without Rails sends `X-Frame-Options` and `X-Content-Type-Options`, extension pages included, as it does under Rails.
- Python client: the bearer token no longer follows a redirect to another host.
