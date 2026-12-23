# frozen_string_literal: true

module Wurk
  module Test
    # Seconds a test file takes on a quiet box, for the files slow enough to unbalance the
    # shares that TestShards deals to the CI runners. (The workers of one run need no deal:
    # an idle one takes the next class.) They only rank the files, so they may drift; a run with CI or
    # WURK_TEST_TIMINGS set ends by printing its slowest files, to refresh this from.
    module SuiteWeights
      ROOT = File.expand_path('../..', __dir__)
      # What a file missing from SECONDS costs, on average.
      DEFAULT = 1
      SECONDS = {
        'test/integration/swarm_rails_preload_order_test.rb' => 60,
        'test/integration/global_concurrency_test.rb' => 45,
        'test/unit/sidekiq_require_shims_test.rb' => 30,
        'test/integration/swarm_liveness_test.rb' => 25,
        'test/integration/swarm_supervision_test.rb' => 24,
        'test/unit/ecosystem_redis_guard_test.rb' => 20,
        'test/unit/conformance_test.rb' => 20,
        'test/unit/sentry_install_test.rb' => 20,
        'test/integration/swarm_cli_test.rb' => 18,
        'test/unit/demo_soak_test.rb' => 16,
        'test/unit/lazy_loader_test.rb' => 15,
        'test/integration/swarm_boot_test.rb' => 19,
        'test/integration/swarm_crash_loop_test.rb' => 19,
        'test/integration/graceful_shutdown_test.rb' => 14,
        'test/integration/timeout_hang_test.rb' => 11,
        'test/integration/swarm_fork_hygiene_test.rb' => 10,
        'test/integration/liveness_probe_test.rb' => 12,
        'test/integration/reaper_kill9_test.rb' => 11,
        'test/integration/batch_retry_roundtrip_test.rb' => 9,
        'test/unit/launcher_test.rb' => 8,
        'test/integration/periodic_leader_test.rb' => 8,
        'test/integration/redis_outage_recovery_test.rb' => 7,
        'test/integration/rolling_restart_test.rb' => 7,
        'test/unit/anchor_repin_test.rb' => 7,
        'test/unit/ai_config_test.rb' => 7,
        'test/integration/interrupt_handler_autoregister_test.rb' => 5,
        'test/unit/fetcher_reaper_test.rb' => 5
      }.freeze

      def self.of(file) = SECONDS.fetch(file, DEFAULT)

      # The file a test class is written in, relative to the repo; nil for a class without a name.
      def self.file_of(class_name)
        location = class_name && Object.const_source_location(class_name)
        location&.first&.delete_prefix("#{ROOT}/")
      end
    end
  end
end
