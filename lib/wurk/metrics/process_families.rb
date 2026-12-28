# frozen_string_literal: true

require_relative 'histogram'
require_relative 'pool_registry'
require_relative 'process_counters'

module Wurk
  module Metrics
    # The `/metrics` families read from this process's memory rather than
    # Redis: ProcessCounters, the Redis pool gauges, the per-class duration
    # histograms, and (inside a swarm child) the parent's restart counters.
    # Under a swarm these describe the child that owns the health port, except
    # the restart counters, which are the parent's own, and the reclaim and
    # poison-kill counters, which have a `source="swarm"` series for the parent: it
    # returns a dead child's jobs itself and has no listener to report them. Its counts
    # are never added to the child's. A new child starts from zero and the parent does
    # not, so the sum would drop without reaching zero, which reads as a restart that
    # counted everything again.
    module ProcessFamilies
      extend Exposition

      # Per-class duration series beyond this many classes (in the order they first
      # succeeded) fold into `class="other"`, so a scrape stays bounded however
      # many classes run.
      HISTOGRAM_CLASSES = 20
      HISTOGRAM_LE = Histogram::BUCKET_INTERVALS.map { |ms| ms >= 1e20 ? '+Inf' : (ms / 1000.0).to_s }.freeze
      COUNTERS = [
        ['wurk_fetch_errors_total', 'Fetch-loop errors in the process serving this scrape.', :fetch_errors],
        ['wurk_reaper_reclaimed_total',
         'Orphaned jobs reclaimed by the process serving this scrape, or by its swarm parent.', :reaper_reclaimed],
        ['wurk_poison_kills_total', 'Jobs sent to the dead set for being orphaned too often.', :poison_kills],
        ['wurk_leader_acquired_total', 'Times the process serving this scrape became leader.', :leader_acquired],
        ['wurk_client_buffer_dropped_total', 'Jobs dropped from the reliable_push outage buffer.', :client_buffer_drops]
      ].freeze
      RESTART_REASONS = %i[crash recycle liveness rolling].freeze

      class << self
        # `swarm` is a Swarm::RestartCounters::Snapshot, nil outside a swarm child.
        def render(out, swarm: nil)
          counters(out, swarm&.reclaims || {})
          scheduler(out)
          cron(out)
          redis_pools(out)
          job_durations(out)
          swarm_restarts(out, swarm) if swarm
          out
        end

        # At a swarm child's first scrape. The port passes to a sibling when its
        # owner exits, and the sibling has counted since the swarm booted: next to
        # the owner's last values, its totals would read as events of the last few
        # seconds. Nothing but `/metrics` reads these counts in such a process.
        # Answers when it did, for the caller to do it once.
        def start_over
          ProcessCounters.reset!
          History::ACCUMULATOR.reset_lifetime!
          ::Time.now
        end

        private

        # `reaper_reclaimed` counts every OrphanReclaim move in this process;
        # the Reaper's share is counted on its own, so the rest is SelfReconcile.
        # A swarm parent only ever reclaims through its Reaper.
        def counters(out, parent)
          COUNTERS.each do |name, help, key|
            family(out, name, help, 'counter', [[nil, ProcessCounters.value(key)], *swarm_sample(parent, key)])
          end
          by_reaper = ProcessCounters.value(:reaper_drained)
          by_self = [ProcessCounters.value(:reaper_reclaimed) - by_reaper, 0].max
          family(out, 'wurk_jobs_reclaimed_total', 'Orphaned jobs reclaimed, by who found them.', 'counter',
                 [[{ 'source' => 'reaper' }, by_reaper], [{ 'source' => 'self' }, by_self],
                  *swarm_sample(parent, :reaper_reclaimed)])
        end

        def swarm_sample(parent, key) = parent.key?(key) ? [[{ 'source' => 'swarm' }, parent[key]]] : []

        def scheduler(out)
          promoted = ProcessCounters.labelled(:scheduler_promoted)
          family(out, 'wurk_scheduler_promoted_total', 'Jobs this process promoted from the retry and schedule sets.',
                 'counter', Scheduled::SETS.map { |set| [{ 'set' => set }, promoted.fetch(set, 0)] })
        end

        def cron(out)
          outcomes = Cron::SCHEDULERS.product(Cron::OUTCOMES).map do |scheduler, outcome|
            [{ 'scheduler' => scheduler, 'outcome' => outcome },
             ProcessCounters.value([:cron_enqueue_outcomes, [scheduler, outcome]])]
          end
          family(out, 'wurk_cron_enqueue_outcomes_total',
                 'Cron enqueue API decisions in this process; acceptance is not durable delivery.', 'counter', outcomes)
          errors = Cron::SCHEDULERS.product(Cron::PHASES).map do |scheduler, phase|
            [{ 'scheduler' => scheduler, 'phase' => phase }, ProcessCounters.value([:cron_errors, [scheduler, phase]])]
          end
          family(out, 'wurk_cron_errors_total', 'Cron errors in this process; push acceptance may be unknown.',
                 'counter', errors)
          missed = Cron::SCHEDULERS.map do |scheduler|
            [{ 'scheduler' => scheduler }, ProcessCounters.value([:cron_missed_grace, scheduler])]
          end
          family(out, 'wurk_cron_missed_grace_total',
                 'Missed-slot observations suppressing repeats of the last observed miss per entry.', 'counter', missed)
        end

        def redis_pools(out)
          pools = PoolRegistry.live.sort_by { |pool| pool.name.to_s }
          checkout_timeouts(out, pools.map(&:name))
          gauge(out, 'wurk_redis_pool_size', 'Connections a Redis pool may open.',
                pools.map { |pool| [{ 'pool' => pool.name }, pool.size] })
          gauge(out, 'wurk_redis_pool_available', 'Redis pool slots free right now.',
                pools.map { |pool| [{ 'pool' => pool.name }, pool.available] })
        end

        def checkout_timeouts(out, names)
          timeouts = ProcessCounters.labelled(:pool_checkout_timeouts)
          family(out, 'wurk_redis_pool_checkout_timeouts_total', 'Redis pool checkouts that timed out.', 'counter',
                 (names | timeouts.keys).sort_by(&:to_s).map { |pool| [{ 'pool' => pool }, timeouts.fetch(pool, 0)] })
        end

        def job_durations(out)
          out << "# HELP wurk_job_duration_seconds Successful job run time per class, in this process.\n" \
                 "# TYPE wurk_job_duration_seconds histogram\n"
          capped_durations(History::ACCUMULATOR.lifetime).each do |klass, (count, ms, hist)|
            cumulative = 0
            hist.each_with_index do |n, i|
              sample(out, 'wurk_job_duration_seconds_bucket', { 'class' => klass, 'le' => HISTOGRAM_LE[i] },
                     cumulative += n)
            end
            sample(out, 'wurk_job_duration_seconds_sum', { 'class' => klass }, ms / 1000.0)
            sample(out, 'wurk_job_duration_seconds_count', { 'class' => klass }, count)
          end
        end

        # The first HISTOGRAM_CLASSES classes this process saw as they are, the
        # rest summed under `other`. Not the busiest: a class that overtook one of
        # them would take its counts out of `other`, and a counter that goes down
        # reads as a restart. `lifetime` keeps its classes in that order for good.
        def capped_durations(lifetime)
          kept = lifetime.first(HISTOGRAM_CLASSES).to_h
          lifetime.drop(HISTOGRAM_CLASSES).map(&:last).each do |counts|
            kept[Accumulator::OTHER] = merge_durations(kept[Accumulator::OTHER], counts)
          end
          kept
        end

        def merge_durations(into, counts)
          return counts unless into

          [into[0] + counts[0], into[1] + counts[1], into[2].zip(counts[2]).map(&:sum)]
        end

        def swarm_restarts(out, swarm)
          family(out, 'wurk_swarm_child_restarts_total', 'Children the swarm parent replaced, by reason.', 'counter',
                 RESTART_REASONS.map { |reason| [{ 'reason' => reason.to_s }, swarm.restarts.fetch(reason, 0)] })
          gauge(out, 'wurk_swarm_crash_streak', 'Longest run of young crashes across swarm slots; 0 when none.',
                [[nil, swarm.crash_streak]])
        end
      end
    end
  end
end
