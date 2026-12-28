# Moving from Solid Queue, GoodJob, Resque or Delayed Job

For an app whose jobs run on another backend than Sidekiq. Coming from Sidekiq is a gem swap:
[migrate-from-sidekiq.md](migrate-from-sidekiq.md).

If your jobs are Active Job classes, the classes stay as they are. The adapter changes, the old
backend drains, and three habits differ: [retries](#1-failed-jobs-are-retried),
[transactions](#2-a-job-is-not-part-of-your-transaction) and
[priorities](#3-order-comes-from-queues-not-numbers). Read those before the switch.

You need Redis 7 or newer, configured not to evict (`maxmemory-policy noeviction`):
[deployment.md](deployment.md).

---

## The switch

1. **Add Wurk next to the old gem.** Keep the old one in the bundle until step 5.

   ```ruby
   gem "wurk"
   ```

2. **Point Active Job at it.** For all jobs at once, or class by class to start small:

   ```ruby
   config.active_job.queue_adapter = :wurk     # all of them

   class ReportJob < ApplicationJob            # or one class first
     self.queue_adapter = :wurk
   end
   ```

3. **Move the recurring jobs in the same deploy** ([below](#recurring-jobs)), and stop the old
   scheduler. With both on, every one of them runs twice.

4. **Run both workers until the old backend is empty.** Start `bundle exec wurk` and leave the old
   worker running. New jobs go to Redis. The old worker finishes what it holds, scheduled jobs
   included, and a `retry_on` retry of an old job is enqueued through the new adapter, so it moves
   to Wurk by itself.

5. **Stop the old worker once nothing enqueues there and nothing is waiting there**, then remove its
   gem and its tables. If you started with one class, move the others first: until every class has
   switched, an empty backend is only empty for the moment.

   | Backend | Empty when |
   |---|---|
   | Solid Queue | `SolidQueue::ReadyExecution`, `ScheduledExecution`, `ClaimedExecution` and `BlockedExecution` all count 0 |
   | GoodJob | `GoodJob::Job.where(finished_at: nil).count` is 0 |
   | Delayed Job | `Delayed::Job.where(failed_at: nil).count` is 0 |
   | Resque | `Resque.info[:pending]` and `[:working]` are 0, and `Resque.count_all_scheduled_jobs` with resque-scheduler |

   Jobs that had failed for good stay behind. Retry or discard them there first.

A job scheduled for next month keeps the old worker alive until next month. To finish earlier,
enqueue it again on Wurk and delete the old one.

**Going back** is the same in reverse: set the old adapter, and leave `wurk` running until its queues,
scheduled set and retry set are empty. Recurring jobs come first, because a loop lives in Redis and
keeps firing after its `register` line is gone:

1. Pause the moved loops in the dashboard's Cron tab. A pause survives deploys.
2. Deploy with their `register` lines gone and the old scheduler on.
3. Remove those loops, by class:

   ```ruby
   moved = %w[NightlyReportJob]
   Wurk::Cron::LoopSet.new.each { |job| Wurk::Cron.unregister(job.lid) if moved.include?(job.klass) }
   ```

The Solid Queue path was run end to end with Solid Queue 1.7.2, Rails 8.1 and Wurk 1.27.0:
waiting, scheduled and `retry_on` jobs were all enqueued before the switch, and each ran once per
attempt. For the other three, the steps follow from their published code and were not run.

---

## What behaves differently

### 1. Failed jobs are retried

An exception that leaves the job is retried by Wurk 25 times over about 21 days, then the job goes
to the [dead set](retries.md).

| Coming from | There |
|---|---|
| Solid Queue, GoodJob | Not retried unless the job says `retry_on` |
| Resque | Not retried without a plugin |
| Delayed Job | 25 attempts, with nearly the same waits |

A job that is unsafe to run twice needs a decision before the switch. To keep "fails once, then a
person looks at it":

```ruby
class ApplicationJob < ActiveJob::Base
  sidekiq_options retry: 0      # straight to the dead set, where the dashboard can retry it
end
```

`retry_on` keeps working and runs first. When its attempts are used up the exception reaches Wurk,
which starts its own 25, unless `retry: 0` is set or `retry_on` has a block.

Whatever you choose, a job can run twice after a crash:
[idempotency.md](idempotency.md) has the patterns.

### 2. A job is not part of your transaction

With Solid Queue, GoodJob or Delayed Job in your application's own database, a job enqueued in a
transaction commits or rolls back with it. Redis is another system. By default the job is pushed at
once, so it can run before the row is visible, or for a row that was rolled back.

On Rails 7.2 or newer, make Active Job wait for the commit:

```ruby
class ApplicationJob < ActiveJob::Base
  self.enqueue_after_transaction_commit = true
end
```

Rails leaves this off, up to and including `load_defaults 8.1`; `load_defaults 8.2` turns it on.
`perform_all_later` follows it from Rails 8.1.2 on, and pushes at once before that. One gap stays: if the process dies between the commit and the
push, the row is there and the job is not. Where that matters, let a
[periodic job](periodic-jobs.md) look for rows that were never processed.

### 3. Order comes from queues, not numbers

`queue_with_priority` and `set(priority:)` are ignored, as in Sidekiq. Give each level a queue, and
let the order or the weights decide:

```yaml
# config/wurk.yml
:queues:
  - [critical, 6]
  - [default, 3]
  - [low, 1]
```

List every queue your jobs use. There is no `*`: a queue nobody lists is never worked, and the
dashboard marks it "No consumer".

---

## Recurring jobs

```yaml
# Solid Queue: config/recurring.yml
production:
  nightly_report:
    class: NightlyReportJob
    args: [ 42 ]
    schedule: every day at 4am
```

```ruby
# Wurk: config/initializers/wurk.rb
Wurk.configure_server do |config|
  config.periodic do |mgr|
    mgr.tz = "America/New_York"          # UTC unless you say otherwise
    mgr.register("0 4 * * *", "NightlyReportJob", args: [42])
  end
end
```

- The schedule is a five-field cron expression. "every day at 4am", seconds and names such as `MON`
  are refused at boot, so write them out. The shortest interval is one minute.
- `args:` are positional. A job that takes keyword arguments needs a small job that calls it.
- A Solid Queue `command:` becomes a job class with that line in `perform`.
- GoodJob's `config.good_job.cron` and resque-scheduler's schedule carry the same three things:
  a cron expression, a class and its arguments.

To stop the old scheduler while its workers drain: `SOLID_QUEUE_SKIP_RECURRING=true` for Solid
Queue, `config.good_job.enable_cron = false` for GoodJob, and an empty `Resque.schedule` for
resque-scheduler, which must stay up as long as it holds delayed jobs.

---

## Features by name

| You use | On Wurk |
|---|---|
| `limits_concurrency` (Solid Queue), `good_job_concurrency_rule` | [`Sidekiq::Limiter.concurrent`](rate-limiting.md) for a limit per key, `config.global_concurrency` for one per queue. To drop duplicates instead of waiting: [`unique_for:`](unique-jobs.md) |
| Solid Queue and GoodJob batches | [`Sidekiq::Batch`](batches.md), with `:success`, `:complete` and `:death` callbacks |
| `perform_all_later` | The same; pushed in bulk |
| Mission Control, the GoodJob dashboard, `resque-web` | [The dashboard](dashboard.md): put [authentication](authentication.md) in front of it |
| Running inside Puma (`plugin :solid_queue`, GoodJob's `:async`) | [`config.wurk.embed_in_web`](running.md), or a separate `wurk` process, which is the better choice in production |

---

## Jobs that are not Active Job

**Resque classes** define `self.perform` and are enqueued with `Resque.enqueue`:

```ruby
class Archive
  @queue = :file_serve
  def self.perform(repo_id) = Repository.find(repo_id).archive
end
Resque.enqueue(Archive, 7)
```

```ruby
class Archive
  include Sidekiq::Job
  sidekiq_options queue: "file_serve"
  def perform(repo_id) = Repository.find(repo_id).archive

  # Until Resque is empty: jobs waiting there still call Archive.perform.
  def self.perform(repo_id) = new.perform(repo_id)
end
Archive.perform_async(7)
```

Resque forks a process for every job, so its jobs never had to be thread-safe. Wurk runs several in
one process. Start with `concurrency: 1` if you are unsure and raise it once the code is checked.

**Delayed Job's `.delay` and `handle_asynchronously`** have no equivalent. They store a whole object
as YAML; Wurk stores a class name and JSON arguments. Each call becomes a job class that takes an id:

```ruby
user.delay.activate!(device)                 # before

class ActivateUserJob < ApplicationJob       # after
  def perform(user, device) = user.activate!(device)
end
ActivateUserJob.perform_later(user, device)
```

Calls already stored in `delayed_jobs` name the object and its method, so keep both, and the gem,
until the table is empty.

`.delay` on a class that includes `Sidekiq::Job` raises, as it does in Sidekiq 7 and later.
