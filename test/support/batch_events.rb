# frozen_string_literal: true

module Wurk
  module Test
    # Batches whose callbacks run for real and are recorded in this process,
    # together with the readers a batch test needs. Mix in beside InlineWorker.
    module BatchEvents
      EVENTS = [] # rubocop:disable Style/MutableConstant -- the log itself

      class Recorder
        def on_success(status, _options) = EVENTS << [:success, status.bid]
        def on_complete(status, _options) = EVENTS << [:complete, status.bid]
        def on_death(status, _options) = EVENTS << [:death, status.bid]
      end

      def setup
        super
        EVENTS.clear
      end

      def recorded_batch(queue, expires_in: nil, &)
        batch = Wurk::Batch.new
        batch.callback_queue = queue
        batch.expires_in(expires_in) if expires_in
        %i[success complete death].each { |event| batch.on(event, Recorder) }
        batch.jobs(&)
        batch
      end

      def events_of(batch) = EVENTS.filter_map { |event, bid| event if bid == batch.bid }

      # [total, pending, failures]
      def counters(batch) = redis('HMGET', "b-#{batch.bid}", 'total', 'pending', 'failures').map(&:to_i)

      def live(batch) = redis('SMEMBERS', "b-#{batch.bid}-jids")
      def batch_keys(bid) = Wurk::Batch.keys_for(bid).select { |key| redis('EXISTS', key) == 1 }
      def dead_batches = redis('ZRANGE', 'dead-batches', 0, -1)
    end
  end
end
