# frozen_string_literal: true

require_relative '../support/terminal_discovery_case'
require 'open3'
require 'rbconfig'
require 'io/wait'

class TerminalDiscoveryProcessTest < TerminalDiscoveryCase
  def test_new_process_discovers_accepted_intent_then_reaped_delivery_skips_its_body
    receipt = enqueue
    accepted_owner_exits

    assert_equal(1, @pool.with { |connection| connection.call('ZCARD', @due) })
    assert_equal 1, scan_in_replacement.fetch('completed')
    assert_equal 0, scan_in_replacement.fetch('selected')
    assert_equal 1, Wurk::Fetcher::Reaper.new(@config, grace: 0).reclaim!
    @processor.process_one
    @capsule.fetcher.flush_pending_acks

    assert_equal '1', value(@body)
    assert_equal 0, length(Wurk::Keys.queue(@queue))
    assert_equal([receipt.jid], @pool.with { |connection| connection.call('SMEMBERS', "#{receipt.batch_key}-died") })
  end

  def test_reaped_copy_is_suppressed_even_before_discovery_projects_the_death
    receipt = enqueue
    accepted_owner_exits

    assert_equal 1, Wurk::Fetcher::Reaper.new(@config, grace: 0).reclaim!
    @processor.process_one
    @capsule.fetcher.flush_pending_acks

    assert_equal '1', value(@body)
    assert_equal(1, @pool.with { |connection| connection.call('SISMEMBER', "#{receipt.batch_key}-jids", receipt.jid) })
    assert_equal(1, @pool.with { |connection| connection.call('ZCARD', @due) })
    assert_equal 1, scan_in_replacement.fetch('completed')
    assert_equal(%w[1 0], @pool.with do |connection|
      connection.call('HMGET', receipt.batch_key, 'death', 'failures')
    end)
  end

  def test_process_loss_before_journal_acceptance_still_permits_body_replay
    enqueue(refusal: @due)
    Open3.popen3({ 'COVERAGE' => nil }, *command('refused')) do |input, output, _errors, waiter|
      assert output.wait_readable(10), 'owner did not reach the registration hold'
      evidence = JSON.parse(output.readline)

      assert evidence.fetch('held')
      assert_equal [0, 0], evidence.fetch('reconcile')
      assert_equal 1, length(evidence.fetch('private_queue'))
      assert_equal '1', value(@body)
      assert_equal('string', @pool.with { |connection| connection.call('TYPE', @due) })
      Process.kill('KILL', waiter.pid)

      assert waiter.join(5), 'owned refused owner did not exit'
      assert_predicate waiter.value, :signaled?
      assert_equal Signal.list.fetch('KILL'), waiter.value.termsig
      input.close
    ensure
      Process.kill('KILL', waiter.pid) if waiter.alive?
      waiter.join(5)
    end
    @pool.with { |connection| connection.call('DEL', @due) }

    assert_equal 1, Wurk::Fetcher::Reaper.new(@config, grace: 0).reclaim!
    @processor.process_one
    @capsule.fetcher.flush_pending_acks

    assert_equal '2', value(@body), 'a journal cannot discover an intent it never accepted'
    assert_equal 1, scan_in_replacement.fetch('completed')
  end

  private

  def command(mode)
    [RbConfig.ruby, '-rbundler/setup', '-Ilib',
     File.expand_path('../support/terminal_discovery_process.rb', __dir__),
     Wurk::Test.redis_url, @queue, @due, mode]
  end

  def accepted_owner_exits
    _output, errors, status = Open3.capture3({ 'COVERAGE' => nil }, *command('accepted'))

    assert_equal 42, status.exitstatus, errors
    assert_equal '1', value(@body)
  end

  def scan_in_replacement
    output, errors, status = Open3.capture3({ 'COVERAGE' => nil }, *command('scan'))

    assert_predicate status, :success?, errors
    JSON.parse(output)
  end
end
