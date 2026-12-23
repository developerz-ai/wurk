# frozen_string_literal: true

require_relative '../test_helper'

# on_conflict: :replace on lists too long for one atomic script: the holder is
# looked for a window at a time. What it finds, and in which order, is what the
# atomic script finds.
class UniqueJobsReplaceTest < Wurk::Test::UnitCase
  Replace = Wurk::UniqueJobs::OnConflict::Replace
  DIGEST = 'uniquejobs:holder'
  QUEUE = 'queue:replacing'

  # Enough entries that the atomic script declines.
  LONG = Replace::ATOMIC_ENTRIES + 1

  def test_short_lists_take_one_script_call_and_long_ones_a_call_per_window
    fill_queue(Replace::ATOMIC_ENTRIES)

    assert_equal [nil, 1], delete_and_count_scripts
    fill_queue(1)

    # The refusal, three windows of the queue (the last one is empty or short),
    # and one each for the empty schedule and retry sets.
    assert_equal [nil, 1 + (LONG / 1000).succ + 2], delete_and_count_scripts
  end

  # The bound is on the three lists together, or a long retry set would freeze
  # Redis behind an empty queue.
  def test_the_bound_counts_the_schedule_and_the_retry_set_too
    fill_set('schedule', (Replace::ATOMIC_ENTRIES / 2) + 1)
    fill_set('retry', Replace::ATOMIC_ENTRIES / 2)

    assert_operator delete_and_count_scripts.last, :>, 1
  end

  def test_the_holder_is_found_at_either_end_and_in_the_middle_of_a_long_queue
    fill_queue(LONG)
    [0, 1, 999, 1_000, 1_001, LONG / 2, LONG].each do |index|
      others = redis('LRANGE', QUEUE, 0, -1)
      insert(index, holder)

      assert_equal holder, delete, "index #{index}"
      assert_equal others, redis('LRANGE', QUEUE, 0, -1), "index #{index}: nothing else moved"
    end
  end

  def test_only_the_first_of_several_holders_leaves
    fill_queue(LONG)
    redis('RPUSH', QUEUE, holder('tail'))
    redis('LPUSH', QUEUE, holder('head'))

    assert_equal holder('head'), delete
    assert_equal holder('tail'), redis('LINDEX', QUEUE, -1)
    assert_equal LONG + 1, redis('LLEN', QUEUE)
  end

  def test_the_queue_comes_before_the_schedule_and_the_schedule_before_the_retry_set
    fill_queue(LONG)
    redis('LPUSH', QUEUE, holder('queue'))
    redis('ZADD', 'schedule', 50, holder('schedule'))
    redis('ZADD', 'retry', 10, holder('retry'))

    assert_equal [holder('queue'), holder('schedule'), holder('retry'), nil], Array.new(4) { delete }
    assert_equal LONG, redis('LLEN', QUEUE)
  end

  # A bulk schedule puts any number of jobs at one score, more than a window.
  def test_a_set_of_one_score_is_walked_to_its_end
    fill_set('schedule', LONG, score: 100)
    [holder('0'), holder('zzz')].each do |job|
      redis('ZADD', 'schedule', 100, job)

      assert_equal job, delete
    end
    assert_equal LONG, redis('ZCARD', 'schedule')
    assert_nil delete
  end

  # The gem's rule: only entries at or after the digest's own score are looked at.
  def test_entries_before_the_locks_score_are_not_looked_at
    fill_set('retry', LONG)
    redis('ZADD', 'uniquejobs:digests', 500, DIGEST)
    redis('ZADD', 'retry', 499, holder('before'))

    assert_nil delete
    redis('ZADD', 'retry', 500, holder('at'))

    assert_equal holder('at'), delete
  end

  # The scheduler pops due jobs off the low end while the walk is under way,
  # the last entry the walk saw among them.
  def test_entries_popped_between_windows_hide_nothing
    fill_set('schedule', LONG)
    redis('ZADD', 'schedule', LONG + 1, holder)
    popping = ->(_script) { redis('ZREMRANGEBYRANK', 'schedule', 0, 999) }

    after_each_script(popping) { assert_equal holder, delete }
  end

  def test_entries_added_between_windows_hide_nothing
    fill_set('schedule', LONG)
    redis('ZADD', 'schedule', LONG + 1, holder)
    added = 0
    adding = ->(_script) { redis('ZADD', 'schedule', 1, "{\"early\":#{added += 1}}") }

    after_each_script(adding) { assert_equal holder, delete }
  end

  # Through the client: the old job leaves, the new one takes the lock.
  def test_a_push_replaces_the_holder_behind_a_long_queue
    Wurk.configuration.client_middleware.add(Wurk::UniqueJobs::Middleware::Client)
    old = push
    2.times { |i| fill_queue(LONG / 2, 'default', from: i * LONG) }
    new = push

    refute_nil new
    jids = redis('LRANGE', 'queue:default', 0, -1).filter_map { |job| Wurk.load_json(job)['jid'] }

    assert_equal [[new], []], [jids & [new], jids & [old]]
  ensure
    Wurk.configuration.client_middleware.remove(Wurk::UniqueJobs::Middleware::Client)
    Wurk::UniqueJobs.reset!
  end

  # Three pushes of one job. The last frees the first one's lock, and the second
  # takes it before the last can: the last then used to delete the job and the lock
  # of the second too, and was dropped itself, so none was left.
  def test_a_push_that_loses_the_lock_it_freed_leaves_the_winner_alone
    Wurk.configuration.client_middleware.add(Wurk::UniqueJobs::Middleware::Client)
    push
    winner = nil
    intrude = lambda do |script|
      winner = push if script == :unique_jobs_delete_by_digest && winner.nil?
    end
    loser = after_each_script(intrude) { push }
    jobs = redis('LRANGE', 'queue:default', 0, -1).map { |job| Wurk.load_json(job) }
    jids = jobs.map { |job| job['jid'] }

    refute_nil winner
    assert_nil loser
    assert_equal [winner], jids
    assert_equal [winner], redis('HKEYS', "#{jobs.first['lock_digest']}:LOCKED")
  ensure
    Wurk.configuration.client_middleware.remove(Wurk::UniqueJobs::Middleware::Client)
    Wurk::UniqueJobs.reset!
  end

  class Replaced
    include Wurk::Job

    sidekiq_options lock: :until_executed, on_conflict: :replace
  end

  private

  def push = Wurk::Client.push('class' => Replaced, 'args' => [1])
  def delete = Replace.new('queue' => 'replacing', 'lock_digest' => DIGEST).send(:delete_job_by_digest)
  def holder(tag = 'x') = Wurk.dump_json('args' => [tag], 'lock_digest' => DIGEST)
  def redis(*) = Wurk.redis { |c| c.call(*) }

  def fill_queue(count, name = 'replacing', from: 0)
    redis('LPUSH', "queue:#{name}", *Array.new(count) { |i| "{\"args\":[#{from + i}]}" })
  end

  def fill_set(name, count, score: nil)
    redis('ZADD', name, *Array.new(count) { |i| [score || (i + 1), "{\"args\":[#{i}]}"] }.flatten)
  end

  def insert(index, job)
    at = redis('LINDEX', QUEUE, index)
    at ? redis('LINSERT', QUEUE, 'BEFORE', at, job) : redis('RPUSH', QUEUE, job)
  end

  # [what #delete answered, scripts it ran].
  def delete_and_count_scripts
    ran = 0
    [after_each_script(->(_script) { ran += 1 }) { delete }, ran]
  end

  # Runs the block, and `hook` with the name of each script after it ran.
  def after_each_script(hook)
    loader = Wurk::Lua::Loader.singleton_class
    loader.alias_method(:__real_eval_cached, :eval_cached)
    loader.define_method(:eval_cached) { |c, name, **k| __real_eval_cached(c, name, **k).tap { hook.call(name) } }
    yield
  ensure
    loader.alias_method(:eval_cached, :__real_eval_cached)
    loader.remove_method(:__real_eval_cached)
  end
end
