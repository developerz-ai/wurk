# frozen_string_literal: true

module Wurk
  class CLI
    # The YAML file named by `-C`, or found under config/: rendered through ERB,
    # parsed, the environment's section merged over the top level. A mistake in it
    # stops the boot with the file and the key, not with a trace into this gem.
    class ConfigFile
      # What Wurk reads from its options beyond Configuration::DEFAULTS. Only used
      # to spot a misspelling: gems keep their own settings in this file, so a key
      # that is merely unknown is never remarked on.
      KEYS = (Configuration::DEFAULTS.keys + %i[
        batch_size client_in_server cron_grace cron_tick_interval fetch_class fetch_poll_interval fetch_setup
        health_check_options history_collector history_interval history_stream_cap identity job_logger
        leader_follower_interval leader_initial_wait leader_renew_interval leader_ttl metrics_rollup_interval
        profile_store_url profile_view_url queues capsules redact_args scheduled_enq
        scheduler_initial_wait skip_default_job_logging strict super_fetch_reaper_interval swarm_heartbeat_timeout tag
        verbose web_pool_size
      ]).uniq.freeze
      CAPSULE_KEYS = %i[concurrency queues].freeze
      MAX_EDITS = 2

      # `overridden` names the options a flag already set: the file's value for
      # one of them is dropped unread, so a flag still gets a boot past it.
      def initialize(path, environment, logger, overridden: [])
        @path = path
        @environment = environment
        @logger = logger
        @overridden = overridden
      end

      def options
        opts = symbolize_keys_deep!(read)
        overlay = opts.delete(@environment.to_sym) if @environment
        opts.merge!(overlay) if overlay.is_a?(Hash)
        opts.delete(:strict) # Sidekiq parity — strict_fetch removed in 8.x
        opts = opts.except(*@overridden)
        warn_on_near_misses(opts)
        check(opts)
        # A quoted number boots, then broke the shutdown it bounds: Launcher#stop adds it to a clock.
        opts[:timeout] = opts[:timeout].to_i if opts[:timeout].is_a?(String)
        opts
      end

      private

      def read
        require 'erb'
        require 'yaml'

        parsed = ::YAML.safe_load(render, permitted_classes: [Symbol], aliases: true) || {}
        return parsed if parsed.is_a?(Hash)

        mistake!("expected `key: value` settings, got #{excerpt(parsed)}")
      rescue ::Psych::SyntaxError => e
        mistake!("invalid YAML: #{syntax_problem(e)}")
      rescue ::Psych::Exception => e
        mistake!(e.message)
      end

      def syntax_problem(error)
        "#{[error.problem, error.context].compact.join(' ')} at line #{error.line} column #{error.column}"
      end

      def render
        erb = ::ERB.new(::File.read(@path), trim_mode: '-')
        erb.filename = ::File.expand_path(@path)
        erb.result
      rescue ::KeyError => e
        # `ENV.fetch` with no default. Any other error may be a bug in code the
        # file calls, and keeps its trace.
        line = e.backtrace&.filter_map { |frame| frame[/\A#{Regexp.escape(erb.filename)}:(\d+)/, 1] }&.first
        raise StartupError, "#{[@path, line].compact.join(':')}: #{e.message}"
      end

      def symbolize_keys_deep!(hash)
        hash.keys.each do |k|
          sym = k.respond_to?(:to_sym) ? k.to_sym : k
          hash[sym] = hash.delete(k)
          symbolize_keys_deep!(hash[sym]) if hash[sym].is_a?(Hash)
        end
        hash
      end

      def check(opts)
        check_concurrency('concurrency', opts[:concurrency])
        check_timeout(opts[:timeout])
        check_capsules(opts[:capsules]) if opts[:capsules]
      end

      def check_timeout(value)
        return if value.nil? || (value.respond_to?(:to_i) && value.to_i.positive?)

        mistake!("timeout: #{value.inspect} is not a valid value")
      end

      def check_capsules(capsules)
        mistake!("capsules: expected a name for each capsule, got #{excerpt(capsules)}") unless capsules.is_a?(Hash)

        capsules.each do |name, settings|
          key = "capsules.#{name}"
          unless settings.is_a?(Hash)
            mistake!("#{key}: expected `queues:` and `concurrency:` under it, got #{excerpt(settings)}")
          end

          check_concurrency("#{key}.concurrency", settings[:concurrency])
        end
      end

      def check_concurrency(key, value)
        return if value.nil? || (value.is_a?(Integer) && value.positive?)

        mistake!("#{key}: #{value.inspect} is not a whole number above 0")
      end

      def warn_on_near_misses(opts)
        opts.each_key { |key| warn_on_near_miss(key, KEYS) }
        return unless opts[:capsules].is_a?(Hash)

        opts[:capsules].each do |name, settings|
          next unless settings.is_a?(Hash)

          settings.each_key { |key| warn_on_near_miss(key, CAPSULE_KEYS, "capsules.#{name}.") }
        end
      end

      def warn_on_near_miss(key, known, prefix = '')
        meant = near_miss(key, known)
        return unless meant

        @logger.warn { "#{@path}: `#{prefix}#{key}` is not a setting Wurk reads; did you mean `#{meant}`?" }
      end

      # The known key within two edits, fewer for a short one: `tls` is not a
      # misspelt `tag`.
      def near_miss(key, known)
        return if known.include?(key) || !key.is_a?(Symbol)

        require 'did_you_mean'
        name = key.to_s
        closest = known.min_by { |other| edits(name, other) }
        closest if edits(name, closest) <= [MAX_EDITS, name.size / 4].min
      end

      def edits(name, other) = ::DidYouMean::Levenshtein.distance(name, other.to_s)

      def excerpt(value) = value.inspect[0, 60]

      def mistake!(message)
        raise StartupError, "#{@path}: #{message}"
      end
    end
  end
end
