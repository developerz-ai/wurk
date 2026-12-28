# frozen_string_literal: true

require_relative '../test_helper'

# Wurk::UniqueJobs lock types and conflict strategies on real Redis, through the
# real client chain and a server chain invoked around a block that stands in for
# `perform`. The job shapes are the ones a payments/bank-sync app runs: until_executed
# with lock_args + reject, while_executing + reschedule, until_and_while_executing.
# A real worker runs the same in test/ecosystem/sidekiq-unique-jobs-native.
class UniqueJobsLocksTest < Wurk::Test::UnitCase
  # Client middleware that refuses every push of a job once armed.
  class Halt
    class << self
      attr_accessor :armed
    end

    def call(*) = self.class.armed ? nil : yield
  end

  module Jobs
    class Submit
      include Wurk::Job

      sidekiq_options queue: 'payments', lock: :until_executed, on_conflict: :reject, lock_args_method: :lock_args
      def self.lock_args(args) = [args[0]]
    end

    class ProcessRaw
      include Wurk::Job

      sidekiq_options lock: :while_executing, on_conflict: :reschedule, lock_args_method: ->(args) { [args[0]] }
    end

    class Scrape
      include Wurk::Job

      sidekiq_options lock: :until_and_while_executing, on_conflict: :reject, lock_args_method: ->(args) { [args[0]] }
    end

    class Reapply
      include Wurk::Job

      sidekiq_options lock: :until_executed, on_conflict: :reschedule, schedule_in: 30
    end

    class Starting
      include Wurk::Job

      sidekiq_options lock: :until_executing, on_conflict: :log
    end

    class Expiring
      include Wurk::Job

      sidekiq_options lock: :until_expired, lock_ttl: 60
    end

    class Raising
      include Wurk::Job

      sidekiq_options lock: :until_executed, on_conflict: :raise
    end

    class Replacing
      include Wurk::Job

      sidekiq_options lock: :until_executed, on_conflict: :replace
    end

    # Pushes its continuation from `after_unlock`, once its own lock is gone.
    class Chain
      include Wurk::Job

      sidekiq_options lock: :until_executed, on_conflict: :reject, lock_args_method: ->(args) { [args[0]] }

      def perform(_slice, step)
        @next = step + 1 if step < 2
      end

      def after_unlock
        self.class.perform_async(1, @next) if @next
      end
    end

    class Limited
      include Wurk::Job

      sidekiq_options lock: :until_executed, lock_limit: 2, on_conflict: :log
    end

    class Handover
      include Wurk::Job

      sidekiq_options lock: :until_and_while_executing, on_conflict: :reschedule
    end

    class LimitedRaising
      include Wurk::Job

      sidekiq_options lock: :until_executed, lock_limit: 2, on_conflict: :raise
    end

    class RaisingAtRun
      include Wurk::Job

      sidekiq_options lock: :while_executing, on_conflict: :raise
    end

    class Split
      include Wurk::Job

      sidekiq_options lock: :until_executed, on_conflict: { client: :log, server: :reject }
    end
  end

  def setup
    super
    Wurk::UniqueJobs.reset!
    Wurk::UniqueJobs.config.lock_ttl = 7200
    Wurk::UniqueJobs.config.lock_timeout = nil
    Wurk.configuration.client_middleware.add(Wurk::UniqueJobs::Middleware::Client)
    @server = Wurk::Middleware::Chain.new(Wurk.configuration)
    @server.add(Wurk::UniqueJobs::Middleware::Server)
  end

  def teardown
    Wurk.configuration.client_middleware.remove(Wurk::UniqueJobs::Middleware::Client)
    Wurk::UniqueJobs.reset!
  ensure
    super
  end

  # ---- helpers ----------------------------------------------------------

  def push(klass, *args, queue: nil, at: nil)
    item = { 'class' => klass, 'args' => args }
    item['queue'] = queue if queue
    item['at'] = at if at
    Wurk::Client.push(item)
  end

  # The payloads as a worker gets them, oldest first: the JSON the client wrote.
  def queued(klass)
    queue = klass.get_sidekiq_options['queue'] || 'default'
    raw = Wurk.redis { |c| c.call('LRANGE', "queue:#{queue}", 0, -1) }.reverse
    raw.map { |json| Wurk.load_json(json) }.select { |job| job['class'] == klass.name }
  end

  def perform(job, &block)
    block ||= -> {}
    ran = false
    @server.invoke(Wurk.const_get(job['class']).new, job, job['queue']) do
      ran = true
      block.call
    end
    ran
  end

  def digest_of(job) = job['lock_digest'].delete_suffix(':RUN')
  def locked_jids(digest) = Wurk.redis { |c| c.call('HKEYS', "#{digest}:LOCKED") }

  # An unlock leaves a 5-second "1" in QUEUED to wake a waiter, as the gem's does.
  def lock_keys
    keys = Wurk.redis { |c| c.call('KEYS', 'uniquejobs:*') }
    keys.reject { |k| k == 'uniquejobs:changelog' || k.end_with?(':QUEUED') }
  end

  # What unlocks left in QUEUED for a waiter to take.
  def signals(digest) = Wurk.redis { |c| c.call('LRANGE', "#{digest}:QUEUED", 0, -1) }

  # The oldest job of `klass`, taken off its queue as a worker would.
  def drain(klass)
    job = queued(klass).first
    Wurk.redis { |c| c.call('DEL', "queue:#{job['queue']}") }
    job
  end

  # What the lock code logged while the block ran.
  def logged
    io = StringIO.new
    Wurk::UniqueJobs.logger = ::Logger.new(io)
    yield
    io.string
  ensure
    Wurk::UniqueJobs.logger = nil
  end

  def dead = Wurk::DeadSet.new
  def scheduled = Wurk::ScheduledSet.new

  # ---- until_executed ---------------------------------------------------

  def test_enqueue_claim_is_available_for_cleanup_when_lock_metadata_write_fails
    item = {
      'jid' => SecureRandom.hex(12),
      'lock_digest' => "uniquejobs:#{SecureRandom.hex(16)}",
      'lock' => 'until_executed',
      'lock_info' => true
    }
    locksmith_class = Class.new(Wurk::UniqueJobs::Locksmith) do
      private

      def write_lock_info(_conn)
        raise RedisClient::ConnectionError, 'lost INFO write'
      end
    end
    locksmith = locksmith_class.new(item)
    token = Wurk::UniqueJobs::Run.enqueue_token
    claims = []

    assert_raises(RedisClient::ConnectionError) do
      locksmith.lock_for_enqueue(token) { claims << [locksmith, token] }
    end
    assert_equal [[locksmith, token]], claims
    assert_equal [item.fetch('jid')], locked_jids(item.fetch('lock_digest'))
    assert locksmith.abandon_enqueue(token)
    assert_empty locked_jids(item.fetch('lock_digest'))
  end

  # `lock_limit: 2`: two holders of one digest at once, the third refused until
  # one of them finishes, and each unlock frees only its own slot.
  def test_lock_limit_admits_that_many_holders_of_one_digest
    first = push(Jobs::Limited, 'acct-1')
    second = push(Jobs::Limited, 'acct-1')

    assert first
    assert second
    assert_nil push(Jobs::Limited, 'acct-1'), 'a third holder got past lock_limit: 2'
    digest = queued(Jobs::Limited).first['lock_digest']

    assert_equal [first, second].sort, locked_jids(digest).sort
    assert perform(queued(Jobs::Limited).first)
    assert_equal [second], locked_jids(digest)
    third = push(Jobs::Limited, 'acct-1')

    assert third, 'the freed slot was not reused'
    assert_equal [second, third].sort, locked_jids(digest).sort
    assert_nil push(Jobs::Limited, 'acct-1')
  end

  # Each unlock leaves a "1" in QUEUED and renews its 5 seconds, so a lock taken
  # more often than that kept one for every job it had ever run.
  def test_a_busy_lock_keeps_no_more_wake_signals_than_it_has_slots
    { Jobs::Starting => 1, Jobs::Limited => 2 }.each do |klass, slots|
      jobs = Array.new(5) do
        assert push(klass, 'acct-1')
        drain(klass).tap { |job| assert perform(job) }
      end

      assert_equal ['1'] * slots, signals(jobs.last['lock_digest']), klass.name
    end
  end

  def test_until_executed_reject_refuses_the_same_lock_args_and_buries_the_duplicate
    first = push(Jobs::Submit, 42, 'order-a')

    assert first
    assert_nil push(Jobs::Submit, 42, 'order-b')
    assert_equal 1, dead.size
    assert_equal [42, 'order-b'], dead.first.args
    assert push(Jobs::Submit, 43, 'order-a'), 'other lock args were refused'
    assert_equal [first], locked_jids(queued(Jobs::Submit).first['lock_digest'])
  end

  def test_the_rejected_duplicate_leaves_the_holders_lock_alone
    handlers = Wurk.configuration.death_handlers
    handlers << Wurk::UniqueJobs::Server::DEATH_HANDLER
    holder = push(Jobs::Submit, 1)
    push(Jobs::Submit, 1)

    assert_equal [holder], locked_jids(queued(Jobs::Submit).first['lock_digest'])
  ensure
    handlers.delete(Wurk::UniqueJobs::Server::DEATH_HANDLER)
  end

  def test_until_executed_unlocks_after_perform_and_keeps_the_lock_through_a_failure
    push(Jobs::Submit, 7)
    job = queued(Jobs::Submit).first

    assert_raises(RuntimeError) { perform(job) { raise 'bank timeout' } }
    assert_equal [job['jid']], locked_jids(job['lock_digest']), 'the lock must hold while the job waits to retry'
    assert_nil push(Jobs::Submit, 7)

    assert perform(job), 'the retry must run under its own lock'
    assert_empty lock_keys
    assert push(Jobs::Submit, 7)
  end

  # A job whose lock went to another jid while it waited does not run.
  def test_until_executed_skips_perform_when_another_job_holds_the_lock
    push(Jobs::Submit, 9)
    job = queued(Jobs::Submit).first
    Wurk::UniqueJobs::Digests.new.delete_by_digest(job['lock_digest'])
    other = job.merge('jid' => 'other-jid')
    Wurk::UniqueJobs::Locksmith.new(other).lock

    log = logged { refute perform(job) }

    assert_match(/WARN.*Did not run job with id \(#{job['jid']}\)/, log)
    assert_includes log, "(class=#{Jobs::Submit.name} queue=payments held_by=other-jid)"
  end

  def test_death_releases_the_lock
    push(Jobs::Submit, 5)
    job = queued(Jobs::Submit).first
    Wurk::UniqueJobs::Server::DEATH_HANDLER.call(job, RuntimeError.new('dead'))

    assert_empty lock_keys
    assert push(Jobs::Submit, 5)
  end

  # An until_executing job gives its lock up as it starts, so the next one is queued
  # under the same digest by the time it dies.
  def test_death_leaves_the_lock_of_a_successor_alone
    push(Jobs::Starting, 5)
    job = drain(Jobs::Starting)
    successor = nil
    assert_raises(RuntimeError) do
      perform(job) do
        successor = push(Jobs::Starting, 5)
        raise 'fails for good'
      end
    end
    Wurk::UniqueJobs::Server::DEATH_HANDLER.call(job, RuntimeError.new('dead'))

    assert_equal [successor], locked_jids(job['lock_digest'])
    assert_nil push(Jobs::Starting, 5), 'a duplicate was queued beside the successor'
  end

  def test_death_frees_only_its_own_slot_of_a_lock_limit
    push(Jobs::Limited, 5)
    other = push(Jobs::Limited, 5)
    job = queued(Jobs::Limited).first
    Wurk::UniqueJobs::Server::DEATH_HANDLER.call(job, RuntimeError.new('dead'))

    assert_equal [other], locked_jids(job['lock_digest'])
    assert push(Jobs::Limited, 5), 'the dead job kept its slot'
    assert_nil push(Jobs::Limited, 5), 'a third job got past lock_limit: 2'
  end

  def test_a_scheduled_job_keeps_its_lock_through_the_wait_and_its_promotion
    jid = push(Jobs::Submit, 3, at: Time.now.to_f + 600)
    digest = Wurk.load_json(scheduled.first.value)['lock_digest']
    ttl = Wurk.redis { |c| c.call('PTTL', "#{digest}:LOCKED") }

    assert_operator ttl, :>, 7_200_000, 'the TTL must cover the wait as well'
    assert_nil push(Jobs::Submit, 3)
    # Promotion runs the client chain again with the job's own jid.
    promoted = Wurk.load_json(scheduled.first.value).except('at')

    assert Wurk::Client.push(promoted)
    assert_equal [jid], locked_jids(digest)
  end

  def test_until_executed_reschedule_pushes_the_duplicate_later_without_a_lock
    holder = push(Jobs::Reapply, 11)

    assert_nil push(Jobs::Reapply, 11)
    entry = scheduled.first

    assert_equal [11], entry.args
    assert_in_delta Time.now.to_f + 30, entry.at.to_f, 2
    refute entry.item.key?('rescheduled'), 'the bypass flag must not reach the payload'
    refute entry.item.key?('lock_digest'), 'the rescheduled push takes no lock'
    assert_equal [holder], locked_jids(queued(Jobs::Reapply).first['lock_digest'])
  end

  # As in the gem: the rescheduled copy takes the lock when it runs, so it runs
  # only if the holder is done by then; while the holder still holds, it is dropped.
  def test_a_rescheduled_until_executed_copy_runs_only_once_the_holder_is_done
    push(Jobs::Reapply, 12)
    holder = queued(Jobs::Reapply).first
    push(Jobs::Reapply, 12)
    copy = Wurk.load_json(scheduled.first.value)

    refute perform(copy.dup), 'the copy ran beside the holder'
    assert perform(holder)
    assert perform(copy.dup), 'the copy did not run after the holder finished'
    assert_empty lock_keys
  end

  # The hook runs on the job instance after its lock is released, so a push of
  # the same lock args from there is accepted.
  def test_after_unlock_on_the_instance_can_push_the_continuation
    push(Jobs::Chain, 1, 0)
    job = queued(Jobs::Chain).first
    instance = Jobs::Chain.new
    @server.invoke(instance, job, job['queue']) { instance.perform(*job['args']) }

    assert_equal([[1, 0], [1, 1]], queued(Jobs::Chain).map { |j| j['args'] })
  end

  # ---- until_executing --------------------------------------------------

  def test_until_executing_unlocks_before_perform_and_relocks_on_failure
    push(Jobs::Starting, 1)
    job = queued(Jobs::Starting).first
    during = nil

    assert_raises(RuntimeError) do
      perform(job) do
        during = locked_jids(job['lock_digest'])
        raise 'boom'
      end
    end
    assert_empty during
    assert_equal [job['jid']], locked_jids(job['lock_digest'])
  end

  # ---- while_executing --------------------------------------------------

  def test_while_executing_takes_no_lock_at_push_and_reschedules_a_concurrent_copy
    push(Jobs::ProcessRaw, 'session-1', 'chunk-a')
    push(Jobs::ProcessRaw, 'session-1', 'chunk-b')
    first, second = queued(Jobs::ProcessRaw)

    assert_empty lock_keys
    second_ran = nil
    perform(first) do
      # The client already wrote the runtime digest into the payload, as the gem does.
      assert_equal "#{digest_of(first)}:RUN", first['lock_digest']
      assert_equal [first['jid']], locked_jids(first['lock_digest'])
      second_ran = perform(second)
    end

    refute second_ran, 'two copies ran at once'
    assert_equal [%w[session-1 chunk-b]], scheduled.map(&:args)
    assert_empty lock_keys
    assert perform(Wurk.load_json(scheduled.first.value)), 'the rescheduled copy runs once the first is done'
  end

  def test_while_executing_unlocks_when_perform_raises
    push(Jobs::ProcessRaw, 's')
    job = queued(Jobs::ProcessRaw).first

    assert_raises(RuntimeError) { perform(job) { raise 'x' } }
    assert_empty lock_keys
  end

  # ---- until_and_while_executing ----------------------------------------

  def test_until_and_while_executing_hands_the_push_lock_to_a_runtime_lock
    holder = push(Jobs::Scrape, 'conn-1')

    assert_nil push(Jobs::Scrape, 'conn-1'), 'the push lock held'
    assert_equal 1, dead.size
    job = queued(Jobs::Scrape).first
    during = nil
    perform(job) do
      during = push(Jobs::Scrape, 'conn-1')
      second = queued(Jobs::Scrape).last

      refute perform(second), 'the runtime lock let a second copy run'
    end

    assert during, 'the push lock must be off while the job runs'
    assert_equal 2, dead.size, 'the copy refused at runtime goes to the dead set'
    assert_equal holder, job['jid']
  end

  def test_until_and_while_executing_takes_the_push_lock_back_when_perform_raises
    push(Jobs::Scrape, 'conn-2')
    job = queued(Jobs::Scrape).first

    assert_raises(RuntimeError) { perform(job) { raise 'login failed' } }
    assert_equal [job['jid']], locked_jids(job['lock_digest'])
    assert_empty locked_jids("#{job['lock_digest']}:RUN")
    assert_nil push(Jobs::Scrape, 'conn-2'), 'a duplicate got in while the job waits to retry'
  end

  # The unlock at the start of a run leaves a wake signal on the push lock for five
  # seconds. It is no holder: a copy that comes to run meanwhile meets the runtime
  # lock and is rescheduled again, where it used to be dropped without a word.
  def test_until_and_while_executing_a_wake_signal_is_not_a_holder
    push(Jobs::Handover, 1)
    push(Jobs::Handover, 1)
    copy = Wurk.load_json(scheduled.first.value)
    scheduled.clear
    first = drain(Jobs::Handover)
    perform(first) do
      assert_equal ['1'], signals(digest_of(first)), 'precondition: the signal is there'
      refute perform(copy)
    end

    assert_equal 1, scheduled.size, 'the copy was dropped instead of rescheduled'
    assert perform(Wurk.load_json(scheduled.first.value)), 'nobody holds either lock now'
  end

  def test_until_and_while_executing_a_job_dropped_for_its_push_lock_is_logged
    push(Jobs::Scrape, 'conn-3')
    job = queued(Jobs::Scrape).first
    other = job.merge('jid' => 'other-jid')

    log = logged { refute perform(other) }

    assert_match(/WARN.*Did not run job with id \(other-jid\).*class=#{Jobs::Scrape.name}/, log)
  end

  # ---- until_expired ----------------------------------------------------

  def test_until_expired_outlives_perform_until_its_ttl
    push(Jobs::Expiring, 1)
    job = queued(Jobs::Expiring).first

    assert perform(job)
    assert_equal [job['jid']], locked_jids(job['lock_digest'])
    assert_nil push(Jobs::Expiring, 1)
    score = Wurk.redis { |c| c.call('ZSCORE', 'uniquejobs:expiring_digests', job['lock_digest']) }.to_f

    assert_in_delta Time.now.to_f + 60_000, score, 5_000
    assert_operator Wurk.redis { |c| c.call('PTTL', job['lock_digest']) }, :<=, 60_000
  end

  # ---- the other strategies ---------------------------------------------

  def test_raise_strategy_raises_conflict
    holder = push(Jobs::Raising, 1)
    error = assert_raises(Wurk::UniqueJobs::Conflict) { push(Jobs::Raising, 1) }

    assert_match(/uniquejobs:\h+ is already scheduled or processing \(held_by=#{holder}\)\z/, error.message)
    assert_equal holder, error.holder
  end

  # The gem's own way to raise it, which an app's strategy may use.
  def test_conflict_without_a_holder_reads_as_the_gems
    error = assert_raises(Wurk::UniqueJobs::Conflict) { raise Wurk::UniqueJobs::Conflict, 'lock_digest' => 'uniquejobs:x' }

    assert_equal 'Item with the key: uniquejobs:x is already scheduled or processing', error.message
    assert_nil error.holder
  end

  def test_a_conflict_under_a_lock_limit_names_the_last_job_to_take_a_slot
    push(Jobs::LimitedRaising, 1)
    last = push(Jobs::LimitedRaising, 1)

    assert_equal last, assert_raises(Wurk::UniqueJobs::Conflict) { push(Jobs::LimitedRaising, 1) }.holder
  end

  def test_a_runtime_conflict_names_the_running_job
    2.times { push(Jobs::RaisingAtRun, 1) }
    first, second = queued(Jobs::RaisingAtRun)
    error = nil

    perform(first) { error = assert_raises(Wurk::UniqueJobs::Conflict) { perform(second) } }

    assert_equal first['jid'], error.holder
  end

  # An app's own strategy gets it too.
  def test_a_custom_strategy_reads_the_holder
    seen = nil
    strategy = Class.new(Wurk::UniqueJobs::OnConflict::Strategy) { define_method(:call) { seen = holder } }
    Wurk::UniqueJobs.config.add_strategy(:note, strategy)
    holder = push(Jobs::Submit, 1)
    Wurk::Client.push('class' => Jobs::Submit, 'args' => [1], 'on_conflict' => 'note')

    assert_equal holder, seen
  end

  def test_log_strategy_names_the_class_the_queue_and_the_holder_but_no_arguments
    holder = push(Jobs::Limited, 'secret-arg', queue: 'low')
    second = push(Jobs::Limited, 'secret-arg', queue: 'low')
    log = logged { assert_nil push(Jobs::Limited, 'secret-arg', queue: 'low') }

    assert_match(/Skipping job with id \(\h+\) because lock_digest: \(uniquejobs:\h+\) already exists/, log)
    assert_includes log, "(class=#{Jobs::Limited.name} queue=low held_by=#{second})"
    refute_includes log, holder
    refute_includes log, 'secret-arg'
  end

  # Nothing else says that the job is gone.
  def test_reschedule_logs_a_push_that_client_middleware_halts
    push(Jobs::ProcessRaw, 's', 'a')
    push(Jobs::ProcessRaw, 's', 'secret-arg')
    first, second = queued(Jobs::ProcessRaw)
    Wurk.configuration.client_middleware.add(Halt)
    log = logged do
      perform(first) do
        Halt.armed = true
        perform(second)
      end
    end

    assert_equal 0, scheduled.size
    assert_match(/WARN.*Could not reschedule job with id \(#{second['jid']}\).*client middleware halted/, log)
    assert_includes log, "(class=#{Jobs::ProcessRaw.name} queue=default held_by=#{first['jid']})"
    refute_includes log, 'secret-arg'
  ensure
    Halt.armed = false
    Wurk.configuration.client_middleware.remove(Halt)
  end

  def test_reschedule_logs_a_class_it_cannot_push
    push = lambda do
      Wurk::Client.push('class' => 'NotLoadedHere', 'args' => [], 'lock' => 'until_executed',
                        'on_conflict' => 'reschedule')
    end
    holder = push.call
    log = logged { assert_nil push.call }

    assert_match(/WARN.*Could not reschedule job with id .*not a job class loaded.*class=NotLoadedHere/, log)
    assert_includes log, "held_by=#{holder}"
  end

  def test_replace_strategy_swaps_the_queued_holder_for_the_new_push
    old = push(Jobs::Replacing, 1, queue: 'default')
    new = push(Jobs::Replacing, 1, queue: 'default')

    assert new
    refute_equal old, new
    assert_equal([new], queued(Jobs::Replacing).map { |j| j['jid'] })
    assert_equal [new], locked_jids(queued(Jobs::Replacing).first['lock_digest'])
  end

  def test_log_strategy_drops_quietly_and_hash_form_splits_client_and_server
    push(Jobs::Split, 1)

    assert_nil push(Jobs::Split, 1)
    assert_equal 0, dead.size
    holder = queued(Jobs::Split).first
    intruder = holder.merge('jid' => 'intruder')

    refute perform(intruder)
    assert_equal 0, dead.size, 'until_executed has no server conflict to send anywhere'
  end

  # ---- switches -----------------------------------------------------------

  def test_disabled_config_takes_no_lock
    Wurk::UniqueJobs.config.enabled = false
    push(Jobs::Submit, 1)

    assert push(Jobs::Submit, 1)
    assert_empty lock_keys
  end

  def test_a_job_without_lock_passes_through
    klass = Class.new { include Wurk::Job }
    self.class.const_set(:Plain, klass)

    assert push(klass, 1)
    assert push(klass, 1)
    assert_empty lock_keys
  ensure
    self.class.send(:remove_const, :Plain)
  end

  def test_digests_api_lists_and_deletes
    push(Jobs::Submit, 1)
    push(Jobs::Submit, 2)
    digests = Wurk::UniqueJobs::Digests.new

    assert_equal 2, digests.count
    total, _cursor, page = digests.page(page_size: 10)

    assert_equal 2, total
    assert_kind_of Wurk::UniqueJobs::Lock, page.first
    assert_equal 2, digests.delete_by_pattern('*')
    assert_empty lock_keys
  end

  def test_changelog_records_only_with_history
    Wurk::UniqueJobs.config.max_history = 0
    push(Jobs::Submit, 1)

    assert_equal(0, Wurk.redis { |c| c.call('ZCARD', 'uniquejobs:changelog') })
    Wurk::UniqueJobs.config.max_history = 10
    push(Jobs::Submit, 2)
    entries = Wurk::UniqueJobs::Changelog.new.entries

    assert_equal(['Locked'], entries.map { |e| e['message'] })
    assert_equal 'queue_and_lock.lua', entries.first['script']
  end
end
