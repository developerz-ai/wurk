# frozen_string_literal: true

module WurkSoak
  module Leadership
    module RunEvidence
      private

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
