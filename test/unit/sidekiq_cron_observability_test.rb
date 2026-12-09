# frozen_string_literal: true

require_relative 'sidekiq_cron_test'
require 'timeout'

class SidekiqCronTest
  class W05Refusal
    def call(*) = nil
  end

  class W06Sleeper
    attr_reader :waiting, :signals, :intervals

    def initialize
      @waiting = Queue.new
      @releases = Queue.new
      @signals = 0
      @intervals = []
    end

    def wait(mutex, interval)
      @intervals << interval
      @waiting << true
      mutex.unlock
      @releases.pop
    ensure
      mutex.lock
    end

    def signal
      @signals += 1
      @releases << true
    end
  end

  def w05_time(value)
    original = Time.method(:now)
    Time.define_singleton_method(:now) { value.is_a?(Proc) ? value.call : value }
    yield
  ensure
    Time.define_singleton_method(:now, original)
  end

  def w05_create(slot, name: 'generic_daily', args: [10])
    w05_time(slot - 1) { Sidekiq::Cron::Job.create(entry('name' => name, 'cron' => '0 12 * * * UTC', 'args' => args)) }
    Sidekiq::Cron::Job.find(name)
  end

  def w05_log
    original = Sidekiq.logger
    output = StringIO.new
    Sidekiq.logger = Wurk::Logger.new(output)
    Sidekiq.logger.level = Logger::DEBUG
    yield output
  ensure
    Sidekiq.logger = original
  end

  def test_w05_refused_enqueue_is_an_attempt_not_success_and_warns
    slot = Time.utc(2030, 1, 1, 12)
    job = w05_create(slot)
    Wurk.configuration.client_middleware.add(W05Refusal)
    w05_log do |output|
      w05_time(slot + 10) { assert_nil job.enqueue! }
      assert_equal 0, queued('low')
      assert_equal 1, job.jid_history_from_redis.size, 'retain upstream2.4 attempt-history shape'
      assert_nil job.jid_history_from_redis.first.fetch('jid')
      refute_nil job.last_enqueue_time, 'upstream field records an attempt, not confirmation'

      assert_match(/WARN.*sidekiq-cron.*refus/i, output.string, 'nil JID must not silently log successful enqueue')
      refute_match(/DEBUG.*enqueued generic_daily:/, output.string)
    end
  ensure
    Wurk.configuration.client_middleware.remove(W05Refusal)
  end

  def test_w05_missed_grace_is_observable_without_claiming_or_mutating_legacy_state
    Sidekiq::Cron.configure { |config| config.reschedule_grace_period = 60 }
    slot = Time.utc(2030, 1, 1, 12)
    job = w05_create(slot)
    claim_before = redis('ZRANGE', job.job_enqueued_key, 0, -1, 'WITHSCORES')
    w05_log do |output|
      poller = Wurk::SidekiqCron::Poller.new(Wurk.configuration)
      poller.enqueue(slot + 61)
      poller.enqueue(slot + 62)

      assert_equal 0, queued('low')
      assert_empty job.jid_history_from_redis
      assert_equal claim_before, redis('ZRANGE', job.job_enqueued_key, 0, -1, 'WITHSCORES')

      assert_equal 1, output.string.scan(/WARN.*sidekiq-cron.*missed.*grace/i).size,
                   'report one missed occurrence, not one warning per poll'
    end
    assert job.should_enqueue?(slot + 59), 'late observation cannot prevent an upstream-compatible in-grace probe'
  end

  def test_w08_cron_refusal_has_fixed_outcome_metric
    slot = Time.utc(2030, 1, 1, 12)
    job = w05_create(slot)
    Wurk::Metrics::ProcessCounters.reset!
    Wurk.configuration.client_middleware.add(W05Refusal)

    w05_time(slot + 10) { assert_nil job.enqueue! }

    key = [:cron_enqueue_outcomes, %w[sidekiq_cron refused]]

    assert_equal 1, Wurk::Metrics::ProcessCounters.value(key),
                 'fixed scheduler/outcome labels, no entry, args or JID labels'
  ensure
    Wurk.configuration.client_middleware.remove(W05Refusal)
  end

  def test_w06_real_leadership_gain_can_save_slot_before_default_timer_misses_its_grace
    Sidekiq::Cron.configure do |config|
      config.reschedule_grace_period = 60
      config.cron_poll_interval = 30
    end
    slot = Time.utc(2030, 1, 1, 12)
    job = w05_create(slot)
    clock = slot - 1
    config = Wurk.configuration
    poller = Wurk::SidekiqCron::Poller.new(config)
    poller.define_singleton_method(:mono_ms) { (clock.to_f * 1000).to_i }
    timer = poller.instance_variable_get(:@timer)
    sleeper = W06Sleeper.new
    timer.instance_variable_set(:@sleeper, sleeper)
    launcher = Wurk::Launcher.allocate
    launcher.instance_variable_set(:@config, config)
    launcher.instance_variable_set(:@sidekiq_cron_poller, poller)
    leader = launcher.send(:build_leader)
    gains = 0
    config.on(:leader) { gains += 1 }
    redis('SET', Wurk::Leader::DEFAULT_KEY, 'departed-synthetic-process', 'EX', 30)

    assert_equal 30, Wurk::Leader::DEFAULT_TTL
    assert_equal 30, Wurk::SidekiqCron.configuration.cron_poll_interval

    w05_time(-> { clock }) do
      poller.start
      Timeout.timeout(3) { sleeper.waiting.pop }

      assert_equal [30], sleeper.intervals
      clock = slot + 30
      poller.tick(clock) # Real follower read caches false just before the gain.
      # Virtual interleaving: the previous lease elapsed; the new actual acquire is still in grace.
      clock = slot + 32
      redis('DEL', Wurk::Leader::DEFAULT_KEY)

      assert leader.acquire
      assert_equal 1, gains, 'this is the actual leader lifecycle event, not a stubbed leader?'
      assert job.send(:due_slot, clock)
      Timeout.timeout(3) { sleeper.waiting.pop } if sleeper.signals.positive?
      # The already-running periodic loop resumes later; this is not a new30s wait after gaining.
      clock = slot + 61
      sleeper.signal
      Timeout.timeout(3) { sleeper.waiting.pop }

      assert_nil job.send(:due_slot, clock)
      assert_equal 1, queued('low'), 'leadership gain inside grace must not wait for the next out-of-grace tick'
    end
  ensure
    timer&.terminate
    sleeper&.signal
    poller&.terminate
    leader&.release
  end

  class W05PushError
    def call(*) = raise(ArgumentError, 'synthetic push failure')
  end

  def test_w08_acceptance_does_not_log_arguments_and_counts_once_per_claim
    slot = Time.utc(2030, 1, 1, 12)
    argument = 'synthetic-private-argument-8b206a'
    job = w05_create(slot, args: [argument])
    Wurk::Metrics::ProcessCounters.reset!
    w05_log do |output|
      w05_time(slot + 10) do
        job.test_and_enqueue_for_time!(slot + 10)
        Sidekiq::Cron::Job.find(job.name).test_and_enqueue_for_time!(slot + 10)
      end

      assert_equal 1, queued('low')
      assert_equal 1, Wurk::Metrics::ProcessCounters.value([:cron_enqueue_outcomes, %w[sidekiq_cron accepted]])
      refute_match(/"args"|\{.*retry/, output.string)
      refute_includes output.string, argument
      assert_match(/enqueue accepted/, output.string)
    end
  end

  def test_w08_refusal_does_not_release_the_occurrence
    slot = Time.utc(2030, 1, 1, 12)
    job = w05_create(slot)
    Wurk::Metrics::ProcessCounters.reset!
    Wurk.configuration.client_middleware.add(W05Refusal)
    w05_time(slot + 10) { job.test_and_enqueue_for_time!(slot + 10) }
    Wurk.configuration.client_middleware.remove(W05Refusal)
    w05_time(slot + 11) { Sidekiq::Cron::Job.find(job.name).test_and_enqueue_for_time!(slot + 11) }

    assert_equal 0, queued('low')
    assert_equal 1, Wurk::Metrics::ProcessCounters.value([:cron_enqueue_outcomes, %w[sidekiq_cron refused]])
    assert_nil job.jid_history_from_redis.first.fetch('jid')
  ensure
    Wurk.configuration.client_middleware.remove(W05Refusal)
  end

  def test_w08_push_error_has_unknown_acceptance_and_retains_the_claim
    slot = Time.utc(2030, 1, 1, 12)
    job = w05_create(slot)
    Wurk::Metrics::ProcessCounters.reset!
    Wurk.configuration.client_middleware.add(W05PushError)

    w05_time(slot + 10) do
      assert_raises(ArgumentError) { job.test_and_enqueue_for_time!(slot + 10) }
    end
    assert_equal 1, Wurk::Metrics::ProcessCounters.value([:cron_errors, %w[sidekiq_cron push]])
    assert_equal 0, Wurk::Metrics::ProcessCounters.value([:cron_enqueue_outcomes, %w[sidekiq_cron refused]])
    assert_empty job.jid_history_from_redis
    refute Sidekiq::Cron::Job.find(job.name).should_enqueue?(slot + 11)
  ensure
    Wurk.configuration.client_middleware.remove(W05PushError)
  end

  def test_w08_accepted_then_bookkeeping_error_does_not_become_refused
    slot = Time.utc(2030, 1, 1, 12)
    job = w05_create(slot)
    Wurk::Metrics::ProcessCounters.reset!
    job.define_singleton_method(:add_jid_history) { |_| raise ArgumentError, 'synthetic history failure' }

    w05_time(slot + 10) { assert_raises(ArgumentError) { job.enqueue! } }
    assert_equal 1, queued('low')
    assert_equal 1, Wurk::Metrics::ProcessCounters.value([:cron_enqueue_outcomes, %w[sidekiq_cron accepted]])
    assert_equal 0, Wurk::Metrics::ProcessCounters.value([:cron_enqueue_outcomes, %w[sidekiq_cron refused]])
    assert_equal 1, Wurk::Metrics::ProcessCounters.value([:cron_errors, %w[sidekiq_cron bookkeeping]])
  end

  def test_w05_disabled_claimed_and_not_due_entries_do_not_warn
    Sidekiq::Cron.configure { |config| config.reschedule_grace_period = 60 }
    slot = Time.utc(2030, 1, 1, 12)
    claimed = w05_create(slot, name: 'claimed')
    w05_create(slot, name: 'disabled').disable!

    assert claimed.should_enqueue?(slot + 10)
    Wurk::Metrics::ProcessCounters.reset!
    w05_log do |output|
      poller = Wurk::SidekiqCron::Poller.new(Wurk.configuration)
      poller.enqueue(slot - 1)
      poller.enqueue(slot + 61)
      poller.enqueue(slot + 301)

      refute_match(/missed grace/, output.string)
      assert_equal 0, Wurk::Metrics::ProcessCounters.value([:cron_missed_grace, 'sidekiq_cron'])
    end
  end

  def test_w05_missed_observation_deduplicates_and_prunes_removed_entries
    Sidekiq::Cron.configure { |config| config.reschedule_grace_period = 60 }
    slot = Time.utc(2030, 1, 1, 12)
    job = w05_create(slot)
    poller = Wurk::SidekiqCron::Poller.new(Wurk.configuration)
    Wurk::Metrics::ProcessCounters.reset!
    poller.enqueue(slot + 61)
    poller.enqueue(slot + 62)

    assert_equal 1, Wurk::Metrics::ProcessCounters.value([:cron_missed_grace, 'sidekiq_cron'])
    assert_equal 1, poller.instance_variable_get(:@missed_slots).size
    job.destroy
    poller.enqueue(slot + 63)

    assert_empty poller.instance_variable_get(:@missed_slots)
  end

  def test_w08_prometheus_has_fixed_outcomes_and_no_dynamic_entry_labels
    Wurk::Metrics::ProcessCounters.reset!
    job = w05_create(Time.utc(2030, 1, 1, 12))
    job.enqueue!
    output = Wurk::Metrics::Prometheus.new(Wurk.configuration).render

    assert_includes output, 'wurk_cron_enqueue_outcomes_total{scheduler="sidekiq_cron",outcome="accepted"} 1'
    assert_includes output, 'wurk_cron_enqueue_outcomes_total{scheduler="sidekiq_cron",outcome="refused"} 0'
    assert_includes output, 'wurk_cron_missed_grace_total{scheduler="sidekiq_cron"} 0'
    refute_includes output, job.name
  end

  def test_w06_timer_remembers_wake_before_wait_and_termination_wins
    timer = Wurk::TimerLoop.new(30)
    sleeper = W06Sleeper.new
    timer.instance_variable_set(:@sleeper, sleeper)
    timer.wake
    Timeout.timeout(3) { timer.wait }

    assert_empty sleeper.intervals, 'wake before wait must not get lost'
    timer.wake
    timer.terminate
    timer.wake

    timer.run { flunk 'termination must win over pending wake' }
    assert_empty sleeper.intervals
    timer.reset
    timer.wake
    Timeout.timeout(3) { timer.wait }

    assert_empty sleeper.intervals
  ensure
    timer&.terminate
  end

  def test_w06_leader_renewal_does_not_wake_and_stopped_poller_stays_stopped
    poller = Wurk::SidekiqCron::Poller.new(Wurk.configuration)
    launcher = Wurk::Launcher.allocate
    launcher.instance_variable_set(:@config, Wurk.configuration)
    launcher.instance_variable_set(:@sidekiq_cron_poller, poller)
    leader = launcher.send(:build_leader)
    timer = poller.instance_variable_get(:@timer)
    sleeper = W06Sleeper.new
    timer.instance_variable_set(:@sleeper, sleeper)

    assert leader.acquire
    assert_equal 1, sleeper.signals
    assert leader.acquire
    assert_equal 1, sleeper.signals
    poller.terminate
    signals = sleeper.signals
    leader.release

    assert leader.acquire
    assert_equal signals, sleeper.signals
  ensure
    poller&.terminate
    leader&.release
  end

  class W08Statsd
    attr_reader :events

    def initialize = @events = []
    def increment(name, **options) = @events << [name, options]
  end

  def test_w08_statsd_uses_existing_client_and_fixed_labels
    previous = Wurk.configuration.dogstatsd
    sink = W08Statsd.new
    Wurk.configuration.dogstatsd = -> { sink }
    Wurk::Metrics::Statsd.reset!
    job = w05_create(Time.utc(2030, 1, 1, 12))

    refute_nil job.enqueue!
    event = sink.events.find { |name, _| name == 'sidekiq.cron.enqueue_outcomes' }

    refute_nil event
    assert_equal ['scheduler:sidekiq_cron', 'outcome:accepted'], event.last.fetch(:tags)
    refute_includes event.inspect, job.name
  ensure
    Wurk.configuration.dogstatsd = previous
    Wurk::Metrics::Statsd.reset!
  end

  def test_w08_metrics_render_does_not_activate_native_cron
    require 'open3'
    library = ENV.fetch('CRON_CANDIDATE_LIB', File.expand_path('../../lib', __dir__))
    script = 'require "wurk"; Wurk::Metrics::Prometheus.new(Wurk.configuration); ' \
             'Wurk::Metrics::ProcessFamilies.render(+""); puts defined?(Wurk::SidekiqCron).inspect'
    output, status = Open3.capture2e(RbConfig.ruby, '-I', library, '-e', script)

    assert_predicate status, :success?, output
    assert_equal 'nil', output.lines.last.strip
  end

  def test_w06_gain_wakeup_still_respects_actual_lease_loss
    slot = Time.utc(2030, 1, 1, 12)
    job = w05_create(slot)
    poller = Wurk::SidekiqCron::Poller.new(Wurk.configuration)
    redis('SET', Wurk::Leader::DEFAULT_KEY, Wurk::Component.identity)

    assert_predicate poller, :leader?, 'prime real positive cache'
    poller.leadership_gained
    redis('SET', Wurk::Leader::DEFAULT_KEY, 'different-synthetic-process')
    poller.tick(slot + 10)

    assert_equal 0, queued('low')
    assert_empty job.jid_history_from_redis
  ensure
    poller&.terminate
  end
end
