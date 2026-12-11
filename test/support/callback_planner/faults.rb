# frozen_string_literal: true

if ENV['FAIL_CALLBACK_PUBLISH'] == '1'
  Wurk::Batch::CallbackRecovery::Planner.prepend(Module.new do
    def publish(*)
      raise RedisClient::OutOfMemoryError, 'OOM controlled publication refusal after retention'
    end
  end)
end
if ENV['UNKNOWN_PREPARED_RESULT'] == '1'
  Wurk::Lua::Loader.singleton_class.prepend(Module.new do
    def eval_cached(conn, name, keys:, argv:)
      if name == :callback_plan_prepare
        marker = '-- callback-prepared-retained:'
        script = Wurk::Lua::SCRIPTS.fetch(name).sub(marker,
                                                    "error('injected missing prepared acknowledgement')\n#{marker}")
        return conn.call('EVAL', script, keys.size, *keys, *argv)
      end
      super
    end
  end)
end
if ENV['UNKNOWN_ROOT_RESULT'] == '1'
  Wurk::Lua::Loader.singleton_class.prepend(Module.new do
    def eval_cached(conn, name, keys:, argv:)
      if name == :callback_root_publish
        marker = '-- root-callback-enqueued:'
        script = Wurk::Lua::SCRIPTS.fetch(name).sub(marker,
                                                    "error('injected missing root enqueue acknowledgement')\n#{marker}")
        return conn.call('EVAL', script, keys.size, *keys, *argv)
      end
      super
    end
  end)
end
if ENV['PAUSE_PLAN_FINISH'] == '1'
  Wurk::Lua::Loader.singleton_class.prepend(Module.new do
    def eval_cached(conn, name, keys:, argv:)
      if name == :callback_plan_finish && !@proof_finish_paused
        @proof_finish_paused = true
        $stdout.puts('FINISH_READY')
        $stdout.flush
        raise 'missing controlled finish release' unless $stdin.gets == "CONTINUE\n"
      end
      super
    end
  end)
end
if ENV['PAUSE_PLAN_PROPAGATE'] == '1'
  Wurk::Lua::Loader.singleton_class.prepend(Module.new do
    def eval_cached(conn, name, keys:, argv:)
      if name == :batch_kid_done && !@proof_propagation_paused
        @proof_propagation_paused = true
        $stdout.puts('PROPAGATE_READY')
        $stdout.flush
        raise 'missing controlled propagation release' unless $stdin.gets == "CONTINUE\n"
      end
      super
    end
  end)
end
