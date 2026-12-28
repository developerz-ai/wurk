# frozen_string_literal: true

require_relative '../engine_test_helper'
require 'open3'

# The `:job` query log tag on what a job sends to the database, through a real
# Processor. The tags are a boot-time setting, so the app that has them on runs in a
# subprocess, once for all the assertions about it.
class QueryLogJobTest < Wurk::Test::EngineCase
  self.use_transactional_tests = false

  LIB = ::File.expand_path('../../lib', __dir__)
  DUMMY = ::File.expand_path('../dummy/config/application', __dir__)

  # Runs `[class, wrapped?]` jobs one after another on a single thread and prints the
  # SQL each one sent.
  TAGGED_APP = <<~'RUBY'
    require ENV.fetch('DUMMY')
    Dummy::Application.config.active_record.query_log_tags_enabled = true
    Dummy::Application.config.active_record.query_log_tags = [:job, { job_id: ->(context) { context[:job]&.job_id } }]
    Dummy::Application.config.active_record.cache_query_log_tags = true
    Rails.application.initialize!

    def query(from) = ActiveRecord::Base.connection.execute("SELECT '#{from}'")

    class NativeJob
      include Wurk::Job
      def perform = query('perform')
    end

    class RailsJob < ActiveJob::Base
      def perform = query('perform')
    end

    class Middleware
      def call(*)
        query('middleware')
        yield
      ensure
        query('unwind')
      end
    end

    config = Wurk::Configuration.new
    config.logger = Logger.new(IO::NULL)
    capsule = Wurk::Capsule.new('t', config)
    capsule.queues = ['tags']
    capsule.fetcher = Wurk::Fetcher::Reliable.new(capsule)
    capsule.server_middleware.add(Middleware)

    ActiveSupport::Notifications.subscribe('sql.active_record') do |*, payload|
      puts "#{$running} #{payload[:sql]}" if payload[:sql].match?(/perform|middleware|unwind/)
    end

    native = { 'class' => 'NativeJob', 'args' => [] }
    rails = { 'class' => 'Sidekiq::ActiveJob::Wrapper', 'wrapped' => 'RailsJob', 'args' => [RailsJob.new.serialize] }
    processor = Wurk::Processor.new(capsule)
    Thread.new do
      { 'first' => native, 'active-job' => rails, 'last' => native }.each do |name, payload|
        $running = name
        job = Wurk.dump_json(payload.merge('jid' => "jid-#{name}", 'queue' => 'tags', 'retry' => false))
        capsule.redis_pool.with { |c| c.call('LPUSH', 'queue:tags', job) }
        processor.process_one
      end
    end.join
  RUBY

  def test_every_query_of_a_native_job_carries_its_class_and_id
    native = tagged_queries.select { |line| line.start_with?('first', 'last') }

    assert_equal 6, native.size, tagged_queries.join
    native.each do |line|
      assert_match(/job='NativeJob'/, line)
      assert_match(/job_id='jid-#{line.split.first}'/, line)
    end
  end

  # Before ActiveJob names itself the wrapper is running, which is nobody's job class.
  def test_an_active_job_keeps_the_name_rails_gives_it
    middleware, perform = tagged_queries.grep(/\Aactive-job/)

    refute_includes middleware, 'job='
    assert_includes perform, "job='RailsJob'"
  end

  class ContextJob
    include Wurk::Job

    class << self
      attr_accessor :seen
    end

    def perform = self.class.seen = ActiveSupport::ExecutionContext.to_h
  end

  def test_without_query_log_tags_the_context_is_left_alone
    run_job(ContextJob)

    refute_includes ContextJob.seen, :job
  end

  def test_the_job_is_out_of_the_context_when_no_executor_clears_it
    outside = :unset
    reloader = proc do |&job|
      job.call
      outside = ActiveSupport::ExecutionContext.to_h[:job]
    end

    with_query_logs { run_job(ContextJob, reloader: reloader) }

    assert_same ContextJob, ContextJob.seen[:job].class
    assert_nil outside
  end

  # A custom tag that raises fails the query it tags.
  def test_the_stand_in_answers_every_reader_active_job_has
    job = Wurk::QueryLogJob.new(ContextJob, 'jid' => 'j1', 'queue' => 'low')
    # Rails 7.1 has one of its own, `_scheduled_at_time`.
    readers = ActiveJob::Core.public_instance_methods(false).select do |name|
      name.match?(/\A[a-z]\w*\z/) && ActiveJob::Core.instance_method(name).arity.zero? && name != :serialize
    end

    assert_includes readers, :executions
    assert_empty(readers.reject { |name| job.respond_to?(name) })
    assert_equal %w[j1 j1 low], [job.job_id, job.provider_job_id, job.queue_name]
  end

  def test_the_stand_in_serializes_without_reaching_the_configuration
    job = Wurk::QueryLogJob.new(ContextJob, 'jid' => 'j1', 'queue' => 'low')

    assert_equal %({"class":"#{ContextJob.name}","job_id":"j1","queue_name":"low"}), ActiveSupport::JSON.encode(job)
  end

  private

  def tagged_queries
    @@tagged_queries ||= begin # rubocop:disable Style/ClassVars
      env = { 'DUMMY' => DUMMY, 'REDIS_URL' => Wurk::Test.redis_url, 'RAILS_ENV' => 'test', 'WURK_DISABLED' => '1',
              'COVERAGE' => nil }
      output, status = Open3.capture2e(env, 'timeout', '60', RbConfig.ruby, '-I', LIB, '-e', TAGGED_APP)

      assert_predicate status, :success?, "subprocess failed:\n#{output}"
      output.lines
    end
  end

  def with_query_logs
    ActiveRecord.query_transformers << ActiveRecord::QueryLogs
    yield
  ensure
    ActiveRecord.query_transformers.delete(ActiveRecord::QueryLogs)
  end

  def run_job(klass, reloader: Wurk::RailsReloader.new(Rails.application))
    config = Wurk::Configuration.new
    config.logger = ::Logger.new(IO::NULL)
    config[:reloader] = reloader
    capsule = Wurk::Capsule.new('t', config)
    capsule.queues = ['context']
    capsule.fetcher = Wurk::Fetcher::Reliable.new(capsule)
    payload = { 'class' => klass.name, 'args' => [], 'jid' => 'j1', 'queue' => 'context', 'retry' => false }
    capsule.redis_pool.with { |c| c.call('LPUSH', 'queue:context', Wurk.dump_json(payload)) }
    Thread.new { Wurk::Processor.new(capsule).process_one }.join
  end
end
