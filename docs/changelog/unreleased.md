# Unreleased

## Dashboard

- **Queues page:** draws 100 queues at a time. With 10,000 queues it used to draw them all, which
  held the browser for seconds; sorting still covers every queue. The overview shows the 100 deepest,
  and "View all" leads to the rest.

## Documentation

- **Correction:** the Active Job page said a job enqueued inside a database transaction waits for the
  commit. It does not, unless the job class sets `self.enqueue_after_transaction_commit = true`
  (Rails 7.2+), which Rails leaves off before `load_defaults 8.2`. Without it a job can run before its row is committed, or for a
  row that was rolled back. `perform_all_later` follows the setting from Rails 8.1.2 on. The adapter itself behaves as before, and as Sidekiq's does.
- New guide for apps on Solid Queue, GoodJob, Resque or Delayed Job:
  [docs/migrate-from-activejob-backends.md](../migrate-from-activejob-backends.md).
