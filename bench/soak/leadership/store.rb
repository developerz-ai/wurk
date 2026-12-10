# frozen_string_literal: true

require_relative 'evidence'

module WurkSoak
  module Leadership
    module Store
      def start
        return super unless Evidence.enabled?

        Evidence.role = 'coordinator'
        Evidence.publish_store('state' => 'unknown')
        Evidence.record('epoch_transition')
        result = super
        identity = safe_leadership_identity
        @leadership_epoch = SecureRandom.hex(16)
        @leadership_identity = identity
        Evidence.record('epoch_ready', 'epoch' => @leadership_epoch, 'route' => url,
                                       'identity' => identity, 'backend' => self.class.name)
        Evidence.publish_store('state' => identity ? 'ready' : 'unknown', 'epoch' => @leadership_epoch, 'route' => url)
        result
      end

      def leadership_verify
        valid = !@leadership_identity.nil? && safe_leadership_identity == @leadership_identity
        Evidence.record('epoch_verified', 'epoch' => @leadership_epoch, 'valid' => valid)
        valid
      rescue RedisClient::Error, IOError, SystemCallError, ArgumentError
        Evidence.record('epoch_verified', 'epoch' => @leadership_epoch, 'valid' => false)
        false
      end

      private

      def kill(signal)
        begin
          if Evidence.enabled?
            Evidence.publish_store('state' => 'unknown')
            Evidence.record('epoch_transition', 'epoch' => @leadership_epoch)
            leadership_verify if @leadership_epoch
          end
        ensure
          result = super
        end
        result
      end

      def safe_leadership_identity
        leadership_identity
      rescue RedisClient::Error, IOError, SystemCallError, ArgumentError
        nil
      end

      def leadership_birth
        Evidence.lifetime(@pid).fetch('birth') || raise(ArgumentError, 'store lifetime unavailable')
      end

      def leadership_identity
        return leadership_process_identity if is_a?(DragonflyServer)

        connection = RedisClient.config(url: control_url, timeout: 0.5, reconnect_attempts: 0).new_client
        info = connection.call('INFO', 'server').lines.filter_map do |line|
          line.strip.split(':', 2) unless line.start_with?('#') || line.strip.empty?
        end.to_h
        run_id = info.fetch('run_id') { raise ArgumentError, 'store run_id is unavailable' }
        raise ArgumentError, 'empty store run_id' if run_id.empty?

        raise ArgumentError, 'store differs from owned process' unless info.fetch('process_id').to_i == @pid

        [@pid, leadership_birth, run_id]
      ensure
        connection&.close
      end
    end

    module Proxy
      private

      def begin_partition(seconds)
        t0 = Evidence.monotonic
        result = super
        Evidence.record('partition_applied', 't0' => t0, 't1' => Evidence.monotonic) if Evidence.enabled?
        result
      end

      def heal_if_due
        active = !@partition_until.nil?
        t0 = Evidence.monotonic
        result = super
        if active && @partition_until.nil? && Evidence.enabled?
          Evidence.record('partition_cleared', 't0' => t0, 't1' => Evidence.monotonic)
        end
        result
      end
    end
  end
end
