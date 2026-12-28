# Crash test: 1,000 jobs, nine killed workers

On 28 December 2026 we pushed 1,000 jobs to wurk 1.26.0 and killed nine of its
workers with `kill -9` while they were busy. We did that six times. Every ticket the jobs
had to send arrived in every run, and some arrived twice, which is what
[at-least-once](reliability.md#the-guarantee-and-its-limits) means. This page has the
numbers, what they do not show, and the programs to repeat it.

## What was tested

- **The job** draws a ticket as a PDF with a QR code and mails it to a test mailbox
  ([Mailpit](https://mailpit.axllent.org)). 1,000 tickets, one job each, pushed at once.
  The mailbox decides what arrived.
- **The workers:** `wurkswarm` with 5 workers of 5 threads. Every other setting is the
  default.
- **The crashes:** nine times `kill -9`, always on the worker that had been alive the
  longest and held jobs at that moment. The first came 4.0 s after the push, then one
  every half second. The ninth came when the queue was empty and only the jobs in the
  workers' hands were left.
- **Versions:** wurk 1.26.0 from RubyGems, Ruby 3.4.13, Redis 7.4.12, Mailpit 1.35.1.
- **Two kinds of run, three of each.** In `run-1` to `run-3` the job does nothing against
  being run twice. In `ask-1` to `ask-3` it first asks the mailbox whether the ticket is
  already there, and stops if it is.

## Results

| Run | Arrived | Crashes | Tickets a crashed worker held | Mail stamped before the crash | Found already sent | Arrived twice | Until another worker had sent them, in s: shortest / middle / longest |
|---|---|---|---|---|---|---|---|
| `run-1` | 1,000 of 1,000 | 9 | 45 | 11 | | **20** | 0.12 / 0.26 / 0.57 |
| `run-2` | 1,000 of 1,000 | 9 | 45 | 8 | | **18** | 0.13 / 0.30 / 0.63 |
| `run-3` | 1,000 of 1,000 | 9 | 45 | 6 | | **18** | 0.16 / 0.28 / 0.61 |
| `ask-1` | 1,000 of 1,000 | 9 | 45 | 9 | 23 | **0** | 0.10 / 0.24 / 0.60 |
| `ask-2` | 1,000 of 1,000 | 9 | 45 | 4 | 12 | **0** | 0.11 / 0.33 / 0.70 |
| `ask-3` | 1,000 of 1,000 | 9 | 45 | 7 | 7 | **1** | 0.16 / 0.28 / 0.68 |

The last column counts from the crash until a different worker had sent the ticket or,
in the `ask` runs, had found it already sent. It covers all 45 tickets of each run.

Every ticket that arrived twice had been held by a crashed worker, and none arrived three
times. More tickets arrived twice than were stamped before the crash, because the other
mails were already on their way: the mailbox stamped them up to 12 ms after it.

Before these six there were two trials to find the settings. They count for nothing here.
The first had one crash per second, and all tickets were out after five crashes, so the
crashes moved to every half second. The second tried that once. All 1,000 tickets arrived
in both, 10 of them twice in the first and 24 twice in the second.

## Why tickets arrive twice

A worker that dies between sending the mail and telling Redis that the job is done leaves
a job that looks unfinished. The swarm's parent puts it back on the queue and another
worker runs it from the top. Wurk cannot know that the mail is already out.
[Idempotent jobs](idempotency.md#when-a-job-runs-twice) lists every window in which that
happens, and [Reliability](reliability.md#duplicate-execution--be-honest-about-this) has
the mechanics.

### Asking first is rarer, not never

With the question to the mailbox in front, 0, 0 and 1 tickets arrived twice. The one is
seat 975 in `ask-3`:

| Time from the crash | What happened |
|---|---|
| 2 ms before | the mailbox stamped the first mail |
| 0 | `kill -9` |
| 32 ms after | another worker started the job. It then asked and was not shown the mail; the time of the answer is not in the records |
| 242 ms after | the mailbox stamped the second mail |

Our explanation, which fits the records but is not measured in them: Mailpit stamps a mail
when it starts to store it, a search finds it only once it is stored, and the question came
in between. Any check that is separate from the action has such
a gap, so asking first makes doubles rarer and is not a guarantee. An idempotency key that
the remote service honours moves the check to the side that acts
([guards](idempotency.md#guards)). This test did not try one.

## What this does not show

- **Only workers were crashed.** Not the parent process, not Redis, not the machine.
  [Reliability](reliability.md) covers those cases.
- **We always crashed the oldest busy worker.** That none of the first five workers was
  left at the end comes from this rule. It is not something wurk does by itself.
- **No job was held in two crashes.** A job that keeps losing its worker is a
  [poison pill](reliability.md#poison-pills) and is treated differently.
- **It is not a speed test.** The machine has 8 cores and was doing other work.
- **Six runs are six runs.** They show what happened, not that it can never go otherwise.

## Run it again

You need Docker and bash, and any Ruby for the table. The programs are in
[`bench/crash_test/`](../bench/crash_test/), the records of all six runs and both trials in
[`docs/benchmarks/2026-12-28/`](benchmarks/2026-12-28/).

```bash
out=$(mktemp -d)
for i in 1 2 3; do CHECK= bench/crash_test/run.sh "$out/run-$i"; done
for i in 1 2 3; do CHECK=ask bench/crash_test/run.sh "$out/ask-$i"; done
ruby bench/crash_test/table.rb "$out"/{run,ask}-*/run.json
```

The table above, from the published records:

```bash
ruby bench/crash_test/table.rb docs/benchmarks/2026-12-28/{run,ask}-*.json
```

| File | What it does |
|---|---|
| [`app.rb`](../bench/crash_test/app.rb) | the job |
| [`run.rb`](../bench/crash_test/run.rb) | pushes the jobs, kills the workers, reads the mailbox, writes `run.json` |
| [`run.sh`](../bench/crash_test/run.sh) | one run in containers of its own, on a network without a way out |
| [`table.rb`](../bench/crash_test/table.rb) | the table from `run.json` files |

`SEATS`, `WORKERS`, `KILLS`, `FIRST` and `EVERY` change the settings; the defaults are the
ones above. In `run.json` a mail is `[ms, seat]` and a job line `[ms, pid, event, seat]`,
with the event `start`, `sent` or `skip` and the time counted from the push. `kills` lists
what each crashed worker held.

The programs were tidied for this page after the runs: an unused option removed, versions
pinned, time limits added, long parts split. The job and the crashes are the same. We ran
the published version once each way on the same day: all 1,000 tickets arrived both times,
18 of them twice without the question and none twice with it.

## The numbers, one sentence each

- All 1,000 tickets arrived in all six runs.
- In every run we crashed nine workers with `kill -9`.
- In every run the crashed workers held 45 tickets.
- In run 1, 20 tickets arrived twice.
- In run 2, 18 tickets arrived twice.
- In run 3, 18 tickets arrived twice.
- When the job asked the mailbox first, 0, 0 and 1 tickets arrived twice.
- No ticket arrived three times.
- In runs 1 to 3, the longest any ticket of a crashed worker waited until another worker had sent it was 0.63 seconds.
