# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../bench/soak/leadership/store'
require_relative '../../bench/soak/leadership/verdict'
require_relative '../../bench/soak/leadership/worker'
require 'tmpdir'
require 'open3'
require 'rbconfig'

class SoakLeadershipTest < Wurk::Test::UnitCase
  ROUTE = 'redis://127.0.0.1:1234/1'

  def test_dense_actual_cas_points_prove_a_bound_without_ttl_interpolation
    result = judge(trace)

    assert_equal 'pass', result.fetch(:status)
    assert_in_delta 15.1, result.fetch(:max_possible_absence_seconds), 0.001
  end

  def test_long_partition_windows_are_not_excluded_and_do_not_prove_absence
    [35, 90].each do |duration|
      events = trace(points: [1, duration + 17], finish: duration + 18)
      add(events, 10, 'coordinator', 'partition_applied', 't0' => 2, 't1' => 2.01)
      add(events, 10, 'coordinator', 'partition_cleared', 't0' => duration + 2, 't1' => duration + 2.01)
      # Coordinator seals its writer after adding the fault receipts.
      add(events, 10, 'coordinator', 'writer_checkpoint')
      result = judge(events, finish: duration + 18)

      assert_equal 'unknown', result.fetch(:status)
      assert_operator result.fetch(:max_possible_absence_seconds), :>=, 35
      assert_nil result.fetch(:proven_absence_seconds)
      assert_equal 1, result.fetch(:observed_post_fault_successes).size
    end
  end

  def test_cached_state_and_nil_samples_are_not_presence_evidence
    events = trace.reject { |event| event['kind'] == 'cas' }

    assert_equal 'unknown', judge(events).fetch(:status)
  end

  def test_missing_or_wrong_parent_registration_invalidates_actor_points
    events = trace
    events.find { |event| event['kind'] == 'actor_registered' }['actor']['birth'] = 'another-lifetime'

    assert_equal 'unknown', judge(events).fetch(:status)
  end

  def test_actual_connection_route_and_process_lifetime_are_required
    %w[route life_after owner].each do |field|
      events = trace
      events.select { |event| event['kind'] == 'cas' }.each { |event| event[field] = 'wrong' }

      assert_equal 'unknown', judge(events).fetch(:status)
    end
  end

  def test_unverified_or_unexpected_store_epoch_is_unknown
    [false, nil].each do |valid|
      events = trace
      events.find { |event| event['kind'] == 'epoch_verified' }['valid'] = valid

      assert_equal 'unknown', judge(events).fetch(:status)
    end
  end

  def test_writer_failure_or_missing_final_checkpoint_cannot_yield_green
    events = trace
    events.find { |event| event['kind'] == 'writer_end' && event['role'] == 'actor' }['failed'] = true

    assert_equal 'unknown', judge(events).fetch(:status)

    events = trace.reject { |event| event['kind'] == 'writer_end' && event['role'] == 'actor' }

    assert_equal 'unknown', judge(events).fetch(:status)
  end

  def test_missing_receipt_sequence_cannot_yield_green
    events = trace
    events.find { |event| event['kind'] == 'writer_end' && event['role'] == 'actor' }['seq'] += 1

    assert_equal 'unknown', judge(events).fetch(:status)
  end

  def test_each_actual_cas_must_remain_in_one_verified_epoch
    events = trace
    events.select { |event| event['kind'] == 'cas' }.each { |event| event['epoch_after'] = 'different' }

    assert_equal 'unknown', judge(events).fetch(:status)
  end

  def test_exact_35_second_possible_gap_is_not_a_strict_pass
    result = judge(trace(points: [0.1, 35], finish: 36), finish: 36)

    assert_equal 35, result.fetch(:max_possible_absence_seconds)
    assert_equal 'unknown', result.fetch(:status)
  end

  def test_store_is_reaped_when_epoch_publication_fails
    store_class = Class.new do
      prepend WurkSoak::Leadership::Store

      attr_reader :signal

      private

      def kill(signal)
        @signal = signal
      end
    end
    store = store_class.new
    previous = ENV.to_h.slice('SOAK_LEADERSHIP', 'SOAK_LEADERSHIP_EPOCH')
    Dir.mktmpdir('leadership-store') do |dir|
      ENV['SOAK_LEADERSHIP'] = File.join(dir, 'events.jsonl')
      ENV['SOAK_LEADERSHIP_EPOCH'] = File.join(dir, 'missing', 'epoch.json')

      assert_raises(Errno::ENOENT) { store.send(:kill, :TERM) }
      assert_equal :TERM, store.signal
    end
  ensure
    %w[SOAK_LEADERSHIP SOAK_LEADERSHIP_EPOCH].each { |key| ENV[key] = previous[key] }
  end

  def test_receipt_failure_does_not_modify_the_shared_lua_loader
    receipt_write_failure { |_path| nil }

    refute_includes Wurk::Lua::Loader.singleton_class.ancestors, WurkSoak::Leadership::LuaReceipt
  end

  def test_failed_receipt_write_preserves_real_lua_result_and_leaves_sticky_failure
    receipt_write_failure do |path, loader|
      result = Wurk.redis do |conn|
        loader.eval_cached(conn, :leader_campaign, keys: ['dear-leader'],
                                                   argv: [Wurk::Component.identity, 30])
      end

      assert_equal 1, result

      ENV['SOAK_LEADERSHIP'] = path
      WurkSoak::Leadership::Evidence.close
      row = JSON.parse(File.read(path))

      assert row.fetch('failed')
      assert_equal 2, row.fetch('seq')
    end
  end

  def test_failed_receipt_write_preserves_original_lua_exception
    receipt_write_failure do |_path, loader|
      assert_raises(RedisClient::CommandError) do
        Wurk.redis do |conn|
          loader.eval_cached(conn, :leader_campaign, keys: ['dear-leader'],
                                                     argv: [Wurk::Component.identity, 'invalid'])
        end
      end
    end
  end

  def test_terminal_close_failure_after_written_bytes_exits_nonzero
    program = <<~RUBY
      module FinalReceiptCloseFailure
        def open(path, *args, **kwargs, &block)
          result = super
          raise IOError, 'synthetic receipt close failed' if path == ENV.fetch('SOAK_LEADERSHIP')
          result
        end
      end
      File.singleton_class.prepend(FinalReceiptCloseFailure)
      WurkSoak::Leadership::Evidence.role = 'actor'
    RUBY
    Dir.mktmpdir('leadership-close') do |dir|
      path = File.join(dir, 'events.jsonl')
      app = File.expand_path('../../bench/soak/app', __dir__)
      _out, error, status = Open3.capture3({ 'SOAK_LEADERSHIP' => path }, RbConfig.ruby,
                                           '-rbundler/setup', '-Ilib', '-r', app, '-e', program)

      assert_equal 70, status.exitstatus, error
      assert File.file?(path), 'failure happened after the complete receipt was written'
    end
  end

  def test_nonzero_actor_exit_or_unverified_supervisor_cannot_yield_green
    events = trace
    events.find { |row| row['kind'] == 'actor_reaped' }['success'] = false

    assert_equal 'unknown', judge(events).fetch(:status)

    events = trace
    events.find { |row| row['kind'] == 'supervisor_reaped' }['success'] = false

    assert_equal 'unknown', judge(events).fetch(:status)
  end

  def test_terminal_barrier_observes_a_background_failure_before_sealing
    program = <<~RUBY
      evidence = WurkSoak::Leadership::Evidence
      evidence.role = 'actor'
      ready = Queue.new
      hold = Queue.new
      main = Thread.current
      barrier = Class.new(Mutex) do
        define_method(:synchronize) do |&block|
          begin
            result = super(&block)
          rescue IOError
            ready << true
            hold.pop
            raise
          else
            ready << true unless Thread.current == main
            result
          end
        end
      end
      evidence.send(:state)[:lock] = barrier.new
      original = File.method(:open)
      failed = false
      File.define_singleton_method(:open) do |path, *args, **keywords, &block|
        result = original.call(path, *args, **keywords, &block)
        if path == ENV.fetch('SOAK_LEADERSHIP') && !failed
          failed = true
          raise IOError, 'synthetic write failure after full bytes'
        end
        result
      end
      Thread.new { evidence.record('background') }
      ready.pop
      evidence.finish_process
      Process.exit!(0)
    RUBY
    Dir.mktmpdir('leadership-barrier') do |dir|
      app = File.expand_path('../../bench/soak/app', __dir__)
      _out, error, status = Open3.capture3({ 'SOAK_LEADERSHIP' => File.join(dir, 'events.jsonl') },
                                           RbConfig.ruby, '-rbundler/setup', '-Ilib', '-r', app, '-e', program)

      assert_equal 70, status.exitstatus, error
    end
  end

  def test_no_writer_can_append_after_its_terminal_seal
    receipt_write_failure do |path|
      evidence = WurkSoak::Leadership::Evidence
      ENV['SOAK_LEADERSHIP'] = path
      evidence.record('before')
      evidence.close
      evidence.record('after')
      rows = File.readlines(path).map { |line| JSON.parse(line) }

      assert_equal(%w[before writer_end], rows.map { |row| row.fetch('kind') })
      refute_predicate evidence, :failed?
    end
  end

  private

  def receipt_write_failure
    evidence = WurkSoak::Leadership::Evidence
    saved = evidence.instance_variable_get(:@state)
    old = ENV.to_h.slice('SOAK_LEADERSHIP', 'SOAK_LEADERSHIP_EPOCH')
    Dir.mktmpdir('soak-leadership') do |dir|
      ENV['SOAK_LEADERSHIP'] = File.join(dir, 'missing', 'events.jsonl')
      ENV['SOAK_LEADERSHIP_EPOCH'] = File.join(dir, 'epoch.json')
      File.write(ENV.fetch('SOAK_LEADERSHIP_EPOCH'), JSON.generate('state' => 'ready', 'epoch' => 'test'))
      evidence.instance_variable_set(:@state, nil)
      evidence.role = 'actor'
      loader = Class.new(Wurk::Lua::Loader)
      loader.singleton_class.prepend(WurkSoak::Leadership::LuaReceipt)
      yield File.join(dir, 'events.jsonl'), loader
    end
  ensure
    %w[SOAK_LEADERSHIP SOAK_LEADERSHIP_EPOCH].each { |key| old.key?(key) ? ENV[key] = old[key] : ENV.delete(key) }
    evidence.instance_variable_set(:@state, saved)
  end

  def trace(points: [0.1, 15.1, 30.1], finish: 31)
    events = []
    add(events, 10, 'coordinator', 'epoch_ready', 'epoch' => 'store', 'route' => ROUTE)
    supervisor = { 'pid' => 20, 'birth' => 'b20', 'parent' => 10 }
    add(events, 10, 'coordinator', 'supervisor_registered', 'supervisor' => supervisor)
    actor = { 'pid' => 30, 'birth' => 'b30', 'owner' => 'host:30:nonce', 'parent' => 20, 'parent_birth' => 'b20',
              'route' => ROUTE }
    add(events, 20, 'supervisor', 'actor_registered', 'actor' => actor)
    add(events, 30, 'actor', 'actor_hello', actor.except('pid', 'birth'))
    points.each do |point|
      payload = { 't' => point + 0.2, 't0' => point, 't1' => point + 0.1,
                  'operation' => 'leader_campaign', 'result' => 1,
                  'key' => 'dear-leader', 'owner' => actor['owner'], 'route' => ROUTE, 'db' => 1,
                  'life_before' => 'b30', 'life_after' => 'b30', 'epoch_before' => 'store', 'epoch_after' => 'store' }
      add(events, 30, 'actor', 'cas', payload)
    end
    add(events, 30, 'actor', 'writer_end', 't' => finish + 1)
    add(events, 20, 'supervisor', 'actor_reaped', 'actor' => actor, 'known' => true, 'success' => true,
                                                  't' => finish + 2)
    add(events, 20, 'supervisor', 'writer_end', 't' => finish + 3)
    add(events, 10, 'coordinator', 'supervisor_reaped', 'supervisor' => supervisor,
                                                        'known' => true, 'success' => true, 't' => finish + 3.5)
    add(events, 10, 'coordinator', 'epoch_verified', 'epoch' => 'store', 'valid' => true, 't' => finish + 4)
    add(events, 10, 'coordinator', 'writer_checkpoint', 't' => finish + 5)
    events
  end

  def add(events, pid, role, kind, extra = {})
    seq = events.count { |event| event['pid'] == pid } + 1
    events << { 'kind' => kind, 'pid' => pid, 'birth' => "b#{pid}", 'writer' => "#{pid}:b#{pid}",
                'seq' => seq, 'role' => role, 'clock' => 'boot', 't' => 0, 'failed' => false }.merge(extra)
  end

  def judge(events, finish: 31)
    WurkSoak::Leadership::Verdict.new(events: events, window: [0, finish], route: ROUTE, clock: 'boot').call
  end
end
