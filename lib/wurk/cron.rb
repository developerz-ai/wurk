# frozen_string_literal: true

require 'json'
require 'digest'
require 'time'
require_relative 'component'
require_relative 'client'
require_relative 'timer_loop'
require_relative 'cron/schedule_search'
require_relative 'cron/missed_ticks'

module Wurk
  # Sidekiq Enterprise periodic jobs. Pure leader-driven cron — only the
  # elected leader enqueues per tick; followers run nothing. No backfill
  # on restart. DST-aware via per-loop timezone. In-tree crontab parser
  # (no fugit dependency) supporting 5-field expressions plus the standard
  # `@hourly` / `@daily` / `@weekly` / `@monthly` / `@yearly` aliases.
  #
  # Spec: docs/target/sidekiq-ent.md §2.
  #
  # Layout:
  #   * `Cron::Parser` — crontab → wall-clock match + `next_fire_at`. Walks
  #     real time forward in the loop's TZ, skipping the months, days and hours
  #     that cannot match; DST gaps are skipped naturally because the wall-clock
  #     components advance past them.
  #   * `Cron::Loop` — one registered job. Identity = SHA1(schedule+klass+opts)
  #     so a re-registration of the same loop is idempotent.
  #   * `Cron::Manager` — registration DSL. `mgr.register(cron, klass, **opts)`
  #     with `tz=` mass-setter. Writes to Redis (`periodic` SET + `loops:{lid}`
  #     HASH) and prunes superseded loops for the classes it registers; the
  #     `config.periodic` one defers both until the server boots.
  #   * `Cron::LoopSet` — Enumerable view (`each`/`size`/`fetch(lid)`).
  #   * `Cron::ConfigTester` — boot-time validator. Verifies cron syntax and
  #     that every worker class constant resolves.
  #   * `Cron::Poller` — once-per-minute tick loop. Only the cluster leader
  #     (`Component#leader?` / `dear-leader`) enqueues; non-leaders return
  #     early without iterating loops.
  #
  # Wire-compat: `periodic`, `loops:{lid}`, `loop-history:{lid}` per
  # docs/target/sidekiq-ent.md §2.7. Periodic enqueue is gated by the single
  # cluster leader (§6, `Component#leader?`) rather than a separate
  # `cron-leader` lock — see the §2.7 divergence note.
  module Cron
    PERIODIC_KEY = 'periodic'
    LOOP_PREFIX = 'loops:'
    HISTORY_PREFIX = 'loop-history:'

    HISTORY_CAP = 25
    DEFAULT_TICK_SECONDS = 60
    MISSED_TICK_THRESHOLD = 90
    SKIPPED_COUNT_CAP = 1_000
    # `TZ` values that are UTC under another name.
    UTC_NAMES = %w[UTC UTC0 Etc/UTC Etc/UCT Etc/Universal Etc/Zulu UCT Universal Zulu GMT Etc/GMT].freeze

    # Handed to the error handlers when a due loop names a class this process
    # cannot load, so the occurrence was skipped.
    class UnknownWorkerClass < Wurk::Error; end

    # 5-field crontab + `@aliases`. No seconds field, no DOW name aliases
    # (sidekiq-ent §2.2 uses numeric DOW only).
    class Parser
      include ScheduleSearch

      FIELDS = [
        [0, 59],
        [0, 23],
        [1, 31],
        [1, 12],
        [0, 7]
      ].freeze
      FIELD_NAMES = %w[minute hour day-of-month month day-of-week].freeze
      DAY_OF_MONTH = 2
      DAY_OF_WEEK = 4
      # Decimal digits only. `Integer("09")` reads a leading zero as octal and
      # raises, `Integer("010")` is 8, and it takes `0x5` and `1_0` too.
      NUMBER = /\A\d+\z/

      ALIASES = {
        '@hourly' => '0 * * * *',
        '@daily' => '0 0 * * *',
        '@midnight' => '0 0 * * *',
        '@weekly' => '0 0 * * 0',
        '@monthly' => '0 0 1 * *',
        '@yearly' => '0 0 1 1 *',
        '@annually' => '0 0 1 1 *'
      }.freeze

      MAX_LOOKAHEAD_MINUTES = 366 * 24 * 60 * 4

      # What a fall-back repeats: an hour, half an hour on Lord Howe, two at Troll.
      FOLDS = [3600, 1800, 7200].freeze

      # Distinct schedules a process keeps parsed. A loop is rebuilt from its
      # hash on every tick, and a fleet has far fewer schedules than loops.
      CACHE_LIMIT = 1024

      attr_reader :expression, :fields

      @cache = {}
      @cache_mutex = ::Mutex.new

      # A shared, already-parsed Parser for `expression`. Raises ArgumentError
      # like `new` on a bad one, which is never cached. Parsers are not mutated
      # after construction, so sharing one across loops and threads is safe.
      def self.cached(expression)
        @cache_mutex.synchronize do
          @cache.fetch(expression) do
            @cache.clear if @cache.size >= CACHE_LIMIT
            @cache[expression] = new(expression)
          end
        end
      end

      def initialize(expression)
        parts = normalize_expression(expression)
        @expression = parts.join(' ')
        @fields = parts.each_with_index.map { |part, i| parse_field(part, i) }
        @dom_restricted = parts[DAY_OF_MONTH] != '*'
        @dow_restricted = parts[DAY_OF_WEEK] != '*'
      end

      # Smallest UTC epoch strictly greater than `from_epoch` whose wall-clock
      # components in `tz` match every field. Returns nil if no match within
      # ~4 years (a malformed loop like Feb 29 in a non-leap span).
      def next_fire_at(from_epoch, tz = nil)
        t = ((from_epoch.to_i / 60) + 1) * 60
        give_up_at = t + (MAX_LOOKAHEAD_MINUTES * 60)
        clock = wall_clock(t, tz)
        until match_components?(clock)
          t, clock = advance(t, clock, tz)
          return nil if t >= give_up_at
        end
        t
      end

      # Sidekiq Ent `Sidekiq::CronParser#next`: the next fire Time strictly
      # after `from` (default now), or nil if the schedule never matches within
      # the lookahead window. `tz` evaluates the schedule in a timezone (an
      # AS::TimeZone / TZInfo::Tz / IANA String); default is UTC. Thin wrapper
      # over `next_fire_at` so there's a single crontab parser.
      def next(from = ::Time.now, tz = nil)
        epoch = next_fire_at(from.to_i, tz)
        epoch && ::Time.at(epoch)
      end

      def match?(time, tz = nil)
        match_components?(wall_clock(time.to_i, tz))
      end

      # Local wall-clock [min, hour, day, mon, dow] for `epoch` in `tz`. Public
      # so the Loop/Poller can detect a DST fall-back fold — two distinct UTC
      # instants that share the same local minute — and avoid a double-fire.
      def local_components(epoch, tz = nil)
        wall_clock(epoch, tz)
      end

      # The second of two instants a fall-back gives the same clock reading: that
      # reading already happened, a fold ago.
      def repeated?(epoch, tz = nil)
        return false if tz.nil?

        clock = wall_clock(epoch, tz)
        FOLDS.any? { |fold| wall_clock(epoch - fold, tz) == clock }
      end

      # Whether any minute of the hour this clock reading is in can match.
      def open_hour?(components)
        @fields[1].include?(components[1]) && open_day?(components)
      end

      private

      def match_components?(components)
        @fields[0].include?(components[0]) && open_hour?(components)
      end

      def open_day?(components)
        @fields[3].include?(components[3]) && match_day?(components)
      end

      # Cron quirk (§2.6): if both dom and dow are restricted, OR them so
      # `0 0 13 * 5` matches "Friday the 13th". If only one is set, that
      # one must match. Both wild → always match the day half.
      def match_day?(components)
        dom_ok = match_month_day?(components)
        dow_ok = match_weekday?(components)
        return dom_ok || dow_ok if @dom_restricted && @dow_restricted
        return dom_ok if @dom_restricted
        return dow_ok if @dow_restricted

        true
      end

      def match_month_day?(components) = @fields[DAY_OF_MONTH].include?(components[2])
      def match_weekday?(components) = @fields[DAY_OF_WEEK].include?(components[4])

      def normalize_expression(expression)
        raise ArgumentError, 'cron expression must be a String' unless expression.is_a?(String)

        normalized = (ALIASES[expression.strip] || expression).strip
        parts = normalized.split(/\s+/)
        return parts if parts.size == 5

        raise ArgumentError, "cron expression must have 5 fields (got #{parts.size}): #{expression.inspect}"
      end

      def parse_field(part, index)
        min, max = FIELDS[index]
        values = part == '*' ? (min..max).to_a : part.split(',').flat_map { |c| parse_chunk(c, index) }
        Set.new(values.map { |v| index == DAY_OF_WEEK && v == 7 ? 0 : v })
      rescue ArgumentError => e
        raise ArgumentError, "bad #{FIELD_NAMES[index]} field #{part.inspect} in cron expression " \
                             "#{@expression.inspect}: #{e.message}"
      end

      def parse_chunk(chunk, index)
        min, max = FIELDS[index]
        if chunk.include?('/')
          parse_step(chunk, min, max)
        elsif chunk.include?('-')
          parse_range(chunk, min, max)
        else
          [parse_value(chunk, min, max)]
        end
      end

      def parse_step(chunk, min, max)
        base, step = chunk.split('/', 2)
        step_i = parse_number(step)
        raise ArgumentError, "cron step must be >= 1 (got #{step_i})" if step_i < 1

        base_values = step_base_values(base, min, max)
        start = base_values.first
        base_values.select { |v| ((v - start) % step_i).zero? }
      end

      # Vixie cron: a single-value step base means "start..max" (`5/15` in the
      # minute field = 5,20,35,50), not the single value alone — fugit and
      # Sidekiq Ent agree.
      def step_base_values(base, min, max)
        return (min..max).to_a if base == '*'
        return parse_range(base, min, max) if base.include?('-')

        (parse_value(base, min, max)..max).to_a
      end

      def parse_range(chunk, min, max)
        a, b = chunk.split('-', 2).map { |x| parse_value(x, min, max) }
        raise ArgumentError, "cron range start > end (#{a} > #{b})" if a > b

        (a..b).to_a
      end

      def parse_value(text, min, max)
        value = parse_number(text)
        return value if value.between?(min, max)

        raise ArgumentError, "cron value #{value} out of range #{min}..#{max}"
      end

      def parse_number(text)
        raise ArgumentError, "#{text.inspect} is not a number" unless NUMBER.match?(text)

        text.to_i
      end

      # epoch → [min, hour, dom, mon, dow] in `tz`. Accepts:
      #   * nil          → UTC
      #   * AS::TimeZone → responds to #at
      #   * TZInfo::Tz   → responds to #utc_to_local
      #   * String       → an IANA or Rails name, resolved via TZInfo (cached; UTC
      #                    fallback + warning). A Loop resolves its own first, so
      #                    that its warning can name it.
      def wall_clock(epoch, tz)
        t = case tz
            when nil then ::Time.at(epoch).utc
            else local_time(epoch, tz)
            end
        clock_reading(t)
      end

      def clock_reading(time) = [time.min, time.hour, time.day, time.mon, time.wday]

      def local_time(epoch, tz)
        return tz.at(epoch) if tz.respond_to?(:at) && !tz.is_a?(String)
        return tz.utc_to_local(::Time.at(epoch).utc) if tz.respond_to?(:utc_to_local)

        zone = self.class.resolve_zone(tz.to_s)
        zone ? zone.utc_to_local(::Time.at(epoch).utc) : ::Time.at(epoch).utc
      end

      # Zone name → TZInfo::Timezone, memoized process-wide. Never mutates
      # ENV['TZ']: ENV is process-global, so the old tzset(3) override leaked
      # the cron loop's zone into every other thread — processors running user
      # perform code observed the wrong timezone mid-evaluation (#210). It was
      # also unreliable: Ruby caches the process zone after first Time use, so
      # the flip wasn't honored consistently anyway.
      #
      # tzinfo is a soft dependency (always present under Rails via
      # activesupport). A missing gem or unknown name caches the reason instead of
      # a zone, and the schedule degrades to UTC instead of crashing the poller.
      @tz_cache = {}
      @tz_cache_mutex = ::Mutex.new
      @tz_warned = ::Set.new

      class << self
        # The zone, or nil after one warning per name.
        def resolve_zone(name)
          zone = find_zone(name)
          return zone if zone

          first = @tz_cache_mutex.synchronize { @tz_warned.add?(name) }
          Wurk.logger&.warn("[cron] #{zone_error(name)} — evaluating as UTC") if first
          nil
        end

        # The zone, or nil and nothing logged: #zone_error says why.
        def find_zone(name)
          found = lookup_zone(name)
          found unless found.is_a?(::String)
        end

        def zone_error(name)
          found = lookup_zone(name)
          found if found.is_a?(::String)
        end

        private

        def lookup_zone(name)
          @tz_cache[name] || @tz_cache_mutex.synchronize { @tz_cache[name] ||= load_zone(name) }
        end

        # A String says why there is no zone.
        def load_zone(name)
          require 'tzinfo' unless defined?(::TZInfo)
          rails_zone(name) || ::TZInfo::Timezone.get(name)
        rescue ::LoadError
          "timezone #{name.inspect} needs the tzinfo gem (add `gem \"tzinfo\"`)"
        rescue ::StandardError => e
          "unknown timezone #{name.inspect} (#{e.class}: #{e.message})"
        end

        # One of Rails' own names ("Eastern Time (US & Canada)"). A name both have
        # ("UTC", which Rails maps to "Etc/UTC") is left to tzinfo.
        def rails_zone(name)
          return unless defined?(::ActiveSupport::TimeZone) && !::TZInfo::Timezone.all_identifiers.include?(name)

          iana = ::ActiveSupport::TimeZone::MAPPING[name]
          ::TZInfo::Timezone.get(iana) if iana
        end
      end
    end

    # One registered loop. Carries identity, schedule, options, and the
    # cached parser. Immutable after `register!` — re-registering the same
    # (schedule, klass, options) triple no-ops.
    class Loop
      attr_reader :lid, :schedule, :klass, :options, :tz

      # `paused:` is the loop HASH's `paused` field when read back from Redis —
      # the runtime owns it (Web UI pause/unpause, ent §2.4). A code-declared
      # `paused:` option only seeds that field at first registration, so it
      # must not keep the loop paused once the field says otherwise.
      def initialize(schedule:, klass:, options: {}, tz: nil, lid: nil, paused: nil)
        raise ArgumentError, 'klass must be a String' unless klass.is_a?(String) && !klass.empty?

        @schedule = schedule
        @klass = klass
        @options = stringify_options(options)
        @tz = tz
        @parser = Parser.cached(schedule)
        @lid = lid || Cron.lid(schedule, klass, @options)
        @paused = paused.nil? ? [true, '1', 1].include?(@options['paused']) : paused
        @fire_marks = nil
        @zone = tz.is_a?(::String) ? Parser.find_zone(tz) : tz
      end

      # Why this loop runs on UTC although it names a zone; nil when it does not.
      def zone_error
        Parser.zone_error(@tz) if @tz.is_a?(::String)
      end

      # The raw `lf` / `nf` strings of the hash this loop was read from, so a
      # tick decides on the read it already made; nil for a loop built in code.
      attr_accessor :fire_marks

      def parser
        @parser ||= Parser.cached(@schedule)
      end

      def paused?
        @paused
      end

      # The queue a tick lands in: the loop's own `queue:`, else the worker's
      # `sidekiq_options` queue, as `perform_async` would pick (ent §2.2).
      def queue
        @options['queue'] || worker_option('queue') || 'default'
      end

      # `args:` is the static argument list splatted into perform. A bare value
      # (a Hash most often) is one argument — `Array({ 'a' => 1 })` would turn
      # it into `[['a', 1]]`.
      def args
        value = @options['args']
        return [] if value.nil?

        value.is_a?(::Array) ? value : [value]
      end

      # The loop's `retry:`, else the worker's, else Sidekiq's default `true`.
      def retry_value
        return @options['retry'] if @options.key?('retry')

        worker_retry = worker_option('retry')
        worker_retry.nil? || worker_retry
      end

      # The payload one tick pushes. Ent §2.2: a tick is `klass.perform_async(*args)`
      # with the loop's `retry` / `queue` laid over the worker's own options, so
      # the resolved class goes to the client — JobUtil#normalize_item merges its
      # `get_sidekiq_options` (unique_for, encrypt, expires_in, …) only for a
      # Class. Only the overrides the loop actually declares are set.
      def job_item
        worker = worker_class
        item = { 'class' => worker.respond_to?(:get_sidekiq_options) ? worker : @klass, 'args' => args }
        item['queue'] = @options['queue'] if @options.key?('queue')
        item['retry'] = @options['retry'] if @options.key?('retry')
        item
      end

      # The worker constant, or nil when it is not loadable in this process.
      def worker_class
        @klass.split('::').inject(::Object) { |mod, name| mod.const_get(name) }
      rescue ::NameError
        nil
      end

      def history
        Wurk.redis do |c|
          entries = c.call('LRANGE', "#{HISTORY_PREFIX}#{@lid}", 0, -1)
          entries.map { |e| JSON.parse(e) }
        end
      end

      # Epoch of the most recent fire, or nil if this loop has never run. The
      # poller LPUSHes `[fired_at, jid]` tuples so index 0 is newest; we read
      # only that one entry instead of the whole history list.
      def last_fired_at
        raw = Wurk.redis { |c| c.call('LINDEX', "#{HISTORY_PREFIX}#{@lid}", 0) }
        return nil if raw.nil?

        entry = JSON.parse(raw)
        return nil unless entry.is_a?(Array)

        fired_at = entry[0]
        fired_at.is_a?(Numeric) ? fired_at.to_i : nil
      rescue JSON::ParserError
        nil
      end

      def to_redis_hash
        {
          'schedule' => @schedule,
          'klass' => @klass,
          'options' => Wurk.dump_json(@options),
          'tz' => tz_name.to_s,
          'paused' => paused? ? '1' : '0'
        }
      end

      def next_fire_at(from_epoch = ::Time.now.to_i)
        parser.next_fire_at(from_epoch, @zone)
      end

      # The next scheduled fire after `epoch`. The poller passes `now`, not the
      # slot it fired, so missed ticks are not backfilled. A fall-back rolls the
      # clock back, so its hour comes round twice: a schedule for fixed hours has
      # had its fires by then and skips the repeat, while an hourly one (wildcard
      # hour) keeps both, because both are genuine runs. Spec: no DST double-fire
      # without skipping legitimate hourly runs (sidekiq-ent.md §2.6).
      def next_fire_after(epoch)
        following = next_fire_at(epoch)
        return following if hourly?

        following = next_fire_at(following) while following && parser.repeated?(following, @zone)
        following
      end

      # For the poller's missed-tick line: the occurrences from `expected` (one
      # itself) through `now`, less `firing`, the one the late tick still runs.
      # Counted by walking the schedule, so a long outage stops at the cap and
      # reads `1000+`.
      def skipped_fires(expected, now, firing)
        count = 0
        occurrence = expected
        while occurrence && occurrence <= now
          return "#{SKIPPED_COUNT_CAP}+" if count == SKIPPED_COUNT_CAP

          count += 1 unless occurrence == firing
          occurrence = next_fire_at(occurrence)
        end
        count
      end

      def local_components(epoch)
        parser.local_components(epoch, @zone)
      end

      # True when the schedule fires every hour (hour field is `*` / all 24).
      # Only such a schedule legitimately runs in both repeated fall-back hours;
      # a fixed-hour slot (even a multi-hour one like `0 1,2 * * *`) must dedup.
      def hourly?
        parser.fields[1].size == 24
      end

      # What Redis stores, so always the IANA name: another process may have no
      # ActiveSupport to read a Rails name with.
      def tz_name
        return nil if @tz.nil?
        return @zone ? @zone.identifier : @tz if @tz.is_a?(::String)

        zone = @tz.respond_to?(:tzinfo) ? @tz.tzinfo : @tz
        return zone.name if zone.respond_to?(:name)
        return zone.identifier if zone.respond_to?(:identifier)

        zone.to_s
      end

      def self.from_redis(lid, hash)
        h = hash.is_a?(Array) ? hash.each_slice(2).to_h : hash
        opts = h['options'] ? JSON.parse(h['options']) : {}
        tz = h['tz'].to_s.empty? ? nil : h['tz']
        new(lid: lid, schedule: h['schedule'], klass: h['klass'], options: opts, tz: tz,
            paused: h['paused'] == '1')
      end

      private

      def worker_option(key)
        worker = worker_class
        worker.get_sidekiq_options[key] if worker.respond_to?(:get_sidekiq_options)
      end

      def stringify_options(opts)
        opts.transform_keys(&:to_s)
      end
    end

    # Registration DSL. One Manager per `config.periodic` block; multiple
    # blocks accumulate. `mgr.tz=` sets the default tz for subsequent
    # `register` calls; per-call `tz:` overrides.
    class Manager
      attr_accessor :tz
      attr_reader :loops

      # `prune: false` registers without superseding — ConfigTester uses it so
      # validating a config never deletes a live loop. `deferred: true` holds
      # every write until #apply!: `config.periodic` runs while the initializers
      # load, before the app has finished configuring Redis, and in processes
      # that never boot a server (Ent registers on startup).
      def initialize(config = nil, prune: true, deferred: false)
        @config = config
        @loops = []
        @tz = nil
        @prune = prune
        @deferred = deferred
        @authoritative = false
        @pruned_klasses = {}
        @announced = ::Set.new
      end

      # How late a slot may fire, in seconds, instead of being skipped, for every
      # loop of this cluster's pollers. Default MISSED_TICK_THRESHOLD. A process-wide
      # setting and not a loop option, which would enter the loop's identity.
      #
      # Coerced here, because the poller rescues per loop: a value it could not
      # compare would stop every loop on every tick with nothing failing at boot.
      def grace=(seconds)
        grace = Float(seconds, exception: false)
        unless grace&.finite? && grace.positive?
          raise ArgumentError, "periodic grace must be a positive, finite number of seconds: #{seconds.inspect}"
        end

        (@config || Wurk.configuration)[:cron_grace] = grace
      end

      def register(cron, klass, **opts)
        klass_name = klass.is_a?(String) ? klass : klass.to_s
        tz = opts.delete(:tz) || @tz
        normalized = opts.transform_keys(&:to_s)
        loop_obj = Loop.new(schedule: cron, klass: klass_name, options: normalized, tz: tz)
        @loops << loop_obj
        persist(loop_obj) unless @deferred
        loop_obj
      end

      # Writes the registrations held back since `config.periodic` ran, then
      # prunes as #register and #authoritative! would have. Launcher#boot calls
      # it; once applied, later registrations are written as they come.
      def apply!
        return self unless @deferred

        @deferred = false
        announce_zones
        Cron.persist_all(@loops)
        prune_superseded(@loops.map(&:klass).uniq)
        prune_unregistered if @authoritative
        self
      end

      # Says once which zone the loops run in when that may not be what was meant:
      # a name nothing knows, or none at all in a process that has its own. A swarm
      # parent says it before forking, so its children inherit it as said.
      def announce_zones
        @loops.each { |lp| Cron.warn_unknown_zone(lp, @announced) }
        plain = @loops.count { |lp| lp.tz.nil? }
        zone = Cron.process_zone
        return unless plain.positive? && zone && @announced.add?(:utc_default)

        Wurk.logger&.info("[cron] #{plain} periodic loop(s) have no timezone and run on UTC, not on this process's " \
                          "TZ=#{zone}; `mgr.tz =` or `tz:` sets one")
      end

      # Registers a sidekiq-cron shaped schedule: `{ name => { cron:, class:,
      # queue:, args:, retry:, tz:, status: } }`, or a list of those carrying
      # `name:`. Other keys (`description`, ...) are ignored. Raises ArgumentError
      # on an entry with no cron or class, and on anything but a 5-field crontab.
      def load_hash(schedule)
        entries = schedule
        entries = schedule.map { |name, entry| { 'name' => name }.merge(entry.to_h) } if schedule.is_a?(::Hash)
        entries.map { |entry| register_entry(entry.to_h.transform_keys(&:to_s)) }
      end

      # The same shape from a YAML file (ERB allowed), like a `config/schedule.yml`.
      def load_file(path)
        require 'erb'
        require 'yaml'
        load_hash(::YAML.safe_load(::ERB.new(::File.read(path)).result, aliases: true) || {})
      end

      # Call after the last registration to make this block the whole truth:
      # every other loop in the cluster is deleted. Off unless asked because a
      # process registering only part of the schedule would delete the rest, and
      # because during a rolling deploy old and new code then disagree.
      def authoritative!
        return self unless @prune

        @authoritative = true
        prune_unregistered unless @deferred
        self
      end

      private

      def persist(loop_obj)
        Cron.warn_unknown_zone(loop_obj, @announced)
        Cron.persist(loop_obj)
        prune_superseded([loop_obj.klass])
      end

      def prune_unregistered
        keep = @loops.to_set(&:lid)
        LoopSet.new(@config).each { |existing| Cron.unregister(existing.lid) unless keep.include?(existing.lid) }
      end

      def register_entry(entry)
        cron = entry['cron'].to_s.strip
        klass = (entry['class'] || entry['klass']).to_s
        if cron.empty? || klass.empty?
          raise ArgumentError, "schedule entry #{entry['name'].inspect} needs `cron` and `class`"
        end

        register(cron, klass, **entry_options(entry))
      end

      def entry_options(entry)
        opts = { label: entry['name']&.to_s, queue: entry['queue'], args: entry['args'], retry: entry['retry'],
                 tz: entry['tz'], paused: entry['status'] == 'disabled' ? true : nil }
        opts.compact
      end

      # Once per class per boot: everything else registered for that class is
      # a leftover from a previous deploy (the lid hashes schedule+options, so
      # an edited `register` line yields a new loop and orphans the old one).
      # Registering the same class twice in one block is fine — the second
      # register re-persists its loop right after the first one's prune.
      def prune_superseded(klass_names)
        return unless @prune

        fresh = klass_names.reject { |name| @pruned_klasses[name] }
        return if fresh.empty?

        fresh.each { |name| @pruned_klasses[name] = true }
        Cron.prune_superseded(fresh, @loops.map(&:lid))
      end
    end

    # Enumerable view of every registered loop. Reads `periodic` SET +
    # `loops:{lid}` HASH on each iteration — cheap because the dashboard's
    # list view is the only hot caller.
    class LoopSet
      include ::Enumerable

      # `config` scopes Redis to that config's per-fork pool — the leader poller
      # runs inside a swarm child and must not reach for the parent-inherited
      # global socket. Dashboard/CLI callers pass nothing and get Wurk.redis.
      def initialize(config = nil)
        @config = config
      end

      # Loops are read up front and yielded with no connection held, so the
      # caller's own Redis work (the poller's claim + push) never nests a second
      # checkout. A loop whose stored hash no longer parses is skipped with a
      # warning: one corrupt record must not hide every loop after it.
      def each
        return enum_for(:each) unless block_given?

        read_rows.each do |lid, h|
          loop_obj = parse(lid, h)
          yield loop_obj if loop_obj
        end
      end

      def size
        redis { |c| c.call('SCARD', PERIODIC_KEY).to_i }
      end

      def fetch(lid)
        h = redis { |c| c.call('HGETALL', "#{LOOP_PREFIX}#{lid}") }
        return nil if h.nil? || h.empty?

        h = h.each_slice(2).to_h if h.is_a?(Array)
        return nil if h.empty?

        Loop.from_redis(lid, h)
      end

      private

      # [lid, hash] for every registered loop that still has its hash: one
      # SMEMBERS, then every HGETALL in one pipeline.
      def read_rows
        redis(idempotent: true) do |c|
          lids = c.call('SMEMBERS', PERIODIC_KEY)
          next [] if lids.empty?

          hashes = c.pipelined { |p| lids.each { |lid| p.call('HGETALL', "#{LOOP_PREFIX}#{lid}") } }
          lids.zip(hashes).filter_map do |lid, h|
            h = h.each_slice(2).to_h if h.is_a?(Array)
            [lid, h] unless h.nil? || h.empty?
          end
        end
      end

      def parse(lid, hash)
        Loop.from_redis(lid, hash).tap { |lp| lp.fire_marks = hash.values_at('lf', 'nf') }
      rescue JSON::ParserError, ArgumentError => e
        Wurk.logger&.warn("[cron] skipping unreadable loop lid=#{lid}: #{e.class}: #{e.message}")
        nil
      end

      def redis(idempotent: false, &)
        @config ? @config.redis(idempotent:, &) : Wurk.redis(idempotent:, &)
      end
    end

    # Boot-time validator. Runs the user's periodic block against a
    # disposable Manager whose register call also resolves the klass
    # constant — a typo'd class name surfaces here instead of on the
    # first tick in production.
    class ConfigTester
      def verify(&block)
        raise ArgumentError, 'block required' unless block

        mgr = Manager.new(prune: false)
        block.call(mgr)
        mgr.loops.each { |lp| resolve_klass!(lp.klass) }
        mgr.loops
      rescue StandardError
        # register persists each loop immediately, so a validation failure
        # would otherwise leave partially-applied loops in the live LoopSet —
        # they'd fire on the next poll. Roll the whole batch back, then re-raise.
        mgr&.loops&.each { |lp| Cron.unregister(lp.lid) }
        raise
      end

      private

      def resolve_klass!(klass)
        klass.split('::').inject(Object) { |mod, name| mod.const_get(name) }
      rescue NameError => e
        raise ArgumentError, "Cron worker class #{klass.inspect} could not be resolved: #{e.message}"
      end
    end

    # Once-per-minute tick driver, plus one tick the moment this process wins the
    # lock: at a tick's phase, a leader that lives under a minute would never tick.
    # Ticks follow the wall clock, a few seconds past each minute, so a job due at
    # hh:mm fires then and not at whatever second the process happened to boot.
    # Only the cluster leader iterates the LoopSet and enqueues; non-leaders return
    # early. A slot that wall-clock has passed by more than `MISSED_TICK_THRESHOLD`
    # seconds is skipped with a warning, never backfilled, and the occurrence due
    # now, if any, fires in its place.
    class Poller
      include Component
      include MissedTicks

      # Each process ticks at its own offset past the minute, or a fleet would check
      # the leader lock in one instant. The floor keeps a wait that returns a hair
      # early on the right side of the minute.
      TICK_OFFSET = (0.05..5.0)

      # How long "never matches" is believed before the search is made again.
      NEVER_RECHECK = 86_400

      def initialize(config)
        @config = config
        @client = Client.new(config: config)
        @thread = nil
        # Operators never need to touch this; integration tests shrink it so a
        # due loop fires within the test window instead of waiting a full minute.
        @tick_interval = Cron.tick_interval(config)
        @tick_offset = rand(TICK_OFFSET) * @tick_interval / DEFAULT_TICK_SECONDS
        @done = false
        @woken = false
        @mutex = ::Mutex.new
        @sleeper = ::ConditionVariable.new
        @on_leader = method(:wake_for_leadership)
        @unknown_reported = ::Set.new
        @zones_reported = ::Set.new
        @derived = {}
      end

      # The loop waits one interval before its first tick unless this process
      # wins the lock first: let a process that never leads, or exits at once,
      # exit without ticking at all.
      def start
        return @thread if @thread

        @mutex.synchronize { @done = false }
        leader_hooks << @on_leader
        @thread = safe_thread('cron-poller') { run_loop }
      end

      # Blocks until the thread is really gone: the launcher releases the
      # cluster lock immediately after this returns, and a tick still in flight
      # would enqueue loops the next leader is about to fire itself.
      #
      # Cleared only on a confirmed join (Thread#join returns nil on timeout):
      # a wedged thread must stay tracked so #start's guard returns it instead
      # of clearing @done, which would un-terminate the loop it is still inside
      # and leave two tick threads double-enqueuing the same loops.
      def terminate
        leader_hooks.delete(@on_leader)
        @mutex.synchronize do
          @done = true
          @sleeper.signal
        end
        @thread = nil if @thread&.join(TimerLoop::JOIN_TIMEOUT)
      end

      # Leader-gated by the single cluster lock (Component#leader? reads
      # `dear-leader`): non-leaders return early and never iterate the LoopSet.
      # The Launcher owns the lock's renewal — the poller no longer runs (or
      # expires) its own.
      #
      # Rescued per loop: the LoopSet order is stable, so one loop that raises
      # on every tick (a push its middleware refuses, a class that no longer
      # loads) would otherwise starve every loop after it, forever.
      def tick
        return unless leader?

        seen = ::Set.new
        LoopSet.new(@config).each do |lp|
          seen << derived_key(lp)
          Cron.warn_unknown_zone(lp, @zones_reported)
          enqueue_if_due(lp, lp.fire_marks)
        rescue StandardError => e
          handle_exception(e, { context: 'cron-poller', lid: lp.lid, klass: lp.klass })
        end
        @derived.select! { |key, _| seen.include?(key) }
      rescue StandardError => e
        handle_exception(e, { context: 'cron-poller' })
      end

      # The marks advance *before* the push, via CAS: the leader gate is a
      # cached read, so a second poller can reach the same due loop for a few
      # seconds after a handover. Losing the CAS means another tick owns this
      # slot — enqueue nothing.
      #
      # A slot older than the missed-tick threshold is not backfilled (ent §2.6:
      # no backfill on restart, missed ticks across a leader gap are dropped):
      # the marks still advance past it, but nothing is pushed.
      #
      # One claim, one push at most, whichever slot it pushes for: the occurrence
      # due now stands in for a stale one under the stale one's mark, so a poller
      # that read the same mark loses the CAS for both.
      #
      # `marks` is the raw [`lf`, `nf`] pair the caller just read (a tick's
      # LoopSet read); without it they are read here.
      def enqueue_if_due(loop_obj, marks = nil)
        return if loop_obj.paused?

        now = ::Time.now.to_i
        slot, mark = due_slot(loop_obj, now, marks)
        return if slot.nil?

        firing = slot_to_fire(loop_obj, slot, now)
        return unless claim_fire?(loop_obj, mark, now, loop_obj.next_fire_after(now))

        missed = first_missed(loop_obj, slot, now, firing)
        skip_missed(loop_obj, missed, now, firing) if missed
        return if firing.nil?

        fire_claimed(loop_obj, now)
      end

      # Fire one loop right now, bypassing both the leader gate and the
      # schedule due-check, recording history + advancing the fire marks
      # exactly like a real tick. Powers Cron.fire! (deterministic specs /
      # manual "run now"); the scheduled, leader-gated path stays #tick.
      def fire(loop_obj)
        now = ::Time.now.to_i
        jid = enqueue!(loop_obj)
        record_fire(loop_obj, jid, now, loop_obj.next_fire_at(now))
        jid
      end

      private

      def run_loop
        wait_for_tick
        until done?
          tick
          wait_for_tick
        end
      end

      def wait_for_tick
        @mutex.synchronize do
          @sleeper.wait(@mutex, seconds_to_next_tick) unless @done || @woken
          @woken = false
        end
      end

      # To the next time the wall clock is this process's offset past a multiple of
      # the interval, which after a slow tick may be only seconds away. Waiting out a
      # whole interval from the end of each tick let the phase creep, and an
      # every-minute loop lost the minute it crept over.
      def seconds_to_next_tick
        seconds = (@tick_offset - ::Time.now.to_f) % @tick_interval
        seconds.zero? ? @tick_interval : seconds
      end

      def done?
        @mutex.synchronize { @done }
      end

      # Runs on the campaign thread. The gate's cached answer predates the win.
      def wake_for_leadership
        @leader_checked_at = nil
        @mutex.synchronize do
          @woken = true
          @sleeper.signal
        end
      end

      def leader_hooks
        @config[:lifecycle_events].fetch(:leader)
      end

      # The slot this tick would fire and the token that claims it, or nil when
      # the loop has no resolvable occurrence or none is due yet. The token is
      # the stored `nf` when there is one, otherwise the slot we derived — see
      # the `cron_claim_fire` script for how the two cases differ.
      def due_slot(loop_obj, now, marks)
        prev_fire, next_fire, mark = marks ? parse_fire_marks(marks) : read_fire_marks(loop_obj.lid)
        next_fire ||= derived_next_fire(loop_obj, prev_fire || (now - @tick_interval))
        return if next_fire.nil? || next_fire > now

        [next_fire, mark || next_fire.to_s]
      end

      # A loop with no `nf` (never fired, or an exhausted schedule) derives its
      # next occurrence with a search, which for a yearly loop crosses a year. The
      # answer for one origin still holds for any later origin it is past, so it
      # is kept per loop until the origin overtakes it, and "never" for a day.
      # Nothing is written: the stored hash stays what a first fire leaves.
      def derived_next_fire(loop_obj, from)
        key = derived_key(loop_obj)
        origin, found = @derived[key]
        return found if origin && from >= origin && (found ? found > from : from - origin < NEVER_RECHECK)

        loop_obj.next_fire_at(from).tap { |epoch| @derived[key] = [from, epoch] }
      end

      def derived_key(loop_obj)
        [loop_obj.lid, loop_obj.schedule, loop_obj.tz_name]
      end

      def fire_claimed(loop_obj, now)
        return skip_unknown_class(loop_obj) unless loop_obj.worker_class

        jid = enqueue_claimed!(loop_obj)
        record_history(loop_obj, jid, now)
        jid
      end

      # Ent's tick is `klass.perform_async`, which needs the class. Pushing the
      # bare name instead drops the worker's sidekiq_options, so a job that
      # declares `retry: 0` failed with NameError under the default retries on
      # every tick. The leader boots the app's code, so a class it cannot load
      # is one that was deleted, renamed or rolled back; its loop stays in Redis
      # until `Cron.unregister(lid)` or `authoritative!`. Logged on every
      # occurrence, reported once per loop per process.
      def skip_unknown_class(loop_obj)
        message = "[cron] class #{loop_obj.klass} is not defined in this process lid=#{loop_obj.lid} — " \
                  'occurrence skipped; Wurk::Cron.unregister(lid) retires the loop'
        Metrics::Cron.outcome('unknown_class', scheduler: Metrics::Cron::PERIODIC)
        logger.warn(message)
        return unless @unknown_reported.add?(loop_obj.lid)

        handle_exception(UnknownWorkerClass.new(message),
                         { context: 'cron-poller', lid: loop_obj.lid, klass: loop_obj.klass })
        nil
      end

      # Compare-and-swap the fire marks: only the tick still looking at the
      # mark it read wins the slot. Manual `#fire` deliberately skips this —
      # an operator-requested run contends with no schedule slot.
      def claim_fire?(loop_obj, mark, fired_at, future)
        @config.redis do |c|
          Wurk::Lua::Loader.eval_cached(
            c, :cron_claim_fire,
            keys: ["#{LOOP_PREFIX}#{loop_obj.lid}"],
            argv: [mark, fired_at.to_s, future.nil? ? '' : future.to_s]
          )
        end == 1
      end

      # The slot is already claimed, so a failed push loses this occurrence
      # instead of leaving the next tick to fire it again. Ent leader election
      # is explicitly best-effort coordination (sidekiq-ent.md §6), so a missed
      # occurrence is tolerable where a duplicate one is not — log the gap so it
      # stays attributable.
      def enqueue_claimed!(loop_obj)
        enqueue!(loop_obj)
      rescue StandardError => e
        logger.warn(
          "[cron] fire lost lid=#{loop_obj.lid} klass=#{loop_obj.klass} " \
          "mark already advanced, occurrence skipped: #{e.class}: #{e.message}"
        )
        raise
      end

      def enqueue!(loop_obj)
        jid = push(loop_obj)
        Metrics::Cron.outcome(jid ? 'accepted' : 'refused', scheduler: Metrics::Cron::PERIODIC)
        jid
      rescue StandardError
        Metrics::Cron.error('push', scheduler: Metrics::Cron::PERIODIC)
        raise
      end

      def push(loop_obj)
        aj = active_job_class(loop_obj.worker_class)
        return enqueue_active_job(aj, loop_obj) if aj

        @client.push(loop_obj.job_item)
      end

      # The loop's class when it is an ActiveJob::Base subclass, or nil when
      # ActiveJob isn't loaded (standalone wurk) or the class isn't one.
      # sidekiq-cron parity: a cron loop targeting an ActiveJob must enqueue
      # through the AJ adapter so the job runs via Sidekiq::ActiveJob::Wrapper
      # with full callbacks/serialization — a bare `client.push('class' => …)`
      # would make the processor call `Klass.new.perform`, skipping all of AJ.
      def active_job_class(const)
        return nil unless defined?(::ActiveJob::Base)

        const if const.is_a?(::Class) && const < ::ActiveJob::Base
      end

      # Enqueue via the AJ adapter (→ wurk). Only override the queue when the
      # loop set one explicitly; otherwise the job's own `queue_as` wins. AJ's
      # `retry_on`/`discard_on` govern retries, so the Sidekiq `retry` option
      # doesn't apply here. Returns the wurk jid (provider_job_id) so the fire
      # history records it; nil if a before_enqueue callback halted the push.
      def enqueue_active_job(klass, loop_obj)
        target = loop_obj.options.key?('queue') ? klass.set(queue: loop_obj.options['queue']) : klass
        job = target.perform_later(*loop_obj.args)
        job.provider_job_id if job.respond_to?(:provider_job_id)
      end

      def read_fire_marks(lid)
        parse_fire_marks(@config.redis { |c| c.call('HMGET', "#{LOOP_PREFIX}#{lid}", 'lf', 'nf') })
      end

      # Third element is the raw `nf` string — the CAS token for #claim_fire.
      # Comparing the bytes Redis holds, not the parsed integer, keeps the
      # token exact regardless of how the value was written. A missing or
      # empty `nf` is nil, not 0.
      def parse_fire_marks((prev_fire, next_fire))
        next_fire = nil if next_fire.nil? || next_fire.empty?
        [prev_fire&.to_i, next_fire&.to_i, next_fire]
      end

      def record_fire(loop_obj, jid, fired_at, future)
        write_fire_marks(loop_obj.lid, fired_at, future)
        record_history(loop_obj, jid, fired_at)
      end

      # Unconditional mark write, for the manual `#fire` path only. The
      # scheduled path advances the marks through #claim_fire instead.
      def write_fire_marks(lid, fired_at, future)
        key = "#{LOOP_PREFIX}#{lid}"
        @config.redis do |c|
          if future.nil?
            c.call('HSET', key, 'lf', fired_at.to_s)
            c.call('HDEL', key, 'nf')
          else
            c.call('HSET', key, 'lf', fired_at.to_s, 'nf', future.to_s)
          end
        end
      end

      def record_history(loop_obj, jid, fired_at)
        history_entry = Wurk.dump_json([fired_at, jid])
        @config.redis do |c|
          c.call('LPUSH', "#{HISTORY_PREFIX}#{loop_obj.lid}", history_entry)
          c.call('LTRIM', "#{HISTORY_PREFIX}#{loop_obj.lid}", 0, HISTORY_CAP - 1)
        end
      end
    end

    class << self
      # Stable 16-hex lid from (schedule, klass, options). Re-registering
      # the same triple no-ops because the Redis writes overwrite under
      # the same key.
      def lid(schedule, klass, options)
        opts = options.is_a?(Hash) ? options : {}
        ::Digest::SHA1.hexdigest("#{schedule}|#{klass}|#{JSON.dump(opts.sort.to_h)}")[0, 16]
      end

      # Task-stated convenience signature. `name` is treated as a label;
      # the lid is still derived from (schedule, klass, opts) so the
      # call is idempotent. Callers that want the Sidekiq DSL should use
      # `Manager#register` via `config.periodic { |mgr| ... }`.
      #
      # `tz:` stays in the options as well as reaching the loop: it has always
      # been part of what this method hashes into the lid, and a lid that moved
      # would leave the old loop firing next to the new one.
      def register(name, cron, worker_class, args = [], **opts)
        merged = opts.merge(args: args)
        merged[:label] = name if name
        loop_obj = Loop.new(schedule: cron, klass: worker_class.to_s, options: merged, tz: opts[:tz])
        persist(loop_obj)
      end

      # Seconds between ticks. Checked where the poller is built and before a swarm
      # forks: 0 would end the poller's thread in a process that goes on looking
      # healthy.
      def tick_interval(config)
        value = config[:cron_tick_interval] || DEFAULT_TICK_SECONDS
        seconds = value
        seconds = Integer(value, exception: false) || Float(value, exception: false) unless value.is_a?(::Numeric)
        return seconds if seconds&.to_f&.finite? && seconds.positive?

        raise ArgumentError, "cron_tick_interval must be a number of seconds above 0 (got #{value.inspect})"
      end

      # What `TZ` sets this process to, nil when that is nothing or UTC.
      def process_zone
        zone = ENV['TZ'].to_s.delete_prefix(':')
        zone unless zone.empty? || UTC_NAMES.include?(zone)
      end

      # An unknown zone does not stop a loop, it moves it: say so once per `said`,
      # with everything needed to fix it.
      def warn_unknown_zone(loop_obj, said)
        error = loop_obj.zone_error
        return unless error && said.add?([loop_obj.lid, loop_obj.tz])

        Wurk.logger&.warn("[cron] #{loop_obj.klass} (#{loop_obj.schedule.inspect}, lid=#{loop_obj.lid}): #{error}. " \
                          'It runs on UTC until its tz is an IANA or Rails timezone name')
      end

      # `paused` is written with HSETNX, not HSET: a code-declared `paused:`
      # option is only the *initial* value at first registration, after which
      # the field belongs to the runtime (Web UI pause/unpause). Writing it
      # unconditionally un-paused a dashboard-paused loop on the next boot.
      def persist(loop_obj)
        persist_all([loop_obj])
        loop_obj
      end

      # #persist for many loops in one pipelined round trip: a booting process
      # (each swarm child) writes its whole `config.periodic` block at once.
      # Nothing here reads, so a pipeline is the same writes in the same order.
      #
      # The lid does not hash a Manager loop's zone, so an edited `tz:` lands on
      # the same hash and its stored `nf` still names the next occurrence in the
      # old zone: that one fire happens on the old zone's clock, and every one
      # after it on the new. Recomputing it here would cost every booting
      # process a read of every loop (bench/algo cron budget).
      def persist_all(loops)
        return loops if loops.empty?

        Wurk.redis do |c|
          c.pipelined do |p|
            loops.each do |loop_obj|
              fields = loop_obj.to_redis_hash
              paused = fields.delete('paused')
              key = "#{LOOP_PREFIX}#{loop_obj.lid}"
              p.call('SADD', PERIODIC_KEY, loop_obj.lid)
              p.call('HSET', key, *fields.flatten)
              p.call('HSETNX', key, 'paused', paused)
            end
          end
        end
        loops
      end

      # Drop every registered loop for `klass` (a name or a list of names)
      # except `keep_lids` — the loops a booting process just registered for
      # those classes. Editing a schedule or any option changes the lid, so
      # without this the pre-edit loop stays in `periodic` and keeps firing next
      # to its replacement, forever.
      #
      # Scoped to the registered classes deliberately: the registry is fleet-wide, so a
      # process that registers a subset of the fleet's loops (or none at all,
      # e.g. a client-only app) must never delete loops for classes it doesn't
      # register. Idempotent and safe to race — two processes booting the same
      # code compute the same candidate set, and SREM/DEL repeat harmlessly.
      #
      # One SMEMBERS and one pipelined HGET per candidate, however many classes:
      # a boot registering C classes used to read every foreign loop C times.
      def prune_superseded(klass, keep_lids)
        klasses = Array(klass).to_set
        keep = Array(keep_lids)
        stale = Wurk.redis { |c| superseded_lids(c, klasses, keep) }
        stale.each { |lid| unregister(lid) }
        stale
      end

      def superseded_lids(conn, klasses, keep)
        candidates = conn.call('SMEMBERS', PERIODIC_KEY) - keep
        return [] if candidates.empty?

        owners = conn.pipelined { |p| candidates.each { |lid| p.call('HGET', "#{LOOP_PREFIX}#{lid}", 'klass') } }
        candidates.zip(owners).filter_map { |lid, owner| lid if klasses.include?(owner) }
      end
      private :superseded_lids

      # Drop a loop entirely: registry membership, hash, and fire history.
      # Public API for retiring a loop whose `register(...)` line is gone (no
      # process registers its class any more, so `prune_superseded` cannot see
      # it); also the primitive behind pruning and ConfigTester rollback.
      def unregister(lid)
        Wurk.redis do |c|
          c.call('SREM', PERIODIC_KEY, lid)
          c.call('DEL', "#{LOOP_PREFIX}#{lid}", "#{HISTORY_PREFIX}#{lid}")
        end
      end

      # Test helper: wipe every Cron Redis key. Production code must not
      # call this — it removes every registered loop in the cluster.
      def reset!
        Wurk.redis do |c|
          lids = c.call('SMEMBERS', PERIODIC_KEY)
          lids.each do |lid|
            c.call('DEL', "#{LOOP_PREFIX}#{lid}", "#{HISTORY_PREFIX}#{lid}")
          end
          c.call('DEL', PERIODIC_KEY)
        end
      end

      def jobs
        LoopSet.new
      end

      # For the swarm parent's pre-fork step (Swarm::Prefork): resolve the IANA
      # zone of every loop `manager` registered, so tzinfo and the zone data
      # are loaded once and shared copy-on-write rather than loaded by the
      # leader child on its first tick. Opens no socket. `erb` and `yaml` need
      # no warming: Manager#load_file runs in the parent, at configuration.
      def prefork(manager)
        manager&.loops&.each { |lp| Parser.find_zone(lp.tz_name) if lp.tz.is_a?(String) }
        manager&.announce_zones
        nil
      end

      # Test/ops helper: fire one registered loop immediately, ignoring the
      # leader gate and the schedule due-check. Records history + advances the
      # fire marks just like a leader tick, so specs can assert on the enqueue
      # and history deterministically without waiting on wall-clock or
      # stubbing leadership. Returns the enqueued jid, or nil for an unknown
      # lid. Aliased as `Sidekiq::Periodic.fire!`.
      def fire!(lid)
        loop_obj = LoopSet.new.fetch(lid)
        return nil if loop_obj.nil?

        Poller.new(Wurk.configuration).fire(loop_obj)
      end
    end
  end

  Periodic = Cron unless const_defined?(:Periodic)
end
