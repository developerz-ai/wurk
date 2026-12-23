# frozen_string_literal: true

module Wurk
  class Leader
    # One line each time the lock moves, none while it does not: every periodic
    # job, rollup and queue check hangs off it, and a renewal every few seconds in
    # every process would bury that.
    module TransitionLog
      private

      def log_gained
        logger.info { "[leader] #{@owner} is the cluster leader now (token #{@token})" }
      end

      def log_released
        logger.info { "[leader] #{@owner} released the leader lock" } if @held
      end

      # Losing it is not part of a deploy: the lease ran out under a stalled process, and for that
      # long two processes may each have thought they led.
      def log_lost
        holder = redis_call(idempotent: true) { |c| c.call('GET', @key) }
        logger.warn { "[leader] #{@owner} lost the leader lock to #{holder || 'nobody'}: its lease was not renewed" }
      end

      def log_unconfirmed(error)
        return unless @held

        logger.warn { "[leader] #{@owner} stepped down: it could not confirm its lease (#{error.class})" }
      end

      def report(error)
        @config.handle_exception(error, context: THREAD_NAME) if @config.respond_to?(:handle_exception)
      end

      def logger = @config.respond_to?(:logger) ? @config.logger : Wurk.logger
    end
  end
end
