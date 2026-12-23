# frozen_string_literal: true

require_relative 'redact'

module Wurk
  # Wraps the per-job execution span. Logs "start"/"done"/"fail" at INFO,
  # pushes :elapsed into Wurk::Context so the logger formatter can pick it
  # up, and prepares the thread-local context hash (jid, class, plus
  # config[:logged_job_attributes]).
  #
  # Two entry points, called from Processor#dispatch in this order:
  #   1. prepare(job_hash) { ... }  → sets thread-local context, applies
  #      per-job log_level, yields to the rest of dispatch.
  #   2. call(item, queue) { ... }  → wraps the actual perform with the
  #      start/done/fail log line trio and the elapsed-seconds measurement.
  #
  # Skipping default logging is controlled by config[:skip_default_job_logging];
  # the prepare step still runs so context/log_level still apply.
  #
  # Spec: docs/target/sidekiq-free.md §18.
  class JobLogger
    # Whether a run that ended in `error` is logged and counted as failed. A
    # JobRetry::Skip is not: whoever raised it has settled the job, as the
    # interrupt handler does by putting it back on its queue (Sidekiq 8.1.8,
    # #7103). Two still are: one settled by a move to the dead set, and an
    # over-limit job, of which Enterprise's documentation does not say.
    def self.failure?(error)
      return true unless error.is_a?(Wurk::JobRetry::Skip)

      error.is_a?(Wurk::JobRetry::Dead) || error.is_a?(Wurk::Limiter::Rescheduled)
    end

    def initialize(config)
      @config = config
      @logger = @config.logger
      # Read once: `config[]` is a Hash lookup through a delegating Capsule, and
      # #context_hash runs it per job only to walk a list that cannot change
      # after boot (Configuration freezes at launch).
      @logged_attributes = Array(@config[:logged_job_attributes]).map { |attr| [attr, attr.to_sym] }.freeze
      # A host logger need not be a ::Logger >= 1.6 (SemanticLogger, a
      # broadcast wrapper): without #with_level a per-job `log_level` is
      # ignored rather than failing the job it was meant to annotate.
      @with_level = @logger.respond_to?(:with_level)
      @skip = @config[:skip_default_job_logging] ? true : false
      # Only consulted when `args` is a logged attribute — the one place this
      # logger prints arguments. See Wurk::Redact.
      @redact = @logged_attributes.any? { |attr, _| attr == 'args' } ? @config[:redact_args] : nil
    end

    def call(_item, _queue)
      start = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
      @logger.info { 'start' } unless @skip

      yield

      Wurk::Context.add(:elapsed, elapsed(start))
      @logger.info { 'done' } unless @skip
    rescue Exception => e # rubocop:disable Lint/RescueException
      Wurk::Context.add(:elapsed, elapsed(start))
      @logger.info { 'fail' } if !@skip && JobLogger.failure?(e)
      raise
    end

    # Sets thread-local context for the duration of `block`, optionally
    # under a per-job log level. ActiveJob-wrapped jobs expose the real
    # class via the "wrapped" key — log that, not the wrapper.
    def prepare(job_hash, &block)
      h = context_hash(job_hash)

      level = job_hash['log_level']
      Wurk::Context.with(h) do
        if level && @with_level
          @logger.with_level(level, &block)
        else
          yield
        end
      end
    end

    private

    # Seconds, as upstream logs it (`elapsed=0.007`): log scrapers and
    # dashboards built on Sidekiq's line read the field that way.
    def elapsed(start)
      (::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - start).round(3)
    end

    # The attribute list is a host setting (defaults to %w[bid tags]), so the
    # walk cannot be short-circuited on the default keys: a host that adds
    # `tenant_id` logs jobs that carry neither `bid` nor `tags`.
    def context_hash(job_hash)
      h = {
        jid: job_hash['jid'],
        class: job_hash['wrapped'] || job_hash['class']
      }

      @logged_attributes.each do |attr, sym|
        h[sym] = job_hash[attr] if job_hash.key?(attr)
      end
      h[:args] = Redact.args(job_hash, @redact) if @redact && job_hash.key?('args')
      h
    end
  end
end
