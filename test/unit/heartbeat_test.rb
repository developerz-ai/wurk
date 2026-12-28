# frozen_string_literal: true

require_relative '../test_helper'
require 'tmpdir'
require 'fileutils'

# Drives Wurk::Heartbeat against real Redis. Each test owns a unique
# identity so parallel runs can't collide on the global `processes` SET
# or per-identity HASH/LIST keys.
class HeartbeatTest < Wurk::Test::UnitCase
  parallelize_me!

  def setup
    super
    @ns = "hb-#{Process.pid}-#{object_id}"
    @config = Wurk::Configuration.new
    @config.logger = ::Logger.new(IO::NULL)
    cap = @config.default_capsule
    cap.queues = ['default']
    cap.concurrency = 3
    @config[:tag] = @ns
    @pool = cap.redis_pool
    @identity = "host-#{@ns}:1234:#{object_id.to_s(16)}"
    @cleanup_keys = [@identity, "#{@identity}:work", "#{@identity}-signals"]
  end

  def teardown
    @pool.with do |c|
      c.call('SREM', Wurk::Keys::PROCESSES, @identity)
      @cleanup_keys.each { |k| c.call('UNLINK', k) }
    end
  ensure
    super
  end

  # --- shape ----------------------------------------------------------

  def test_constants
    assert_equal 10, Wurk::Heartbeat::BEAT_PAUSE
    assert_equal 60, Wurk::Heartbeat::TTL_SECONDS
  end

  def test_includes_component
    assert_includes Wurk::Heartbeat.ancestors, Wurk::Component
  end

  # --- beat! writes -----------------------------------------------------

  def test_beat_adds_identity_to_processes_set
    hb = build_heartbeat

    hb.beat!
    member = @pool.with { |c| c.call('SISMEMBER', Wurk::Keys::PROCESSES, @identity) }

    assert_equal 1, member
  end

  def test_beat_sets_ttl_on_identity_hash
    hb = build_heartbeat

    hb.beat!
    ttl = @pool.with { |c| c.call('TTL', @identity).to_i }

    assert_operator ttl, :>, 0
    assert_operator ttl, :<=, Wurk::Heartbeat::TTL_SECONDS
  end

  def test_beat_writes_info_version_and_identity
    hb = build_heartbeat

    hb.beat!
    info = read_info

    assert_equal Wurk::VERSION, info['version']
    assert_equal @identity, info['identity']
  end

  # ProcessSet, the dashboard and Sidekiq Web parse this JSON; its bytes —
  # field order included — are part of the wire format.
  def test_beat_writes_the_info_json_byte_for_byte
    started_at = 1_700_000_000.25
    hb = Wurk::Heartbeat.new(identity: @identity, config: @config, started_at: started_at)
    hb.beat!
    facts = hb.send(:host_facts)
    json = ->(value) { Wurk.dump_json(value) }
    expected = [
      %({"hostname":#{json[Wurk::Component.hostname]}),
      %("started_at":1700000000.25),
      %("pid":#{::Process.pid}),
      %("tag":#{json[@ns]}),
      %("concurrency":3),
      %("capsules":{"default":{"concurrency":3,"mode":"strict","weights":{"default":0}}}),
      %("queues":["default"]),
      %("weights":[{"default":0}]),
      %("labels":[]),
      %("identity":#{json[@identity]}),
      %("version":#{json[Wurk::VERSION]}),
      %("embedded":false),
      %("cpu_model":#{json[facts['cpu_model']]}),
      %("cores":#{json[facts['cores']]}),
      %("memory_total_kb":#{json[facts['memory_total_kb']]}),
      %("cpu_limit":#{json[facts['cpu_limit']]}),
      %("memory_limit_kb":#{json[facts['memory_limit_kb']]}),
      %("node":#{json[facts['node']]}),
      %("node_zone":#{json[facts['node_zone']]}})
    ].join(',')
    written = @pool.with { |c| c.call('HGET', @identity, 'info') }

    assert_equal expected, written
  end

  # Additive host facts ride the info JSON so the dashboard can group the
  # Busy page by machine. cpu_model may legitimately be nil on exotic
  # platforms; cores and total memory must be positive on any CI box.
  def test_beat_writes_host_hardware_facts
    hb = build_heartbeat

    hb.beat!
    info = read_info

    assert_operator info['cores'], :>, 0
    assert_operator info['memory_total_kb'], :>, 0
    assert_kind_of String, info['cpu_model'] if info['cpu_model']
  end

  # Inside a pod, cores and memory_total_kb are the node's; the limits are
  # the cgroup's, and only one tighter than the machine is reported.
  def test_limits_report_a_cgroup_cap_tighter_than_the_machine
    hb = build_heartbeat
    with_cgroup('cpu.max' => "150000 100000\n", 'memory.max' => "#{2 * (1024**3)}\n") do |cgroup|
      assert_in_delta 1.5, hb.send(:cpu_limit, 8, **cgroup)
      assert_equal 2 * 1024 * 1024, hb.send(:memory_limit_kb, 64 * 1024 * 1024, **cgroup)
    end
  end

  def test_the_smallest_cpu_quota_is_not_rounded_away
    hb = build_heartbeat

    with_cgroup('cpu.max' => "1000 1000000\n") do |cgroup|
      assert_in_delta 0.001, hb.send(:cpu_limit, 8, **cgroup), 1e-9
    end
  end

  def test_limits_are_nil_when_the_cap_is_not_tighter_than_the_machine
    hb = build_heartbeat
    with_cgroup('cpu.max' => "1600000 100000\n", 'memory.max' => "#{128 * (1024**3)}\n") do |cgroup|
      assert_nil hb.send(:cpu_limit, 8, **cgroup)
      assert_nil hb.send(:memory_limit_kb, 64 * 1024 * 1024, **cgroup)
    end
  end

  def test_limits_are_nil_without_a_cgroup
    hb = build_heartbeat
    with_cgroup({}) do |cgroup|
      assert_nil hb.send(:cpu_limit, 8, **cgroup)
      assert_nil hb.send(:memory_limit_kb, 64 * 1024 * 1024, **cgroup)
    end
  end

  # The node a pod runs on comes from the downward API; WURK_NODE_NAME wins
  # over the other common names, and a blank value counts as unset.
  def test_node_reads_the_first_set_env_name
    hb = build_heartbeat
    names = Wurk::Heartbeat::NODE_NAME_ENV

    assert_equal 'egress-2', hb.send(:node_env, names, { 'WURK_NODE_NAME' => 'egress-2', 'NODE_NAME' => 'other' })
    assert_equal 'worker-3', hb.send(:node_env, names, { 'WURK_NODE_NAME' => ' ', 'K8S_NODE_NAME' => 'worker-3' })
    assert_equal 'w', hb.send(:node_env, names, { 'NODE_NAME' => 'w' })
    assert_nil hb.send(:node_env, names, {})
  end

  def test_node_zone_reads_wurk_node_zone
    hb = build_heartbeat

    assert_equal 'us-east-1a', hb.send(:node_env, Wurk::Heartbeat::NODE_ZONE_ENV, { 'WURK_NODE_ZONE' => 'us-east-1a' })
    assert_nil hb.send(:node_env, Wurk::Heartbeat::NODE_ZONE_ENV, {})
  end

  def test_host_facts_are_memoized_per_instance
    hb = build_heartbeat

    first = hb.send(:host_facts)

    assert_same first, hb.send(:host_facts)
  end

  # Etc raises NotImplementedError (a ScriptError, not StandardError) on
  # platforms without sysconf — a heartbeat must degrade to nil, never die.
  # Injected seam instead of patching ::Etc: parallelize_me! runs the other
  # host-facts tests concurrently in this process.
  def test_cores_is_nil_when_etc_raises
    hb = build_heartbeat
    raising_etc = Object.new
    raising_etc.define_singleton_method(:nprocessors) { raise NotImplementedError }

    assert_nil hb.send(:cores, raising_etc)
  end

  # Regression: File.foreach(path).find { } never closes the underlying
  # File — the Enumerator (and its FD) is abandoned until GC finalizes it.
  # cpu_model/memory_total_kb must read via File.open with a block so the
  # FD closes deterministically on return, not on the next GC pass.
  # Minitest 6 dropped minitest/mock; a singleton override on the ::File
  # class object is the stub.
  def test_cpu_model_does_not_use_file_foreach
    skip 'no /proc/cpuinfo on this platform' unless ::File.exist?('/proc/cpuinfo')

    hb = build_heartbeat
    with_file_foreach_disabled do
      result = hb.send(:cpu_model)

      assert_kind_of String, result if result
    end
  end

  def test_memory_total_kb_does_not_use_file_foreach
    skip 'no /proc/meminfo on this platform' unless ::File.exist?('/proc/meminfo')

    hb = build_heartbeat
    with_file_foreach_disabled do
      result = hb.send(:memory_total_kb)

      assert_operator result, :>, 0
    end
  end

  def test_beat_writes_info_tag_and_embedded_default
    hb = build_heartbeat

    hb.beat!
    info = read_info

    assert_equal @ns, info['tag']
    refute info['embedded']
  end

  def test_beat_writes_embedded_flag_when_set
    hb = build_heartbeat(embedded: true)

    hb.beat!
    info = read_info

    assert info['embedded']
  end

  def test_beat_writes_beat_fields
    hb = build_heartbeat

    hb.beat!
    fields = read_beat_fields

    assert_equal '3', fields[0]     # concurrency (cap.concurrency=3)
    assert_equal '0', fields[1]     # busy (WORK_STATE empty)
    assert_equal 'false', fields[3] # quiet (default callable)
  end

  def test_beat_writes_quiet_true_when_callable_returns_true
    flag = true
    hb = build_heartbeat(quiet: -> { flag })

    hb.beat!
    fields = read_beat_fields

    assert_equal 'true', fields[3]
  end

  # --- :heartbeat / :beat events ---------------------------------------

  def test_beat_fires_heartbeat_event_only_on_first_beat
    fires = 0
    @config.on(:heartbeat) { fires += 1 }
    hb = build_heartbeat

    hb.beat!
    hb.beat!

    assert_equal 1, fires
  end

  def test_beat_fires_beat_event_every_call
    fires = 0
    @config.on(:beat) { fires += 1 }
    hb = build_heartbeat

    hb.beat!
    hb.beat!
    hb.beat!

    assert_equal 3, fires
  end

  def test_beat_rearms_first_heartbeat_after_redis_error
    hb = build_heartbeat

    hb.beat!

    refute hb.instance_variable_get(:@first_heartbeat),
           'first beat must clear @first_heartbeat'

    hb.define_singleton_method(:redis) { |&_blk| raise 'down' }
    hb.beat!

    assert hb.instance_variable_get(:@first_heartbeat),
           '@first_heartbeat must be re-armed when beat raises'
  end

  def test_beat_refires_heartbeat_on_recovery_with_fresh_hook
    fires = 0
    hb = build_heartbeat

    @config.on(:heartbeat) { fires += 1 }
    hb.beat!  # fires :heartbeat, oneshot clears the bucket

    hb.define_singleton_method(:redis) { |&_blk| raise 'down' }
    hb.beat!  # raises → @first_heartbeat re-armed
    hb.singleton_class.send(:remove_method, :redis)

    @config.on(:heartbeat) { fires += 1 }
    hb.beat!  # recovers → :heartbeat fires again

    assert_equal 2, fires
  end

  def test_beat_returns_nil_on_redis_error
    hb = build_heartbeat
    hb.define_singleton_method(:redis) { |&_blk| raise 'down' }

    assert_nil hb.beat!
  end

  # --- work hash mirror ------------------------------------------------

  def test_beat_unlinks_work_hash_when_no_in_flight
    Wurk::Processor::WORK_STATE.clear
    @pool.with { |c| c.call('HSET', "#{@identity}:work", 'stale-tid', '{}') }
    hb = build_heartbeat

    hb.beat!
    exists = @pool.with { |c| c.call('EXISTS', "#{@identity}:work") }

    assert_equal 0, exists
  end

  def test_beat_repopulates_work_hash_from_work_state
    tid = "hb-tid-#{object_id}"
    Wurk::Processor::WORK_STATE.set(tid, queue: 'q', payload: 'p', run_at: 1)
    hb = build_heartbeat

    begin
      hb.beat!
      hash = work_hash

      assert_includes hash.keys, tid
    ensure
      Wurk::Processor::WORK_STATE.delete(tid)
    end
  end

  def test_beat_sets_ttl_on_work_hash_when_populated
    tid = "hb-tid-ttl-#{object_id}"
    Wurk::Processor::WORK_STATE.set(tid, queue: 'q', payload: 'p', run_at: 1)
    hb = build_heartbeat

    begin
      hb.beat!
      ttl = @pool.with { |c| c.call('TTL', "#{@identity}:work").to_i }

      assert_operator ttl, :>, 0
      assert_operator ttl, :<=, Wurk::Heartbeat::TTL_SECONDS
    ensure
      Wurk::Processor::WORK_STATE.delete(tid)
    end
  end

  # --- signal drain ----------------------------------------------------

  # K21: ProcessSet::Process#signal LPUSHes, so the drain must RPOP (as
  # Sidekiq's launcher does) to act on signals in the order they were sent —
  # a dashboard "quiet" then "stop" must not run as stop-then-quiet.
  def test_beat_drains_signals_in_the_order_they_were_sent
    sig_key = "#{@identity}-signals"
    @pool.with do |c|
      c.call('LPUSH', sig_key, 'TSTP')
      c.call('LPUSH', sig_key, 'TERM')
    end
    hb = build_heartbeat

    sigs = hb.beat!
    remaining = @pool.with { |c| c.call('LLEN', sig_key) }

    assert_equal 0, remaining.to_i
    assert_equal %w[TSTP TERM], sigs
  end

  # The drain is one counted RPOP: it still takes at most BEAT_PAUSE entries a
  # beat, oldest first, and leaves the rest for the next one.
  def test_beat_drains_at_most_beat_pause_signals_oldest_first
    sig_key = "#{@identity}-signals"
    sent = Array.new(Wurk::Heartbeat::BEAT_PAUSE + 2) { |i| "SIG#{i}" }
    @pool.with { |c| sent.each { |sig| c.call('LPUSH', sig_key, sig) } }
    hb = build_heartbeat

    first = hb.beat!
    second = hb.beat!

    assert_equal sent.first(Wurk::Heartbeat::BEAT_PAUSE), first
    assert_equal sent.drop(Wurk::Heartbeat::BEAT_PAUSE), second
  end

  def test_signal_drain_is_one_command
    spy = Wurk::Test::CommandSpy.new(@pool)
    hb = build_heartbeat
    hb.define_singleton_method(:redis) { |idempotent: false, &blk| spy.with(&blk) } # rubocop:disable Lint/UnusedBlockArgument

    hb.send(:drain_signals)

    assert_equal 1, spy.count
  end

  def test_beat_returns_empty_array_when_no_signals
    hb = build_heartbeat

    sigs = hb.beat!

    assert_equal [], sigs
  end

  # The drain is a second checkout that runs only after the identity write
  # returns, so a failed beat leaves every queued signal in Redis for the next
  # one. Popping first would swallow a dashboard TERM into the beat! rescue.
  def test_failed_identity_write_leaves_signals_queued
    sig_key = "#{@identity}-signals"
    @pool.with { |c| c.call('LPUSH', sig_key, 'TERM') }
    hb = build_heartbeat

    # Minitest 6 dropped minitest/mock; a singleton override is the stub.
    hb.define_singleton_method(:write_beat) { |*| raise 'beat write failed' }

    sigs = hb.beat!
    remaining = @pool.with { |c| c.call('LLEN', sig_key) }

    assert_nil sigs
    assert_equal 1, remaining.to_i
  end

  # --- stop! -----------------------------------------------------------

  def test_stop_removes_identity_from_processes_set
    hb = build_heartbeat
    hb.beat!

    hb.stop!
    member = @pool.with { |c| c.call('SISMEMBER', Wurk::Keys::PROCESSES, @identity) }

    assert_equal 0, member
  end

  def test_stop_unlinks_identity_and_work_hashes
    hb = build_heartbeat
    hb.beat!
    @pool.with { |c| c.call('HSET', "#{@identity}:work", 't', '{}') }

    hb.stop!
    exists_id, exists_work = @pool.with do |c|
      [c.call('EXISTS', @identity), c.call('EXISTS', "#{@identity}:work")]
    end

    assert_equal 0, exists_id
    assert_equal 0, exists_work
  end

  def test_stop_is_safe_when_redis_raises
    hb = build_heartbeat
    hb.define_singleton_method(:redis) { |&_blk| raise 'down' }

    assert_nil hb.stop!
  end

  # --- statsd queue-size emission --------------------------------------

  # With a live statsd client wired but zero queues, the beat must still
  # succeed and emit only the `busy` gauge. Holds STATSD_MUTEX because Statsd.@client is
  # a process-global other suites also rewrite.
  def test_beat_skips_queue_sizes_when_no_queues_configured
    Wurk::Test::STATSD_MUTEX.synchronize do
      recorder = []
      fake_client = build_statsd_client(recorder)
      hb = build_heartbeat
      # queues= rejects [], so set @queues directly to model a capsule that
      # exposes no queues.
      @config.capsules.each_value { |cap| cap.instance_variable_set(:@queues, []) }

      Wurk::Metrics::Statsd.instance_variable_set(:@client, fake_client)
      begin
        refute_nil hb.beat!
      ensure
        Wurk::Metrics::Statsd.reset!
      end

      assert_includes recorder.map { |m| m[1] }, 'sidekiq.busy'
      refute_includes recorder.map { |m| m[1] }, 'sidekiq.queue.size'
    end
  end

  # P6: queue.size is a cluster value, so only the leader LLENs for it.
  def test_only_the_leader_emits_queue_sizes
    Wurk::Test::STATSD_MUTEX.synchronize do
      recorder = []
      Wurk::Metrics::Statsd.instance_variable_set(:@client, build_statsd_client(recorder))
      begin
        build_heartbeat.beat!
        follower = recorder.map { |m| m[1] }
        recorder.clear
        @pool.with { |c| c.call('SET', Wurk::Leader::DEFAULT_KEY, @identity) }
        build_heartbeat.beat!
      ensure
        Wurk::Metrics::Statsd.reset!
        @pool.with { |c| c.call('DEL', Wurk::Leader::DEFAULT_KEY) }
      end

      refute_includes follower, 'sidekiq.queue.size'
      assert_includes recorder.map { |m| m[1] }, 'sidekiq.queue.size'
    end
  end

  # The leader speaks for the cluster, so it also reports the queues that only
  # other processes serve. Their names come back with one beat's sizes, for the next.
  def test_the_leader_reports_queues_only_other_processes_serve
    elsewhere = "#{@ns}-elsewhere"
    @cleanup_keys << "queue:#{elsewhere}"
    @pool.with do |c|
      c.call('SADD', Wurk::Keys::QUEUES_SET, elsewhere)
      c.call('LPUSH', "queue:#{elsewhere}", '{}', '{}')
    end

    beats = leader_beats(2)

    assert_equal 2, beats.last[:sizes]["queue:#{elsewhere}"]
    assert_includes beats.last[:sizes].keys, 'queue:default'
    assert_equal 3, beats.last[:trips], 'the beat, its signal drain and one pipeline for names and sizes'
  ensure
    @pool.with { |c| c.call('SREM', Wurk::Keys::QUEUES_SET, elsewhere) }
  end

  def test_a_queue_that_is_gone_is_no_longer_reported
    gone = "#{@ns}-gone"
    @pool.with { |c| c.call('SADD', Wurk::Keys::QUEUES_SET, gone) }

    beats = leader_beats(4) do |beat|
      @pool.with { |c| c.call('SREM', Wurk::Keys::QUEUES_SET, gone) } if beat == 2
    end

    assert_equal(0, beats[1][:sizes]["queue:#{gone}"])
    refute beats.last[:sizes].key?("queue:#{gone}")
  ensure
    @pool.with { |c| c.call('SREM', Wurk::Keys::QUEUES_SET, gone) }
  end

  # The beat's write and its signal drain, and nothing for the sizes.
  def test_a_leader_without_statsd_pays_nothing_for_queue_sizes
    assert_equal([2, 2], leader_beats(2, statsd: false).map { |beat| beat[:trips] })
  end

  # P6: once the config is frozen the info JSON is built once, and it is the
  # very bytes the per-beat builder produces.
  def test_frozen_config_caches_the_info_json_byte_for_byte
    hb = build_heartbeat
    fresh = Wurk.dump_json(hb.send(:info_hash))
    @config.define_singleton_method(:frozen?) { true }
    cached = hb.send(:info_json)

    assert_equal fresh, cached
    assert_same cached, hb.send(:info_json)
    hb.beat!

    assert_equal(fresh, @pool.with { |c| c.call('HGET', @identity, 'info') })
  end

  def test_unfrozen_config_rebuilds_the_info_json
    hb = build_heartbeat
    first = hb.send(:info_json)
    @config[:tag] = "#{@ns}-retagged"

    refute_equal first, hb.send(:info_json)
  end

  # --- page size (K26) -------------------------------------------------

  FakeEtc = Struct.new(:value) do
    def sysconf(_name) = value.is_a?(Exception) ? raise(value) : value
  end

  def test_page_size_reads_sysconf
    assert_equal 16_384, Wurk::Heartbeat.page_size(FakeEtc.new(16_384))
  end

  def test_page_size_falls_back_when_sysconf_is_unusable
    [nil, -1, NotImplementedError.new('no sysconf'), ArgumentError.new('bad')].each do |v|
      assert_equal Wurk::Heartbeat::FALLBACK_PAGE_SIZE, Wurk::Heartbeat.page_size(FakeEtc.new(v))
    end
  end

  def test_page_size_constant_matches_this_host
    assert_equal Etc.sysconf(Etc::SC_PAGESIZE), Wurk::Heartbeat::PAGE_SIZE
  end

  def test_statm_rss_uses_the_host_page_size_not_four_kb
    rss_kb = Wurk::Heartbeat.statm_rss_kb("1000 256 50 1 0 100 0\n")

    assert_equal 256 * Wurk::Heartbeat::PAGE_SIZE / 1024, rss_kb
  end

  # --- memory_usage_kb ps fallback -------------------------------------

  # On a host without /proc/self/statm (macOS/BSD), memory_usage_kb takes the
  # `ps` else-branch. We force that branch by stubbing ::File.exist? for the
  # statm path only; everything else delegates to the real implementation.
  def test_beat_uses_ps_fallback_when_proc_statm_absent
    original = ::File.method(:exist?)
    ::File.singleton_class.send(:define_method, :exist?) do |path|
      path == '/proc/self/statm' ? false : original.call(path)
    end
    hb = build_heartbeat

    begin
      refute_nil hb.beat!
      rss = read_beat_fields[4] # 'rss'

      refute_nil rss
      assert_match(/\A\d+\z/, rss)
    ensure
      ::File.singleton_class.send(:define_method, :exist?, original)
    end
  end

  # --- memory jumps -----------------------------------------------------

  def test_a_jump_between_two_beats_names_the_jobs_in_flight
    log = StringIO.new
    @config.logger = ::Logger.new(log)
    hb = build_heartbeat
    rss = [800, 5000, 5000]
    hb.define_singleton_method(:memory_usage_kb) { rss.shift * 1024 }
    hb.beat!

    Wurk::Processor::WORK_STATE.track("hb-mem-#{object_id}", queue: 'q', payload: '{"class":"BigJob","jid":"j1"}',
                                                             run_at: Time.now.to_i) { 2.times { hb.beat! } }

    assert_equal 1, log.string.scan('RSS jumped to 5000 MB').size
    assert_includes log.string, 'Running now: BigJob jid=j1 (started'
  end

  # The beat has already popped the queued signals: a raise here would drop them.
  def test_a_failure_to_describe_the_jump_does_not_lose_the_queued_signals
    hb = build_heartbeat
    rss = [800, 5000]
    hb.define_singleton_method(:memory_usage_kb) { rss.shift * 1024 }
    hb.beat!
    @pool.with { |c| c.call('LPUSH', "#{@identity}-signals", 'TSTP') }

    sigs = Wurk::Processor::WORK_STATE.track("hb-mem-#{object_id}", queue: 'q', payload: 'p', run_at: 1) { hb.beat! }

    assert_equal ['TSTP'], sigs
  end

  private

  def with_cgroup(files)
    root = Dir.mktmpdir('wurk-cgroup')
    files.each { |name, body| File.write(File.join(root, name), body) }
    yield(root: root, proc_cgroup: File.join(root, 'proc-self-cgroup'))
  ensure
    FileUtils.remove_entry(root)
  end

  # Beats `count` times as the leader. One { sizes: { queue tag => gauge },
  # trips: Redis checkouts } per beat; the block runs ahead of each.
  def leader_beats(count, statsd: true)
    Wurk::Test::STATSD_MUTEX.synchronize do
      recorder = []
      trips = 0
      hb = build_heartbeat
      hb.define_singleton_method(:redis) { |*args, **opts, &blk| (trips += 1) && super(*args, **opts, &blk) }
      Wurk::Metrics::Statsd.instance_variable_set(:@client, statsd ? build_statsd_client(recorder) : nil)
      @pool.with { |c| c.call('SET', Wurk::Leader::DEFAULT_KEY, @identity) }
      Array.new(count) do |beat|
        yield beat if block_given?
        recorder.clear
        trips = 0
        hb.beat!
        sizes = recorder.select { |m| m[1] == 'sidekiq.queue.size' }
        { sizes: sizes.to_h { |m| [m[3][:tags].first, m[2]] }, trips: trips }
      end
    ensure
      Wurk::Metrics::Statsd.reset!
      @pool.with { |c| c.call('DEL', Wurk::Leader::DEFAULT_KEY) }
    end
  end

  def build_statsd_client(recorder)
    client = Object.new
    client.define_singleton_method(:gauge) { |metric, value, **opts| recorder << [:gauge, metric, value, opts] }
    client.define_singleton_method(:increment) { |metric, **opts| recorder << [:increment, metric, opts] }
    client
  end

  def build_heartbeat(embedded: false, quiet: nil)
    Wurk::Heartbeat.new(
      identity: @identity,
      config: @config,
      started_at: Time.now.to_f,
      embedded: embedded,
      quiet: quiet
    )
  end

  def read_info
    Wurk.load_json(@pool.with { |c| c.call('HGET', @identity, 'info') })
  end

  def with_file_foreach_disabled
    original = ::File.method(:foreach)
    ::File.define_singleton_method(:foreach) { |*| raise 'must not use File.foreach — abandons the FD until GC' }
    yield
  ensure
    ::File.define_singleton_method(:foreach, original)
  end

  def read_beat_fields
    @pool.with { |c| c.call('HMGET', @identity, 'concurrency', 'busy', 'beat', 'quiet', 'rss', 'rtt_us') }
  end

  def work_hash
    raw = @pool.with { |c| c.call('HGETALL', "#{@identity}:work") }
    raw.is_a?(Hash) ? raw : Hash[*raw]
  end
end
