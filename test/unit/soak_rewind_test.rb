# frozen_string_literal: true

require_relative '../test_helper'
require 'tmpdir'
require_relative '../../bench/soak/redis_server'
require_relative '../../bench/soak/ledger'

class SoakRewindTest < Wurk::Test::UnitCase
  def setup
    super
    require_redis_server!
    @root = Dir.mktmpdir('soak-rewind')
    @server = WurkSoak::RedisServer.new(dir: File.join(@root, 'redis'), proxy: true, rewind: true).start
    @clients = []
  end

  def teardown
    @server&.stop
    @clients&.each(&:close)
    FileUtils.rm_rf(@root) if @root
    super
  end

  def test_restores_exact_checkpoint_then_rebuilds_durable_aof_before_reopening_same_endpoint
    old = enqueue('old')
    checkpoint = @server.snapshot
    later = enqueue('later')
    url = @server.url
    receipt = @server.restore_snapshot(checkpoint)

    assert_equal url, @server.url
    assert_equal [old], stored_jids
    assert_equal [later], receipt.fetch('absent_observed_jids')
    assert_equal checkpoint.sha256, receipt.fetch('snapshot_sha256')
    assert receipt.fetch('retained_generation').start_with?(@server.dir)
    assert_equal 'always', direct.call('CONFIG', 'GET', 'appendfsync').fetch('appendfsync')
    fresh = enqueue('new-generation')
    @server.kill9_and_restart

    assert_equal [old, fresh].sort, stored_jids.sort
    assert_equal 'PONG', proxied.call('PING')
  end

  def test_retained_jid_reports_missing_and_restored_payload_versions
    jid = SecureRandom.hex(12)
    older = payload(jid, 'older')
    newer = payload(jid, 'newer')
    direct.call('ZADD', 'retry', 1, older)
    checkpoint = @server.snapshot
    direct.call('ZREM', 'retry', older)
    direct.call('ZADD', 'retry', 2, newer)

    receipt = @server.restore_snapshot(checkpoint)
    path = File.join(@root, 'ledger.tsv')
    File.write(path, "push\t1\t1\t#{jid}\tplain\t-\n")
    book = WurkSoak::Ledger::Book.new(path).ingest!
    verdict = WurkSoak::Ledger::Verdict.new(book).to_h
    report = WurkSoak::RewindReport.new(receipts: [receipt], book: book, kinds: {}, verdict: verdict).to_h
    expected = { 'missing' => [Digest::SHA256.hexdigest(newer)], 'restored_only' => [Digest::SHA256.hexdigest(older)] }

    assert_empty receipt.fetch('absent_observed_jids')
    assert_equal({ jid => expected }, receipt.fetch('changed_payload_versions'))
    assert_equal({ jid => expected }, report.fetch(:changed_payload_versions))
    assert_empty report.fetch(:pending_absent_jids)
    assert_includes report.fetch(:unproven_lost_jids), jid
  end

  def test_exact_storage_ownership_includes_private_lists_and_scheduled_payloads
    checkpoint = @server.snapshot
    private_id = SecureRandom.hex(12)
    scheduled_id = SecureRandom.hex(12)
    key = 'queue:soak|host|123|abcdef123456|0'
    direct.call('LPUSH', key, payload(private_id, 'private'))
    direct.call('ZADD', 'schedule', Time.now.to_f + 60, payload(scheduled_id, 'scheduled'))
    receipt = @server.restore_snapshot(checkpoint)
    before = receipt.fetch('before').fetch('entries')

    assert_equal 'private', before.fetch(private_id).first.fetch('storage')
    assert_equal key, before.fetch(private_id).first.fetch('key')
    assert_equal 'schedule', before.fetch(scheduled_id).first.fetch('storage')
    assert_equal [private_id, scheduled_id].sort, receipt.fetch('absent_observed_jids')
  end

  def test_modified_checkpoint_is_rejected_without_stopping_or_mutating_live_store
    checkpoint = @server.snapshot
    later = enqueue('still-live')
    File.chmod(0o644, checkpoint.path)
    File.write(checkpoint.path, 'not the recorded image')

    assert_raises(ArgumentError) { @server.restore_snapshot(checkpoint) }
    assert_equal [later], stored_jids
    assert_equal 'PONG', proxied.call('PING')
  end

  def test_foreign_checkpoint_is_rejected_before_any_cutover
    other = WurkSoak::RedisServer.new(dir: File.join(@root, 'other'), proxy: true, rewind: true).start
    checkpoint = other.snapshot
    later = enqueue('owned-by-original')

    assert_raises(ArgumentError) { @server.restore_snapshot(checkpoint) }
    assert_equal [later], stored_jids
  ensure
    other&.stop
  end

  def test_strict_loss_and_batch_verdict_remain_red_with_separately_explained_storage_differences
    checkpoint = @server.snapshot
    lost = enqueue('positive-owned-payload')
    done = enqueue('completed-with-stale-payload')
    source = enqueue('handed-off-with-stale-payload', klass: 'WurkSoak::NativeRuntimeJob')
    target = enqueue('accepted-successor', klass: 'WurkSoak::NativeRuntimeJob')
    unproved = SecureRandom.hex(12)
    path = File.join(@root, 'ledger.tsv')
    events = [lost, done, source, target, unproved].map do |id|
      kind = [source, target].include?(id) ? 'native_runtime' : 'plain'
      ['push', 1, 1, id, kind, '-']
    end
    events += [['done', 2, 1, done, 'plain', '-'], ['handoff', 2, 1, source, 'native_runtime', target],
               ['batch', 1, 1, 'missing-batch', 'batch', '-']]
    File.write(path, "#{events.map { |row| row.join("\t") }.join("\n")}\n")
    receipt = @server.restore_snapshot(checkpoint)
    book = WurkSoak::Ledger::Book.new(path).ingest!
    verdict = WurkSoak::Ledger::Verdict.new(book).to_h
    differences = WurkSoak::RewindReport.new(receipts: [receipt], book: book,
                                             kinds: { 'WurkSoak::PlainJob' => 'plain',
                                                      'WurkSoak::NativeRuntimeJob' => 'native_runtime' },
                                             verdict: verdict).to_h

    refute verdict.fetch(:balanced)
    assert_includes verdict.fetch(:lost), unproved
    assert_includes verdict.fetch(:batches).fetch(:missing), 'missing-batch'
    assert_equal [lost, target].sort, differences.fetch(:pending_absent_jids)
    assert_equal [done], differences.fetch(:completed_absent_jids)
    assert_equal [source], differences.fetch(:handed_off_absent_jids)
    refute_includes differences.fetch(:pending_absent_jids), unproved
  end

  def test_unbounded_or_unrecognized_inventory_aborts_before_rewind
    checkpoint = @server.snapshot
    direct.call('LPUSH', 'queue:soak', 'malformed-payload')

    assert_raises(WurkSoak::StoreInventory::InvalidInventory) { @server.restore_snapshot(checkpoint) }
    assert_equal ['malformed-payload'], direct.call('LRANGE', 'queue:soak', 0, -1)
    assert_equal 'PONG', proxied.call('PING')
  end

  def test_rewind_refuses_a_preexisting_unowned_directory
    directory = File.join(@root, 'not-owned')
    FileUtils.mkdir_p(directory)
    File.write(File.join(directory, 'sentinel'), 'untouched')
    other = WurkSoak::RedisServer.new(dir: directory, proxy: true, rewind: true)

    assert_raises(ArgumentError) { other.start }
    assert_equal 'untouched', File.read(File.join(directory, 'sentinel'))
    refute_predicate other, :alive?
  ensure
    other&.stop
  end

  def test_failed_aof_bootstrap_keeps_clients_fenced_and_reaps_the_replacement_store
    checkpoint = @server.snapshot
    endpoint = URI.parse(@server.url).port
    @server.define_singleton_method(:bootstrap_restored_aof) { raise IOError, 'synthetic bootstrap refusal' }

    assert_raises(IOError) { @server.restore_snapshot(checkpoint) }
    refute_predicate @server, :alive?
    refute @server.proxy_stats.fetch(:reactor_alive)
    assert_raises(Errno::ECONNREFUSED) { TCPSocket.new('127.0.0.1', endpoint) }
  end

  def test_proxy_stop_error_cannot_keep_the_owned_store_alive
    proxy = @server.instance_variable_get(:@proxy)
    proxy.stop
    fault = Object.new
    fault.define_singleton_method(:stop) { raise IOError, 'synthetic proxy failure' }
    @server.instance_variable_set(:@proxy, fault)
    pid = @server.pid

    assert_raises(IOError) { @server.stop }
    refute_predicate @server, :alive?
    assert_raises(Errno::ECHILD) { Process.waitpid(pid, Process::WNOHANG) }
  ensure
    @server.instance_variable_set(:@proxy, proxy) if proxy
  end

  def test_entry_budget_cannot_silently_truncate_ownership_evidence
    enqueue('over-inventory-budget')

    assert_raises(WurkSoak::StoreInventory::InvalidInventory) do
      WurkSoak::StoreInventory.new(direct, limit: 0).call
    end
  end

  private

  def direct
    client = @server.client
    @clients << client
    client
  end

  def proxied
    client = RedisClient.config(url: @server.url, timeout: 1).new_client
    @clients << client
    client
  end

  def enqueue(label, klass: 'WurkSoak::PlainJob')
    jid = SecureRandom.hex(12)
    direct.call('LPUSH', 'queue:soak', payload(jid, label, klass: klass))
    jid
  end

  def payload(jid, label, klass: 'WurkSoak::PlainJob')
    JSON.generate('class' => klass, 'jid' => jid, 'queue' => 'soak', 'args' => [label])
  end

  def stored_jids
    direct.call('LRANGE', 'queue:soak', 0, -1).map { |raw| JSON.parse(raw).fetch('jid') }
  end
end
