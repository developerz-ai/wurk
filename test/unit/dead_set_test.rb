# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../support/batch_spy'
require 'securerandom'

# DeadSet-specific behaviors: trim (two-axis), kill (notify_failure default,
# death-handler firing). Generic JobSet behaviors covered in job_set_test.rb.
#
# Parallel safety: every test operates on a per-instance ZSET named
# "dead-<pid>-<object_id>" instead of the global `dead` key. Trim limits ride
# in via kwargs so we don't have to mutate `Wurk.configuration` (which is
# process-global and races across threads).
class DeadSetTest < Wurk::Test::UnitCase
  parallelize_me!

  def setup
    super
    @ns      = "#{Process.pid}-#{object_id}"
    @dead    = "dead-#{@ns}"
    @source  = "retry-#{@ns}"
    @pool    = Wurk.configuration.redis_pool
    @saved_handlers = Wurk.configuration.death_handlers.dup
  end

  def teardown
    @pool.with { |c| c.call('UNLINK', @dead, @source, Wurk::Keys::STAT_DEATHS) }
    Wurk.configuration.death_handlers.replace(@saved_handlers)
  ensure
    super
  end

  # --- name --------------------------------------------------------------

  def test_default_name_is_dead
    assert_equal 'dead', Wurk::DeadSet.new.name
  end

  def test_accepts_custom_name
    assert_equal @dead, Wurk::DeadSet.new(@dead).name
  end

  # --- kill --------------------------------------------------------------

  def test_kill_zadds_payload_with_current_score
    payload = Wurk.dump_json(base_item)
    before = ::Process.clock_gettime(::Process::CLOCK_REALTIME)

    dead_set.kill(payload, notify_failure: false)

    score = @pool.with { |c| c.call('ZSCORE', @dead, payload) }

    refute_nil score
    assert_operator score.to_f, :>=, before
  end

  def test_kill_fires_death_handlers_when_notify
    received = []
    Wurk.configuration.death_handlers << ->(job, ex) { received << [job['jid'], ex] }
    jid = "dh-#{@ns}"
    kill_payload(base_item('jid' => jid))

    assert_equal 1, received.size
    assert_equal jid, received.first.first
    assert_kind_of RuntimeError, received.first.last
  end

  def test_kill_skips_death_handlers_when_notify_false
    received = []
    Wurk.configuration.death_handlers << ->(_job, _ex) { received << :called }
    payload = Wurk.dump_json(base_item)

    dead_set.kill(payload, notify_failure: false)

    assert_empty received
  end

  # Sidekiq synthesizes RuntimeError("Job killed by API") with a backtrace
  # when no `ex:` is given (#207). Keyed by jid — handlers are process-global
  # and this class runs parallel.
  def test_kill_synthesizes_api_kill_exception
    received = {}
    jid = "apim-#{@ns}"
    Wurk.configuration.death_handlers << ->(job, ex) { received[job['jid']] = ex }

    kill_payload(base_item('jid' => jid))

    ex = received[jid]

    assert_instance_of RuntimeError, ex
    assert_equal Wurk::DeadSet::API_KILL_MESSAGE, ex.message
    refute_nil ex.backtrace
    assert_match(/dead_set_test\.rb/, ex.backtrace.first, 'the backtrace starts at whoever called kill')
  end

  # M7: the synthesized exception is built only for the handlers, so a kill
  # that notifies none never walks the caller's stack.
  def test_a_kill_without_notification_builds_no_exception
    built = 0
    set = dead_set
    set.define_singleton_method(:api_kill_error) { (built += 1) && super() }
    set.kill(Wurk.dump_json(base_item('jid' => "quiet-#{@ns}")), notify_failure: false)

    assert_equal 0, built
  end

  def test_kill_uses_provided_exception
    received_ex = nil
    Wurk.configuration.death_handlers << ->(_job, ex) { received_ex = ex }
    custom = ArgumentError.new('boom')
    payload = Wurk.dump_json(base_item)

    dead_set.kill(payload, notify_failure: true, ex: custom)

    assert_same custom, received_ex
  end

  def test_kill_swallows_death_handler_errors
    Wurk.configuration.death_handlers << ->(_job, _ex) { raise 'handler boom' }
    payload = Wurk.dump_json(base_item)

    dead_set.kill(payload, notify_failure: true)

    refute_nil(@pool.with { |c| c.call('ZSCORE', @dead, payload) })
  end

  # --- trim --------------------------------------------------------------

  # Sidekiq's rank trim is `ZREMRANGEBYRANK dead 0 -max_jobs` (spec §31.8),
  # which keeps max_jobs-1 of a full set — NOT max_jobs. Drop-in contract:
  # match it byte-for-byte. Seeding 5 recent entries (scores dodge the
  # timeout axis) and trimming to max_jobs:3 must leave exactly the 2
  # highest-scored survivors; the old `-(max_jobs+1)` would leave 3.
  def test_trim_caps_to_dead_max_jobs
    now = ::Process.clock_gettime(::Process::CLOCK_REALTIME)
    payloads = seed_dead((0...5).map { |i| [now + i, "tm-#{@ns}-#{i}"] })
    dead_set.trim(max_jobs: 3, timeout: 60_000)

    survivors = payloads.select { |p| @pool.with { |c| c.call('ZSCORE', @dead, p) } }

    assert_equal payloads.last(2), survivors
  end

  # kill_raw is the shared morgue primitive behind JobRetry#send_to_morgue and
  # Processor#parse_or_kill: ZADD the raw payload (score=now) then #trim, no
  # death handlers. Recent seed scores isolate the rank axis from the timeout
  # axis so only the -max_jobs cap decides survivors.
  def test_kill_raw_adds_raw_payload_and_trims
    now = ::Process.clock_gettime(::Process::CLOCK_REALTIME)
    seed_dead((0...4).map { |i| [now - 4 + i, "kr-seed-#{@ns}-#{i}"] })
    raw = "raw-#{@ns}"

    dead_set.kill_raw(raw, max_jobs: 2, timeout: 60_000)

    score = @pool.with { |c| c.call('ZSCORE', @dead, raw) }

    refute_nil score, 'raw payload must be ZADDed'
    assert_operator score.to_f, :>=, now
    # 4 seeded + raw = 5, capped to max_jobs-1 = 1 survivor: the newest (raw).
    survivors = @pool.with { |c| c.call('ZRANGE', @dead, 0, -1) }

    assert_equal [raw], survivors
  end

  # The set is capped, so its size stops moving once full; the death count
  # keeps growing through the trim, by queue and by the class a reader would
  # recognise (an ActiveJob's wrapped class, not the wrapper).
  def test_every_kill_is_counted_past_the_trim
    3.times { kill_payload(base_item, notify_failure: false, max_jobs: 1, timeout: 60_000) }
    kill_payload(base_item('wrapped' => 'MailerJob', 'queue' => 'mailers'), notify_failure: false)
    dead_set.kill_raw('not json {')

    assert_equal [[{ 'queue' => 'default', 'class' => 'DeadSetTestJob' }, 3],
                  [{ 'queue' => 'mailers', 'class' => 'MailerJob' }, 1],
                  [{ 'queue' => 'unknown', 'class' => 'unknown' }, 1]],
                 Wurk::Metrics::Deaths.samples(@pool.with { |c| c.call('HGETALL', Wurk::Keys::STAT_DEATHS) })
  end

  def test_trim_runs_both_axes_in_one_multi
    log = Wurk::Test::BatchSpy.record { dead_set.trim(max_jobs: 3, timeout: 60) }

    assert_equal [%i[multi multi], %w[ZREMRANGEBYSCORE ZREMRANGEBYRANK]],
                 [log.map(&:first), log.map { |_, cmd| cmd.first }]
  end

  def test_trim_evicts_expired_by_score
    now = ::Process.clock_gettime(::Process::CLOCK_REALTIME)
    expired, fresh = seed_dead([[now - 600, "ex-#{@ns}"], [now, "fr-#{@ns}"]])
    dead_set.trim(max_jobs: 1_000_000, timeout: 60)

    assert_nil(@pool.with { |c| c.call('ZSCORE', @dead, expired) })
    refute_nil(@pool.with { |c| c.call('ZSCORE', @dead, fresh) })
  end

  def test_kill_with_trim_false_skips_trim
    # Seed enough entries that max_jobs:1 would normally trim everything.
    seed_dead((0...5).map { |i| [i.to_f, "skip-seed-#{@ns}-#{i}"] })
    skip_opts = { notify_failure: false, trim: false, max_jobs: 1, timeout: 60_000 }
    payload1 = kill_payload(base_item('jid' => "nt1-#{@ns}"), **skip_opts)
    payload2 = kill_payload(base_item('jid' => "nt2-#{@ns}"), **skip_opts)

    refute_nil(@pool.with { |c| c.call('ZSCORE', @dead, payload1) })
    refute_nil(@pool.with { |c| c.call('ZSCORE', @dead, payload2) })
    # The seeded entries should also survive — trim was skipped.
    assert_operator @pool.with { |c| c.call('ZCARD', @dead) }, :>=, 7
  end

  # --- kill_page ---------------------------------------------------------

  # What #kill writes, moved out of the source set: the bytes as they were, at
  # the time of the kill, and each job counted.
  def test_kill_page_moves_the_payloads_unchanged_and_counts_them
    payloads = seed_source(3)
    before = ::Process.clock_gettime(::Process::CLOCK_REALTIME)

    assert_equal 3, dead_set.kill_page(@source, payloads, notify_failure: false)

    rows = @pool.with { |c| c.call('ZRANGE', @dead, 0, -1, 'WITHSCORES') }.flatten.each_slice(2).to_a

    assert_equal payloads.sort, rows.map(&:first).sort
    assert(rows.all? { |_, score| score.to_f.between?(before, ::Process.clock_gettime(::Process::CLOCK_REALTIME)) })
    assert_equal(0, @pool.with { |c| c.call('EXISTS', @source) })
    assert_equal 3, deaths
  end

  # Retried, deleted or killed from another tab since the page was read.
  def test_kill_page_skips_a_job_that_already_left_the_set
    here, gone = seed_source(2)
    @pool.with { |c| c.call('ZREM', @source, gone) }
    received = []
    Wurk.configuration.death_handlers << ->(job, _ex) { received << Wurk.dump_json(job) }

    assert_equal 1, dead_set.kill_page(@source, [here, gone])
    assert_equal [here], received
    assert_equal([here], @pool.with { |c| c.call('ZRANGE', @dead, 0, -1) })
    assert_equal 1, deaths
    assert_equal 0, dead_set.kill_page(@source, [gone])
    assert_equal 0, dead_set.kill_page(@source, [])
  end

  def test_kill_page_notifies_for_every_job_past_a_handler_that_raises
    payloads = seed_source(3)
    received = []
    Wurk.configuration.death_handlers << lambda do |job, ex|
      received << [job['jid'], ex.message]
      raise 'tracker is down' if received.size == 1
    end

    assert_equal 3, dead_set.kill_page(@source, payloads)
    assert_equal(payloads.map { |raw| [Wurk.load_json(raw)['jid'], Wurk::DeadSet::API_KILL_MESSAGE] }, received)
  end

  def test_kill_page_trims_once_and_holds_the_cap_for_a_page_larger_than_it
    payloads = seed_source(6)
    log = Wurk::Test::BatchSpy.record do
      assert_equal 6, dead_set.kill_page(@source, payloads, notify_failure: false, max_jobs: 2, timeout: 60)
    end

    # One short of the cap, as Sidekiq's own ZREMRANGEBYRANK leaves it.
    assert_equal(1, @pool.with { |c| c.call('ZCARD', @dead) })
    assert_equal(1, log.count { |_, command| command.first == 'ZREMRANGEBYRANK' })
    assert_equal 6, deaths, 'the trim does not hide a death'
  end

  # The write into the dead set comes first, so a server that refuses it
  # leaves the job where it was.
  def test_kill_page_leaves_the_jobs_in_place_when_the_dead_set_refuses_the_write
    payloads = seed_source(2)
    @pool.with { |c| c.call('SET', @dead, 'not a sorted set') }

    assert_raises(RedisClient::CommandError) { dead_set.kill_page(@source, payloads) }
    assert_equal(payloads.sort, @pool.with { |c| c.call('ZRANGE', @source, 0, -1) }.sort)
  end

  # redis-client sends a command again when its reply was lost. The second run
  # finds the jobs moved, by this very call, and still answers with them.
  def test_a_replayed_kill_script_names_the_same_jobs
    payloads = seed_source(2)
    argv = payloads.flat_map { |raw| ['1700000000.25', raw] }
    replies = Array.new(2) do
      @pool.with { |c| Wurk::Lua::Loader.eval_cached(c, :kill_page, keys: [@source, @dead], argv: argv) }
    end

    assert_equal [payloads, payloads], replies
  end

  # `DeadSet#kill_all` re-kills what is already dead: nothing may drop out.
  def test_kill_page_within_the_dead_set_keeps_the_jobs
    payloads = seed_dead([[1.0, "in-0-#{@ns}"], [2.0, "in-1-#{@ns}"]])

    assert_equal 2, dead_set.kill_page(@dead, payloads, notify_failure: false)
    assert_equal(payloads.sort, @pool.with { |c| c.call('ZRANGE', @dead, 0, -1) }.sort)
  end

  private

  # `count` jobs in a set of this test's own; returns their payloads.
  def seed_source(count)
    payloads = Array.new(count) { |i| Wurk.dump_json(base_item('jid' => "kp-#{i}-#{@ns}")) }
    @pool.with { |c| payloads.each_with_index { |raw, i| c.call('ZADD', @source, i, raw) } }
    payloads
  end

  def deaths
    samples = Wurk::Metrics::Deaths.samples(@pool.with { |c| c.call('HGETALL', Wurk::Keys::STAT_DEATHS) })
    samples.sum { |_, count| count }
  end

  def dead_set
    Wurk::DeadSet.new(@dead)
  end

  def seed_dead(rows)
    rows.map do |score, jid|
      payload = Wurk.dump_json(base_item('jid' => jid))
      @pool.with { |c| c.call('ZADD', @dead, score, payload) }
      payload
    end
  end

  def kill_payload(item, **opts)
    payload = Wurk.dump_json(item)
    dead_set.kill(payload, opts)
    payload
  end

  def base_item(extra = {})
    {
      'class' => 'DeadSetTestJob',
      'args' => [],
      'queue' => 'default',
      'jid' => SecureRandom.hex(12),
      'created_at' => Time.now.to_f
    }.merge(extra)
  end
end
