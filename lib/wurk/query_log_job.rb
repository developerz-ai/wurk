# frozen_string_literal: true

module Wurk
  # Lets Rails' query log tags name a native job. The `:job` tag reads
  # `ActiveSupport::ExecutionContext[:job]`, which only ActiveJob sets, so the SQL of
  # a native job reached the database with no class on it.
  #
  # A stand-in goes into the context rather than the job, because others read it too:
  #   * a tag of the app's own, written for ActiveJob (Rails' documentation gives
  #     `context[:job]&.job_id`), and a raise there fails the query and so the job;
  #   * every Rails.error subscriber, which may serialize it, and a job instance leads
  #     to its Processor and from there to the whole configuration.
  class QueryLogJob
    # The rest of ActiveJob's readers. A native job has no value for these.
    UNSET = %i[arguments scheduled_at priority executions exception_executions locale timezone enqueued_at
               enqueue_error].freeze
    private_constant :UNSET

    # Inside the executor, which clears the context as the job starts. An ActiveJob
    # sets its own value further in, so its wrapper gets none here.
    def self.around(job_class, job_hash, &)
      return yield if job_hash['wrapped'] || !tagging?

      ::ActiveSupport::ExecutionContext.set(job: new(job_class, job_hash), &)
    end

    # Asked per job: workers embedded from an initializer run before Rails turns the
    # tags on, in its after_initialize.
    def self.tagging?
      return false unless defined?(::ActiveRecord::QueryLogs)

      ::ActiveRecord.query_transformers.any? { |transformer| transformer == ::ActiveRecord::QueryLogs }
    end
    private_class_method :tagging?

    # `class` is the job's: the tag is `context[:job].class.name`.
    attr_reader :class, :job_id, :queue_name
    alias provider_job_id job_id
    UNSET.each { |reader| define_method(reader) { nil } }

    def initialize(job_class, job_hash)
      @class = job_class
      @job_id = job_hash['jid']
      @queue_name = job_hash['queue']
    end

    def as_json(*) = { 'class' => @class.name, 'job_id' => @job_id, 'queue_name' => @queue_name }
  end
end
