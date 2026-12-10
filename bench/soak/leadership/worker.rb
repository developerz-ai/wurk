# frozen_string_literal: true

require_relative 'evidence'
require 'English'

module WurkSoak
  module Leadership
    module Parent
      class << self
        attr_accessor :registration_gate
      end

      private

      def spawn_child(slot, index)
        return super unless Evidence.enabled?

        Evidence.role = 'supervisor'
        reader, writer = IO.pipe
        Parent.registration_gate = [reader, writer]
        pid = super
        reader.close
        actor = Evidence.lifetime(pid).merge('owner' => "#{Wurk::Component.hostname}:#{pid}:#{Wurk::Component::PROCESS_NONCE}",
                                             'route' => ENV.fetch('REDIS_URL'),
                                             'parent_birth' => Evidence.lifetime.fetch('birth'))
        @leadership_actors ||= {}
        @leadership_actors[pid] = actor
        Evidence.record('actor_registered', 'actor' => actor)
        writer.write('1')
        pid
      ensure
        if reader
          Parent.registration_gate = nil
          reader.close unless reader.closed?
          writer.close
        end
      end

      def on_child_exit(pid, status)
        if Evidence.enabled?
          actor = (@leadership_actors || {})[pid]
          known = status.is_a?(Process::Status) && status.pid == pid
          Evidence.record('actor_reaped', 'actor' => actor, 'known' => known, 'success' => known && status.success?)
        end
        super
      end
    end

    module Child
      def run
        if Evidence.enabled?
          reader, writer = Parent.registration_gate
          if reader
            writer.close
            registered = reader.read(1) == '1'
            reader.close
            Process.exit!(70) unless registered
          end
          Evidence.role = 'actor'
          actor = Evidence.lifetime.merge('owner' => Wurk::Component.identity, 'route' => ENV.fetch('REDIS_URL'),
                                          'parent_birth' => Evidence.lifetime(Process.ppid).fetch('birth'))
          Evidence.record('actor_hello', actor.except('pid', 'birth'))
        end
        super
      end
    end

    module LuaReceipt
      def eval_cached(connection, name, keys:, argv:)
        return super unless Evidence.actor? && keys == ['dear-leader'] &&
                            %i[leader_campaign release_if_owner].include?(name)

        before = Evidence.store_state
        life_before = Evidence.lifetime.fetch('birth')
        route = connection.is_a?(Wurk::RedisClientAdapter::CompatClient) ? connection.config.server_url : nil
        db = connection.is_a?(Wurk::RedisClientAdapter::CompatClient) ? connection.config.db : nil
        t0 = Evidence.monotonic
        result = nil
        completed = false
        begin
          result = super
          completed = true
        ensure
          t1 = Evidence.monotonic
          error = completed ? nil : $ERROR_INFO
          error_class = case error
                        when nil then nil
                        else error.class.name
                        end
          after = Evidence.store_state
          Evidence.record('cas', 'operation' => name.to_s, 'owner' => argv.first,
                                 'key' => keys.first, 'result' => result, 'error' => error_class,
                                 't0' => t0, 't1' => t1, 'route' => route, 'db' => db,
                                 'life_before' => life_before, 'life_after' => Evidence.lifetime.fetch('birth'),
                                 'epoch_before' => before['state'] == 'ready' ? before['epoch'] : nil,
                                 'epoch_after' => after['state'] == 'ready' ? after['epoch'] : nil)
        end
        result
      end
    end
  end
end
