# frozen_string_literal: true

require_relative '../test_helper'
require 'tmpdir'
require_relative '../../bench/soak/dragonfly_server'
require_relative '../../bench/soak/ledger'

class SoakDragonflyRewindTest < Wurk::Test::UnitCase
  def setup
    super
    skip 'opt-in native Docker lane: WURK_TEST_DRAGONFLY_NATIVE=1' unless ENV['WURK_TEST_DRAGONFLY_NATIVE'] == '1'

    temporary_root = File.expand_path('../../tmp', __dir__)
    FileUtils.mkdir_p(temporary_root)
    @root = Dir.mktmpdir('soak-dragonfly-rewind', temporary_root)
    @server = WurkSoak::DragonflyServer.new(dir: File.join(@root, 'dragonfly')).start
    @clients = []
  end

  def teardown
    @server&.stop
    @clients&.each(&:close)
    FileUtils.rm_rf(@root) if @root
    super
  end

  def test_native_refill_exhaustion_refuses_before_allocating_beyond_the_global_budget
    client = @server.client
    keys = []
    size = client.call('DBSIZE')
    budgets = [{ writes: WurkSoak::DragonflyServer::PRESSURE_WRITE_BUDGET, bytes: 0 },
               { writes: 0, bytes: WurkSoak::DragonflyServer::PRESSURE_BYTE_BUDGET }]

    budgets.each do |budget|
      assert_raises(WurkSoak::PressureSampler::BudgetExceeded) do
        @server.send(:fill_until_refused, client, keys, budget)
      end
    end

    assert_raises(WurkSoak::PressureSampler::BudgetExceeded) do
      @server.send(:fill_until_refused, client, keys, { writes: 0, bytes: 0 }, deadline: 0)
    end
    assert_empty keys
    assert_equal size, client.call('DBSIZE')
  ensure
    client&.close
  end

  def test_native_memory_limit_refuses_new_writes_and_restores_after_failure
    client = @server.client
    limit = client.call('CONFIG', 'GET', 'maxmemory').fetch('maxmemory')
    client.call('SET', 'retained', 'still here')
    interruption = Class.new(StandardError)

    assert_raises(interruption) do
      @server.with_store_full do
        refusal = assert_raises(RedisClient::CommandError) { client.call('SET', 'refused', 'new') }
        assert_match(/out of memory/i, refusal.message)
        assert_equal 'still here', client.call('GET', 'retained')
        raise interruption
      end
    end

    assert_equal limit, client.call('CONFIG', 'GET', 'maxmemory').fetch('maxmemory')
    assert_equal 'OK', client.call('SET', 'recovered', 'new')
    assert_empty remaining_pressure_keys(client)
  ensure
    client&.close
  end

  def test_leadership_identity_tracks_actual_native_process_restart
    initial = @server.leadership_process_identity

    assert_match(/\Adragonfly:/, initial)
    assert_equal initial, @server.leadership_process_identity

    @server.kill9_and_restart
    restarted = @server.leadership_process_identity

    assert_match(/\Adragonfly:/, restarted)
    refute_equal initial, restarted
  end

  def test_leadership_identity_refuses_an_unmatched_namespace_process
    probe = @server.client
    probe.define_singleton_method(:call) { |*| "process_id:999999999\r\ndragonfly_version:1.38.0\r\n" }
    @server.define_singleton_method(:client) { probe }

    assert_nil @server.leadership_process_identity
  end

  def test_native_two_file_snapshot_restores_exact_checkpoint_and_same_fenced_endpoint
    old = enqueue('checkpoint')
    checkpoint = @server.snapshot
    later = enqueue('after-checkpoint')
    endpoint = @server.url
    receipt = @server.restore_snapshot(checkpoint)

    assert_equal 'dragonfly-dfs', checkpoint.format
    assert_equal %w[wurk-soak-0000.dfs wurk-soak-summary.dfs], checkpoint.files.keys.sort
    assert_equal endpoint, @server.url
    assert_equal [old], stored_jids
    assert_equal [later], receipt.fetch('absent_observed_jids')
    assert_equal 'native_snapshot_no_aof', receipt.fetch('persistence_guarantee')
    assert_equal checkpoint.sha256, receipt.fetch('snapshot_sha256')
    assert_equal checkpoint.files.transform_values { |file|
      file.slice('sha256', 'bytes')
    }, receipt.fetch('snapshot_files')
    assert_empty Dir.glob(File.join(@server.dir, '*aof*'))
    assert_equal 'PONG', proxied.call('PING')
    assert_includes direct.call('INFO', 'server'), 'dragonfly_version:'
    # A new acknowledged write is durable only after native SAVE, never by an assumed AOF bootstrap.
    fresh = enqueue('explicit-next-native-checkpoint')
    direct.call('SAVE')
    @server.kill9_and_restart

    assert_equal [old, fresh].sort, stored_jids.sort
  end

  def test_non_rewind_native_restart_retains_its_owned_directory
    @server.stop
    @server = WurkSoak::DragonflyServer.new(dir: File.join(@root, 'non-rewind'), proxy: false, rewind: false).start
    jid = enqueue('non-rewind-native-checkpoint')
    marker = File.join(@server.dir, WurkSoak::SnapshotStorage::OWNER_MARKER)
    owner = File.read(marker)
    direct.call('SAVE')
    @server.kill9_and_restart

    assert_equal owner, File.read(marker)
    assert_equal [jid], stored_jids
    assert_equal 'PONG', direct.call('PING')
  end

  def test_native_snapshot_uses_a_literal_output_directory_with_glob_metacharacters
    @server.stop
    @server = WurkSoak::DragonflyServer.new(dir: File.join(@root, 'soak[native]')).start
    old = enqueue('literal-directory-checkpoint')
    checkpoint = @server.snapshot
    later = enqueue('later')
    receipt = @server.restore_snapshot(checkpoint)

    assert_equal [old], stored_jids
    assert_equal [later], receipt.fetch('absent_observed_jids')
    assert_equal 'PONG', proxied.call('PING')
  end

  def test_native_rewind_reports_older_payload_for_a_retained_job_id
    jid = SecureRandom.hex(12)
    old = JSON.generate('jid' => jid, 'class' => 'WurkSoak::RetryJob', 'queue' => 'soak', 'args' => [1])
    newer = JSON.generate(JSON.parse(old).merge('retry_count' => 1))
    direct.call('ZADD', 'retry', 1, old)
    checkpoint = @server.snapshot
    direct.call('ZREM', 'retry', old)
    direct.call('ZADD', 'retry', 2, newer)

    receipt = @server.restore_snapshot(checkpoint)
    change = receipt.fetch('changed_payload_versions').fetch(jid)

    assert_empty receipt.fetch('absent_observed_jids')
    assert_equal [old], direct.call('ZRANGE', 'retry', 0, -1)
    assert_equal [Digest::SHA256.hexdigest(newer)], change.fetch('missing')
    assert_equal [Digest::SHA256.hexdigest(old)], change.fetch('restored_only')
  end

  def test_any_modified_or_missing_native_shard_is_rejected_before_fencing_live_clients
    checkpoint = @server.snapshot
    later = enqueue('live')
    shard = checkpoint.files.fetch('wurk-soak-0000.dfs').fetch('path')
    File.chmod(0o644, shard)
    File.write(shard, 'SYNTHETIC_CORRUPTION')

    assert_raises(ArgumentError) { @server.restore_snapshot(checkpoint) }
    assert_equal [later], stored_jids
    assert_equal 'PONG', proxied.call('PING')
  end

  def test_a_missing_native_summary_is_rejected_before_cutover
    old = enqueue('live-before-missing-image')
    checkpoint = @server.snapshot
    File.unlink(checkpoint.files.fetch('wurk-soak-summary.dfs').fetch('path'))

    assert_raises(ArgumentError) { @server.restore_snapshot(checkpoint) }
    assert_equal [old], stored_jids
    assert_equal 'PONG', proxied.call('PING')
  end

  def test_native_bootstrap_failure_keeps_endpoint_fenced_and_reaps_owned_container
    checkpoint = @server.snapshot
    endpoint = URI.parse(@server.url).port
    @server.define_singleton_method(:bootstrap_restored_store) { raise IOError, 'synthetic native refusal' }

    assert_raises(IOError) { @server.restore_snapshot(checkpoint) }
    refute_predicate @server, :alive?
    refute @server.proxy_stats.fetch(:reactor_alive)
    assert_raises(Errno::ECONNREFUSED) { TCPSocket.new('127.0.0.1', endpoint) }
  end

  def test_exact_native_storage_differences_do_not_make_the_strict_loss_or_batch_verdict_green
    checkpoint = @server.snapshot
    lost = enqueue('observed-pending')
    unproved = SecureRandom.hex(12)
    path = File.join(@root, 'ledger.tsv')
    rows = [lost, unproved].map { |jid| ['push', 1, 1, jid, 'plain', '-'] }
    rows << ['batch', 1, 1, 'missing-batch', 'batch', '-']
    File.write(path, "#{rows.map { |row| row.join("\t") }.join("\n")}\n")
    receipt = @server.restore_snapshot(checkpoint)
    book = WurkSoak::Ledger::Book.new(path).ingest!
    verdict = WurkSoak::Ledger::Verdict.new(book).to_h
    differences = WurkSoak::RewindReport.new(receipts: [receipt], book:, kinds: { 'WurkSoak::PlainJob' => 'plain' },
                                             verdict:).to_h

    refute verdict.fetch(:balanced)
    assert_equal [lost, unproved].sort, verdict.fetch(:lost).sort
    assert_equal [lost], differences.fetch(:pending_absent_jids)
    assert_includes verdict.fetch(:lost), unproved
    assert_includes verdict.fetch(:batches).fetch(:missing), 'missing-batch'
  end

  private

  def remaining_pressure_keys(client)
    cursor = '0'
    keys = []
    loop do
      cursor, page = client.call('SCAN', cursor, 'MATCH', 'soak:pressure:*', 'COUNT', 1000)
      keys.concat(page)
      break if cursor.to_s == '0'
    end
    keys
  end

  def direct
    client = @server.client
    @clients << client
    client
  end

  def proxied
    client = RedisClient.config(url: @server.url).new_client
    @clients << client
    client
  end

  def enqueue(label)
    jid = SecureRandom.hex(12)
    direct.call('LPUSH', 'queue:soak', JSON.generate('class' => 'WurkSoak::PlainJob', 'jid' => jid,
                                                     'queue' => 'soak', 'args' => [label]))
    jid
  end

  def stored_jids
    direct.call('LRANGE', 'queue:soak', 0, -1).map { |raw| JSON.parse(raw).fetch('jid') }
  end
end
