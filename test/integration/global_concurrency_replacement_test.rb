# frozen_string_literal: true

require_relative '../test_helper'

# `config.global_concurrency = { queue => 1 }` across separate worker processes
# while one of them is replaced, which is every deploy: the replacement is up and
# fetching before the old process is gone. Real `exe/wurk` processes, no shared
# parent, more jobs waiting than the cap admits.
#
# Each process appends what it does to one Redis list (support/
# global_concurrency_worker.rb). The cap held if no point of that list has two jobs
# running, and the test counts nothing but that list.
class GlobalConcurrencyReplacementTest < Wurk::Test::UnitCase
  ROOT = File.expand_path('../..', __dir__)
  WORKER_FILE = File.expand_path('../support/global_concurrency_worker.rb', __dir__)
  WAITING_JOBS = 12
  BOOT_BUDGET = 60
  # How long the cap is watched while the job that holds it is still running and
  # everybody else is asking.
  WATCH = 3
  SHUTDOWN_TIMEOUT = 25

  def setup
    super
    @queue = "gcr-#{Process.pid}-#{object_id}"
    @events_key = "#{@queue}-events"
    @gate = "#{@queue}-gate"
    @pids = []
    @output = Tempfile.new('global-concurrency-replacement')
  end

  def teardown
    @pids&.each { |pid| kill_quietly(pid) }
    @output&.close!
  ensure
    super
  end

  # The rolling deploy: new process up, old one told to stop, its job still running.
  def test_the_cap_holds_while_a_draining_process_overlaps_its_replacement
    holder, others = two_workers_one_running_job
    replacement = boot
    ::Process.kill('TERM', holder)

    assert wait_for(15) { events.include?(['quiet', holder]) }, "the old process never went quiet\n#{output}"
    watch_the_cap
    release_the_job

    assert_equal 0, exit_status(holder), "the old process did not drain cleanly\n#{output}"
    assert wait_for(60) { finished.size == WAITING_JOBS + 1 }, "#{finished.size} jobs finished\n#{output}"
    assert_cap_held
    assert_equal holder, finished['0'], 'the draining process finished its own job'
    assert_empty starts.map(&:first).uniq - [holder, replacement, *others]
    refute_empty starts.map(&:first).uniq - [holder], 'nobody took the queue over'
    assert_equal 1, starts.count { |_pid, job| job == '0' }, 'the drained job ran twice'
  end

  # The same replacement when the old process never gets to drain. Its slot comes
  # back by expiry (QueueSlot::TTL_SECONDS), its job by reclaim, and neither may put
  # a second job on the queue beside a running one.
  def test_the_cap_holds_when_the_replaced_process_is_killed
    holder, = two_workers_one_running_job
    boot
    ::Process.kill('KILL', holder)
    ::Process.wait(holder)
    @pids.delete(holder)
    redis('RPUSH', @events_key, "killed #{holder}")
    release_the_job

    assert wait_for(Wurk::QueueSlot::TTL_SECONDS + 60) { finished.size == WAITING_JOBS + 1 },
           "#{finished.size} of #{WAITING_JOBS + 1} jobs finished: the killed process still blocks the queue\n#{output}"
    assert_cap_held
    refute_equal holder, finished['0'], 'the killed job was finished by a live process'
    assert wait_for(15) { redis('ZCARD', Wurk::Keys.queue_slot(@queue)).zero? }, 'a slot was leaked'
  end

  private

  # Two processes serving the queue, one job running and gated, the rest waiting.
  # Returns the pid that runs it and the other one.
  def two_workers_one_running_job
    push(0, @gate)
    pids = Array.new(2) { boot }
    (1..WAITING_JOBS).each { |number| push(number, nil) }

    assert wait_for(15) { starts.any? }, "no job ever started\n#{output}"
    holder = starts.first.first

    assert_equal [[holder, '0']], starts
    [holder, pids - [holder]]
  end

  def watch_the_cap
    deadline = monotonic + WATCH
    while monotonic < deadline
      assert_equal 1, starts.size, "a second job started while the cap was taken\n#{events.inspect}"
      sleep 0.1
    end
  end

  # Replays the list: how many jobs were running after each entry. A kill ends
  # whatever its process was running.
  def assert_cap_held
    running = []
    events.each do |event, pid, job|
      case event
      when 'start' then running << [pid, job]
      when 'stop' then running.delete([pid, job])
      when 'killed' then running.reject! { |owner, _job| owner == pid }
      end

      assert_operator running.size, :<=, 1, "#{running.inspect} ran at once in #{events.inspect}"
    end
  end

  def push(number, gate)
    Wurk::Client.push('class' => 'GlobalConcurrencyReplacement::Job', 'queue' => @queue, 'args' => [number, gate],
                      'retry' => false)
  end

  def release_the_job = redis('SET', @gate, '1')

  def events
    redis('LRANGE', @events_key, 0, -1).map do |line|
      event, pid, job = line.split
      [event, Integer(pid), job].compact
    end
  end

  def starts = events.filter_map { |event, pid, job| [pid, job] if event == 'start' }

  # job => pid of the process that finished it
  def finished = events.filter_map { |event, pid, job| [job, pid] if event == 'stop' }.to_h

  def boot
    pid = ::Process.spawn(
      { 'REDIS_URL' => Wurk::Test.redis_url, 'GC_QUEUE' => @queue, 'GC_EVENTS' => @events_key },
      'bundle', 'exec', File.join(ROOT, 'exe', 'wurk'), '-r', WORKER_FILE,
      '-q', @queue, '-c', '2', '-e', 'production', '-t', SHUTDOWN_TIMEOUT.to_s,
      chdir: ROOT, out: @output.path, err: %i[child out]
    )
    @pids << pid

    assert wait_for(BOOT_BUDGET) { events.include?(['up', pid]) }, "worker #{pid} never booted\n#{output}"
    pid
  end

  def output = File.read(@output.path)

  def exit_status(pid)
    status = nil
    wait_for(SHUTDOWN_TIMEOUT + 15) { _, status = ::Process.wait2(pid, ::Process::WNOHANG) }
    @pids.delete(pid) if status
    status&.exitstatus
  end

  def kill_quietly(pid)
    ::Process.kill('KILL', pid)
    ::Process.wait(pid)
  rescue Errno::ESRCH, Errno::ECHILD
    nil
  end

  def redis(*command) = Wurk.redis { |conn| conn.call(*command) }

  def wait_for(seconds)
    deadline = monotonic + seconds
    until (result = yield)
      return false if monotonic > deadline

      sleep 0.1
    end
    result
  end

  def monotonic = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
end
