# frozen_string_literal: true

module Wurk
  module Test
    # Seconds a test file takes on a CI runner, for the files slow enough to unbalance the
    # shares that TestShards deals to those runners. (The workers of one run need no deal:
    # an idle one takes the next class.) They only rank the files, so they may drift; a run with CI or
    # WURK_TEST_TIMINGS set ends by printing its slowest files, to refresh this from.
    module SuiteWeights
      ROOT = File.expand_path('../..', __dir__)
      # What a file missing from SECONDS costs, on average.
      DEFAULT = 1
      SECONDS = {
        'test/integration/global_concurrency_replacement_test.rb' => 97,
        'test/integration/global_concurrency_test.rb' => 62,
        'test/integration/swarm_rails_preload_order_test.rb' => 47,
        'test/integration/runner_app_kinds_test.rb' => 33,
        'test/integration/swarm_liveness_test.rb' => 33,
        'test/integration/hard_shutdown_unwind_test.rb' => 31,
        'test/unit/processor_test.rb' => 28,
        'test/unit/limiter_deferred_register_test.rb' => 23,
        'test/integration/swarm_supervision_test.rb' => 21,
        'test/integration/swarm_boot_test.rb' => 19,
        'test/integration/swarm_crash_loop_test.rb' => 19,
        'test/integration/rails_executor_boot_modes_test.rb' => 18,
        'test/integration/swarm_fork_hygiene_test.rb' => 18,
        'test/integration/batch_callback_planner_test.rb' => 17,
        'test/integration/swarm_cli_test.rb' => 16,
        'test/unit/launcher_test.rb' => 16,
        'test/integration/graceful_shutdown_test.rb' => 15,
        'test/integration/swarm_restart_counters_test.rb' => 15,
        'test/unit/demo_soak_test.rb' => 14,
        'test/integration/liveness_probe_test.rb' => 13,
        'test/unit/client_claim_release_test.rb' => 13,
        'test/engine/rails_reloader_boot_test.rb' => 12,
        'test/integration/launcher_hung_redis_test.rb' => 12,
        'test/unit/release_workflow_test.rb' => 12,
        'test/integration/rails_config_runners_test.rb' => 11,
        'test/integration/timeout_hang_test.rb' => 11,
        'test/integration/batch_retry_roundtrip_test.rb' => 10,
        'test/integration/rails_worker_log_pipe_test.rb' => 10,
        'test/integration/reaper_kill9_test.rb' => 10,
        'test/unit/ai_config_test.rb' => 10,
        'test/unit/ecosystem_redis_guard_test.rb' => 10,
        'test/unit/sidekiq_require_shims_test.rb' => 10,
        'test/integration/periodic_leader_test.rb' => 9,
        'test/integration/preflight_test.rb' => 8,
        'test/integration/rolling_restart_test.rb' => 8,
        'test/unit/deploy_demo_workflow_test.rb' => 8,
        'test/unit/lazy_loader_test.rb' => 8,
        'test/unit/manager_test.rb' => 8,
        'test/unit/yard_public_api_test.rb' => 8,
        'test/integration/boot_check_cli_test.rb' => 7,
        'test/integration/redis_outage_recovery_test.rb' => 7,
        'test/unit/leader_log_test.rb' => 7,
        'test/unit/scheduled_poller_test.rb' => 7,
        'test/integration/batch_callback_recovery_test.rb' => 6,
        'test/integration/cli_drain_signals_test.rb' => 6,
        'test/integration/worker_test_mode_guard_test.rb' => 6,
        'test/unit/cron_schedule_test.rb' => 6,
        'test/unit/fetcher_reaper_test.rb' => 6,
        'test/integration/telemetry_fork_test.rb' => 5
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
