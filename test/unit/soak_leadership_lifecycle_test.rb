# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../bench/soak/leadership/worker'
require_relative '../../bench/soak/leadership/store'
require_relative '../../bench/soak/leadership/run_evidence'
require 'tmpdir'

class SoakLeadershipLifecycleTest < Wurk::Test::UnitCase
  def test_child_exit_before_registration_does_not_raise_in_supervisor
    supervisor = Class.new do
      prepend WurkSoak::Leadership::Parent

      def spawn_child(_slot, _index)
        pid = Process.fork { Process.exit!(0) }
        Process.wait(pid)
        pid
      end
    end.new

    writer = Class.new { include WurkSoak::Leadership::RunEvidence }.new
    writer.send(:with_leadership_environment) do
      Dir.mktmpdir('early-leadership-exit') do |dir|
        ENV['SOAK_LEADERSHIP'] = File.join(dir, 'events.jsonl')
        pid = supervisor.send(:spawn_child, nil, 0)
        event = WurkSoak::Leadership::Evidence.read.fetch(0)

        assert_equal 'actor_registered', event['kind']
        assert_equal pid, event.dig('actor', 'pid')
      end
    end
  end

  def test_store_epoch_is_unknown_until_the_ready_receipt_is_written
    store = Class.new do
      prepend WurkSoak::Leadership::Store

      def start = :started

      def url
        (@observed ||= []) << WurkSoak::Leadership::Evidence.store_state.fetch('state')
        'redis://127.0.0.1:1234/1'
      end

      attr_reader :observed
    end.new
    store.define_singleton_method(:safe_leadership_identity) { 'known' }

    writer = Class.new { include WurkSoak::Leadership::RunEvidence }.new
    writer.send(:with_leadership_environment) do
      Dir.mktmpdir('store-epoch-order') do |dir|
        ENV['SOAK_LEADERSHIP'] = File.join(dir, 'events.jsonl')
        ENV['SOAK_LEADERSHIP_EPOCH'] = File.join(dir, 'epoch.json')

        assert_equal :started, store.start
        assert_equal %w[unknown unknown], store.observed
        assert_equal 'epoch_ready', WurkSoak::Leadership::Evidence.read.last['kind']
        assert_equal 'ready', WurkSoak::Leadership::Evidence.store_state.fetch('state')
      end
    end
  end

  def test_each_run_has_a_fresh_writer_and_restores_its_environment
    runner = Class.new do
      include WurkSoak::Leadership::RunEvidence

      def write_trace(dir)
        @out = dir
        @opts = { leadership_proof: true }
        with_leadership_environment do
          prepare_leadership_evidence
          WurkSoak::Leadership::Evidence.checkpoint
          WurkSoak::Leadership::Evidence.read
        end
      end
    end.new

    original = ENV.slice('SOAK_LEADERSHIP', 'SOAK_LEADERSHIP_EPOCH')
    ENV.update('SOAK_LEADERSHIP' => 'caller-trace', 'SOAK_LEADERSHIP_EPOCH' => 'caller-epoch')
    Dir.mktmpdir('repeated-leadership') do |dir|
      2.times do |index|
        path = File.join(dir, index.to_s)
        Dir.mkdir(path)
        events = runner.write_trace(path)

        assert_equal([1], events.map { |event| event['seq'] })
        assert_equal %w[caller-trace caller-epoch], ENV.values_at('SOAK_LEADERSHIP', 'SOAK_LEADERSHIP_EPOCH')
      end
    end
  ensure
    %w[SOAK_LEADERSHIP SOAK_LEADERSHIP_EPOCH].each { |key| ENV[key] = original[key] }
  end
end
