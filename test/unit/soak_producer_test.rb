# frozen_string_literal: true

require_relative '../test_helper'
require 'tmpdir'
require 'open3'
require 'rbconfig'

class SoakProducerTest < Wurk::Test::UnitCase
  def test_first_enqueue_error_does_not_attempt_a_duplicate
    calls, events = produce(:error, :accept)

    assert_equal 1, calls.size
    assert_equal [['push_err', calls.first.fetch('jid')]], events
  end

  def test_duplicate_enqueue_error_is_not_counted_as_a_lock_refusal
    calls, events = produce(:accept, :error)

    assert_equal 2, calls.size
    assert_match(/\A[0-9a-f]{24}\z/, calls.last['jid'])
    assert_equal [['push', calls.first.fetch('jid')], ['push_err', calls.last.fetch('jid')]], events
  end

  def test_accepted_duplicate_is_still_reported
    calls, events = produce(:accept, :accept)
    first, second = calls.map { |payload| payload['jid'] }

    assert_match(/\A[0-9a-f]{24}\z/, second)

    assert_equal [['push', first], ['push', second], ['uniq_leak', second]], events
  end

  private

  def produce(*outcomes)
    program = <<~'RUBY'
      outcomes = JSON.parse(ARGV.fetch(0))
      calls = []
      Wurk::Client.define_singleton_method(:push) do |payload|
        calls << payload
        raise RedisClient::CannotConnectError, 'synthetic enqueue failure' if outcomes.shift == 'error'

        payload['jid'] || 'accepted'
      end
      fixed_now = Time.now
      Time.define_singleton_method(:now) { fixed_now }
      WurkSoak::Producer.new(rate: 1).push_native_until
      events = File.readlines(ENV.fetch('SOAK_LEDGER')).map { |line| line.split("\t").values_at(0, 3) }
      puts JSON.generate([calls, events])
    RUBY
    Dir.mktmpdir('soak-producer') do |dir|
      app = File.expand_path('../../bench/soak/app', __dir__)
      producer = File.expand_path('../../bench/soak/producer', __dir__)
      output, error, status = Open3.capture3(
        { 'SOAK_LEDGER' => File.join(dir, 'ledger.tsv'), 'COVERAGE' => nil,
          'SOAK_LEADERSHIP' => nil, 'SOAK_LEADERSHIP_EPOCH' => nil },
        RbConfig.ruby, '-rbundler/setup', '-Ilib', '-r', app, '-r', producer, '-rjson',
        '-e', program, JSON.generate(outcomes)
      )

      assert_predicate status, :success?, error
      JSON.parse(output)
    end
  end
end
