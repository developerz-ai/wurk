# frozen_string_literal: true

module WurkSoak
  module Leadership
    module RunEvidence
      LEADERSHIP_ENV = %w[SOAK_LEADERSHIP SOAK_LEADERSHIP_EPOCH].freeze

      private

      def with_leadership_environment
        previous = ENV.slice(*LEADERSHIP_ENV)
        LEADERSHIP_ENV.each { |key| ENV.delete(key) }
        Evidence.reset_writer
        yield
      ensure
        LEADERSHIP_ENV.each { |key| ENV.delete(key) }
        ENV.update(previous)
        Evidence.reset_writer
      end

      def prepare_leadership_evidence
        return unless @opts[:leadership_proof]

        ENV['SOAK_LEADERSHIP'] = File.join(@out, 'leadership.jsonl')
        ENV['SOAK_LEADERSHIP_EPOCH'] = File.join(@out, 'leadership-store.json')
        Evidence.role = 'coordinator'
        File.write(ENV.fetch('SOAK_LEADERSHIP'), '')
      end

      def leadership_verdict(stopped_at)
        return { status: 'not_requested' } unless @opts[:leadership_proof]

        @redis.leadership_verify
        Leadership::Evidence.checkpoint
        events = Leadership::Evidence.read
        events << { 'kind' => 'collector_error' } if Leadership::Evidence.failed?
        Leadership::Verdict.new(events: events, window: [@t0, stopped_at],
                                route: @redis.url, clock: Leadership::Evidence.clock).call
      end
    end
  end
end
