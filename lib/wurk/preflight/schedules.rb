# frozen_string_literal: true

module Wurk
  module Preflight
    # The schedules already in Redis that would not run as they do now: an entry
    # only sidekiq-cron's own parser reads, a loop in a timezone nothing knows, a
    # loop with none.
    class Schedules
      NAMED = 10
      LOOP_FIELDS = %w[klass schedule tz paused].freeze

      def initialize(reader:, report:, keyspace:)
        @reader = reader
        @report = report
        @keyspace = keyspace
      end

      def run
        loops = active_loops
        native = !::Gem.loaded_specs.key?('sidekiq-cron')
        @report.section('schedules', { 'loops' => loops.size,
                                       'sidekiq_cron_entries' => @keyspace.counts['cron_entries'],
                                       'sidekiq_cron_read_by' => native ? 'wurk' : 'the sidekiq-cron gem' })
        unknown_zones(loops)
        without_zone(loops)
        unsupported(enabled_entries) if native
      end

      private

      # `[lid, class, schedule, tz]` of every loop that is not paused. One that was
      # unregistered since the SMEMBERS has no fields left.
      def active_loops
        lids = @reader.call('SMEMBERS', Cron::PERIODIC_KEY)
        rows = @reader.pipeline(lids.map { |lid| ['HMGET', "#{Cron::LOOP_PREFIX}#{lid}", *LOOP_FIELDS] })
        lids.zip(rows).filter_map do |lid, (klass, schedule, tz, paused)|
          [lid, klass, schedule, tz] if klass && paused != '1'
        end
      end

      # `[name, cron]` of every entry that is not disabled.
      def enabled_entries
        rows = @reader.pipeline(@keyspace.cron_entries.map { |key| ['HMGET', key, 'name', 'cron', 'status'] })
        rows.filter_map { |name, cron, status| [name, cron] if cron && status != 'disabled' }
      end

      def unknown_zones(loops)
        load_rails_names
        bad = loops.reject { |*, tz| tz.to_s.empty? || Cron::Parser.find_zone(tz) }
        return if bad.empty?

        rows = bad.map { |lid, klass, *schedule| "#{klass} (lid=#{lid}, #{schedule.map(&:inspect).join(' in ')})" }
        @report.warning('periodic_timezone', "#{bad.size} periodic loop(s) name an unknown timezone and run on UTC: " \
                                             "#{listing(rows)}. Use an IANA or Rails timezone name.")
      end

      # Older releases stored Rails' own zone names, which a Rails worker knows and
      # this process does not until ActiveSupport is loaded.
      def load_rails_names
        require 'active_support'
        require 'active_support/values/time_zone'
      rescue ::LoadError
        nil
      end

      def without_zone(loops)
        plain = loops.count { |*, tz| tz.to_s.empty? }
        return if plain.zero?

        @report.info('periodic_utc', "#{plain} periodic loop(s) have no timezone. Wurk runs them on UTC; Sidekiq " \
                                     "Enterprise used the process's zone. If that was not UTC, set `mgr.tz`. See " \
                                     'docs/periodic-jobs.md.')
      end

      def unsupported(entries)
        require 'sidekiq/cron'
        bad = entries.filter_map { |name, cron| "#{name} #{cron.inspect}" unless readable?(cron) }
        return if bad.empty?

        @report.warning('cron_unsupported', "#{bad.size} sidekiq-cron entries have a schedule Wurk cannot read and " \
                                            "would not run: #{listing(bad)}. Rewrite them as a crontab, or keep the " \
                                            'sidekiq-cron gem in the bundle.')
      end

      def readable?(cron)
        Wurk::SidekiqCron::Schedule.new(cron) && true
      rescue ArgumentError
        false
      end

      def listing(rows)
        rest = rows.size - NAMED
        rows.first(NAMED).join(', ') + (rest.positive? ? " and #{rest} more" : '')
      end
    end
  end
end
