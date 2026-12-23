# frozen_string_literal: true

require 'json'
require 'securerandom'

module Wurk
  # Mixin shared by Wurk::Client (and Wurk::Job::Setter) to validate, normalize,
  # and JSON-verify job payloads before they hit Redis.
  #
  # Spec: docs/target/sidekiq-free.md §9 (Sidekiq::JobUtil).
  module JobUtil
    # Top-level keys consumed at enqueue time but stripped from every payload
    # before raw_push — they must never reach the wire (spec §2.2):
    #   `pool`         selects the Redis pool (resolved in client_push/build_client)
    #   `client_class` swaps the enqueue client (Wurk.transactional_push!)
    # Both carry non-JSON values (a pool / a Class). Baked into the literal rather
    # than appended at load: a load-time `<<` is fragile under the parallel test
    # runner (a test that add/deletes the same key clobbers it for later suites).
    # Still mutable so other extensions can append without monkey-patching.
    TRANSIENT_ATTRIBUTES = %w[pool client_class] # rubocop:disable Style/MutableConstant

    RETRY_FOR_MAX = 1_000_000_000

    # The only values `track` (the Wurk::Status opt-in) may hold. Checked
    # rather than coerced because {Wurk::Status.tracked?} asks the payload for
    # truthiness: `track: 'false'` would track every job of the class, and
    # `track: :maybe` would too. Both read as "off" to whoever wrote them and
    # cost a Redis row per job until someone goes looking in the key space.
    TRACK_VALUES = [true, false, nil].freeze

    # Both doors `track` can come through — a class-level `sidekiq_options`
    # (worker or ActiveJob) and a raw payload push — end up here, so the two
    # DSL copies stay in sync by calling the same check rather than repeating
    # it. Rejected where it was written, not where it is read.
    #
    # @raise [ArgumentError] unless `value` is true, false, or absent.
    def self.validate_track!(value, subject)
      return if TRACK_VALUES.include?(value)

      raise(ArgumentError, "Job 'track' must be true or false: `#{subject}`")
    end

    # The two wall-clock bounds, both in seconds: `timeout` bounds one attempt,
    # `deadline` bounds the job from enqueue onward. Checked here rather than
    # where they are read, for the same reason `track` is — the reader is
    # {Wurk::Middleware::Timeout}, on a server one deploy away from whoever
    # wrote `deadline: '5 minutes'`, and its answer to a bound it cannot use is
    # to run the job unbounded, because the payload may predate the option or
    # come from stock Sidekiq. Silence is right there and useless here, so both
    # doors a Wurk-written bound comes through — a class-level `sidekiq_options`
    # (worker or ActiveJob) and a payload push — call this instead.
    BOUND_OPTIONS = %w[timeout deadline].freeze

    # @raise [ArgumentError] unless every bound present is a positive, finite
    #   number of seconds.
    def self.validate_bounds!(item)
      BOUND_OPTIONS.each do |name|
        value = item[name]
        next if value.nil? || positive_seconds?(value)

        raise(ArgumentError, "Job '#{name}' must be a positive number of seconds: `#{item}`")
      end
    end

    # The one definition of a bound Wurk can act on, shared by the check above
    # and by the middleware that arms it, so "valid where it was declared" and
    # "usable where it is read" cannot drift apart. ActiveSupport durations
    # pass: `5.minutes.is_a?(Numeric)` is true by that class's own design.
    def self.positive_seconds?(value)
      return false unless value.is_a?(::Numeric)

      seconds = value.to_f
      seconds.finite? && seconds.positive?
    end

    # A Duration's `to_s`: "5" for `5.seconds`, "1.5" for `1.5.seconds`. Same
    # shape {Wurk::Unique.coerce_ttl} reads back from a `unique_for`.
    NUMERIC_SECONDS = /\A\d+(?:\.\d+)?\z/

    # The read side of a bound, as a Float or nil. Wider than
    # {positive_seconds?} by one shape only: wurk < 1.12 wrote a Duration
    # `timeout:` into the payload as its String ("5"), and those jobs are still
    # queued. Never used to decide what is written; {validate_bounds!} keeps
    # rejecting a String at declaration.
    def self.payload_seconds(value)
      value = value.to_f if value.is_a?(::String) && NUMERIC_SECONDS.match?(value)
      value.to_f if positive_seconds?(value)
    end

    # A `retry_for` as the whole seconds a payload carries, or nil when it is no
    # duration Wurk takes. The check at push and JobRetry share it, so that a retry
    # is never booked with a value its promotion would refuse.
    #
    # The cap binds the COERCED value, not the raw one: 1_000_000_000.7 is
    # valid and stores as 1_000_000_000 (§2.2 / §9: over 1_000_000_000 after
    # coercion rejected; exactly 1_000_000_000 is valid).
    def self.retry_for_seconds(value)
      seconds = case (value = plain_seconds(value))
                when Integer then value
                when Numeric then (value.to_i if value.finite? && value.real?)
                when String then (Integer(value, 10) if value.match?(/\A-?\d+\z/))
                end
      seconds if seconds && seconds <= RETRY_FOR_MAX
    end

    # The exact bytes a job is stored as inside the `schedule` ZSET. `at` is
    # dropped because it *is* the score, and `enqueued_at` because it marks
    # arrival on an immediate queue — the promoter restamps it on the way out
    # (Lua RELIABLE_SCHEDULE_PROMOTE), so a stored member carrying a stale one
    # would ship the wrong value to any reader that looks before promotion.
    #
    # One definition, because more than one writer puts members in that ZSET
    # ({Wurk::Client#push_scheduled} and {Wurk::Debounce}) and wire-compat does
    # not survive the two of them drifting.
    def self.scheduled_member(hash)
      Wurk.dump_json(hash.except('enqueued_at', 'at'))
    end

    # @raise [ArgumentError] if the payload is structurally invalid.
    def validate(item)
      raise(ArgumentError, "Job must be a Hash with 'class' and 'args' keys: `#{item}`") unless valid_shape?(item)
      raise(ArgumentError, "Job args must be an Array: `#{item}`") unless item['args'].is_a?(Array)
      raise(ArgumentError, "Job class must be a Class or String: `#{item}`") unless valid_class?(item['class'])
      raise(ArgumentError, "Job 'at' must be a Numeric timestamp: `#{item}`") unless valid_at?(item)

      validate_option_values(item)
    end

    # Walk args; report the first non-JSON-native value according to the
    # configured strict mode. Hash keys must be Strings.
    def verify_json(item)
      mode = Wurk.strict_args_mode
      return if mode == false

      offender = json_unsafe(item['args'])
      return if offender.nil?

      report_unsafe(item, offender, mode)
    end

    # `args` as Redis would hold them right now, sharing nothing with the caller's
    # objects. For a payload kept in memory before it is written.
    #
    # @raise [JSON::JSONError, EncodingError] when they would not serialize.
    def self.snapshot(args)
      return args.map { |arg| arg.frozen? ? arg : arg.dup } if args.all? { |arg| flat_json?(arg) }

      Wurk.load_json(Wurk.dump_json(args))
    end

    # A value JSON hands back as it is, with nothing inside it to edit.
    def self.flat_json?(value)
      case value
      when ::Integer, nil, true, false then true
      when ::Float then value.finite?
      when ::String
        value.instance_of?(::String) && value.encoding == ::Encoding::UTF_8 && value.valid_encoding?
      else false
      end
    end
    private_class_method :flat_json?

    # Validate → merge class/default options → stringify → assign jid &
    # created_at → strip transient keys. Returns the canonical payload.
    def normalize_item(item)
      validate(item)
      normalized = defaults_for(item).merge(item)
      normalized.instance_variable_set(:@wurk_repush, true) if repush?(item)
      normalized.instance_variable_set(:@wurk_member_of, member_of(item)) if item['bid']
      stringify_identity!(normalized, item['class'])
      finalize(normalized)
    end

    # Whether `payload` was already accepted once and is being pushed again: a
    # retry, a scheduled promotion, a dead-set re-run. Asked of what
    # #normalize_item returned, where every payload has a `jid` and `created_at`.
    # Kept off the JSON; survives #dup.
    def self.repushed?(payload) = payload.instance_variable_get(:@wurk_repush) == true

    # Whether `payload` is a stored job on its way back to the batch it was already a
    # member of, which must not count it again. A stored job that a `Batch#jobs` block
    # puts into another batch is a new member there, like any other.
    def self.returning_to_batch?(payload)
      bid = payload.instance_variable_get(:@wurk_member_of)
      !bid.nil? && bid == payload['bid']
    end

    # An ActiveSupport::Duration (`48.hours`) unwrapped to the plain number it
    # stands for; anything else comes back as given. The Duration claims
    # `is_a?(Numeric)` through its own override, but `case`/`when` (Module#===)
    # does not ask it, and JSON.generate writes it as a String ("172800"), which
    # no reader after the push can use as seconds.
    def self.plain_seconds(value)
      return value if !value.is_a?(::Numeric) || value.class <= ::Numeric

      value.is_a?(::Integer) ? value.to_i : value.to_f
    end

    def now_in_millis
      ::Process.clock_gettime(::Process::CLOCK_REALTIME, :millisecond)
    end

    private

    # The second half of #validate: the keys a caller *may* set rather than the
    # ones every job must have. Split off for the ABC ceiling alone — the two
    # halves run back to back and mean the same thing.
    def validate_option_values(item)
      raise(ArgumentError, "Job tags must be an Array: `#{item}`") unless valid_tags?(item)

      unless repush?(item)
        JobUtil.validate_track!(item['track'], item)
        JobUtil.validate_bounds!(item)
      end
      return if valid_retry_for?(item)

      raise(ArgumentError, "Job retry_for over #{RETRY_FOR_MAX} is unreasonable: `#{item}`")
    end

    # A payload that already carries `jid` + `created_at` was built by some
    # client before — a retry, a scheduled promotion, a dead-set re-run, quite
    # possibly written by stock Sidekiq. `track` / `timeout` / `deadline` are
    # Wurk's own options and are checked where Wurk writes them; rejecting them
    # here would drop a job stock Sidekiq accepted (the caller has already
    # removed it from its set). Middleware::Timeout and Status ignore values
    # they cannot use, so nothing downstream depends on the check.
    def repush?(item) = item.key?('jid') && item.key?('created_at')

    # The batch `item` belonged to before this push. None for a job that is only now
    # joining it: pushed inside that batch's own block, or handed to a middleware by
    # its first push and pushed again by it, to put it off.
    def member_of(item)
      return item.instance_variable_get(:@wurk_member_of) if item.instance_variable_defined?(:@wurk_member_of)

      item['bid'] if repush?(item) && item['bid'] != Thread.current[Batch::THREAD_KEY]&.bid
    end

    def valid_shape?(item) = item.is_a?(Hash) && item.key?('class') && item.key?('args')
    def valid_class?(klass) = klass.is_a?(Class) || klass.is_a?(String)
    def valid_at?(item) = !item.key?('at') || item['at'].is_a?(Numeric)
    # nil and false read as "not set", as in Sidekiq. A stored job can carry
    # either (`sidekiq_options tags: nil`), and refusing it on promotion or retry
    # would bury a job that never ran. The same goes for `retry_for`.
    def valid_tags?(item) = !item['tags'] || item['tags'].is_a?(Array)

    def valid_retry_for?(item) = !item['retry_for'] || !JobUtil.retry_for_seconds(item['retry_for']).nil?

    # A String class name takes the global defaults; a Class must carry
    # `sidekiq_options`, since a bare Class can never run as a job (Sidekiq's
    # normalized_hash raises the same way).
    def class_defaults_for(job_class)
      return Wurk.default_job_options unless job_class.is_a?(Class)
      return job_class.get_sidekiq_options if job_class.respond_to?(:get_sidekiq_options)

      raise(ArgumentError, "Message must include a Sidekiq::Job class, not class name: #{job_class.ancestors.inspect}")
    end

    def respondable_class?(klass)
      klass.is_a?(Class) && klass.respond_to?(:get_sidekiq_options)
    end

    # A wrapped class's `sidekiq_options` (an ActiveJob's `retry: false`) beat
    # the wrapper's defaults; the item's own keys beat both (Sidekiq's order).
    def defaults_for(item)
      defaults = class_defaults_for(item['class'])
      wrapped = item['wrapped']
      respondable_class?(wrapped) ? defaults.merge(wrapped.get_sidekiq_options) : defaults
    end

    def stringify_identity!(normalized, job_class)
      normalized['class'] = job_class.to_s
      normalized['queue'] = normalized['queue'].to_s
      return unless normalized['queue'].empty?

      raise ArgumentError, "Job must include a non-empty queue name: `#{normalized}`"
    end

    def finalize(normalized)
      TRANSIENT_ATTRIBUTES.each { |k| normalized.delete(k) }
      normalized['jid'] ||= SecureRandom.hex(12)
      coerce_seconds!(normalized)
      normalized['created_at'] ||= now_in_millis
      stamp_expiry(normalized)
      stamp_deadline(normalized)
      normalized
    end

    def coerce_seconds!(item)
      item['retry_for'] = JobUtil.retry_for_seconds(item['retry_for']) if item['retry_for']
      BOUND_OPTIONS.each { |k| item[k] = JobUtil.plain_seconds(item[k]) if item.key?(k) }
    end

    # Pro `expires_in:` → absolute epoch-float `expiry` resolved once at push,
    # so the server middleware doesn't redo the math. Spec: sidekiq-pro.md §7.
    # nil.respond_to?(:to_f) is true on modern Ruby (returns 0.0), so we must
    # gate on a non-nil duration before coercing.
    def stamp_expiry(item)
      d = item['expires_in']
      return if d.nil? || !d.respond_to?(:to_f)

      item['expiry'] ||= clock_origin(item) + d.to_f
    end

    # `deadline:` → absolute epoch-float `deadline_at`, the same conversion
    # #stamp_expiry does and, here, the thing that makes the option mean what it
    # says. A deadline is absolute: retries can't outlive it, and neither can an
    # IterableJob resuming after a cooperative interrupt. Both re-push this hash
    # and the stamp rides along on it, so every later attempt measures against
    # the first push's cutoff instead of restarting the clock — which is exactly
    # what a per-attempt `timeout` does instead, and why they are two options.
    # `||=` protects the same property against a caller that re-normalizes.
    #
    # An unusable value is left unstamped rather than raised on: both doors that
    # can write one already refused it (.validate_bounds!), so what reaches here
    # is a class default set some other way, and Middleware::Timeout's answer to
    # a bound it can't use — run the job unbounded — is the one to agree with.
    def stamp_deadline(item)
      d = item['deadline']
      return unless JobUtil.positive_seconds?(d)

      item['deadline_at'] ||= clock_origin(item) + d.to_f
    end

    # For scheduled jobs the clock origin is `at` (epoch seconds), not
    # `created_at` (epoch millis) — otherwise any delay longer than the duration
    # makes the job born-expired: perform_in(2h) + expires_in: 1h must expire at
    # 3h, and the same holds for a deadline.
    def clock_origin(item)
      item['at'] ? item['at'].to_f : (item['created_at'].to_f / 1000.0)
    end

    def report_unsafe(item, offender, mode)
      job_class = item['wrapped'] || item['class']
      msg = "Job arguments to #{job_class} must be native JSON types, " \
            "but #{offender.inspect} is a #{offender.class}. " \
            'See https://github.com/sidekiq/sidekiq/wiki/Best-Practices'
      case mode
      when :raise then raise ArgumentError, msg
      when :warn then Wurk.logger.warn(msg)
      end
    end

    JSON_NATIVE = ->(_val) {}

    # Dispatch table for the args walk, ported from Sidekiq (job_util.rb:80-111).
    # Keyed by `val.class` under `compare_by_identity`, so every node costs one
    # identity lookup + one call instead of the ladder of `Module#===` checks a
    # `case/when` compiles to — the entry node is always the args Array, which
    # sat behind six failing `===` probes.
    #
    # Identity lookup means a *subclass* of a JSON-native type misses the table
    # and falls to the default lambda, i.e. is reported unsafe: an
    # ActiveSupport::SafeBuffer arg raises where a bare String does not. That is
    # Sidekiq's behavior and the drop-in contract, not an oversight. Hash keys
    # are the one exception — they are checked with `is_a?`, so a String
    # subclass key is accepted, again matching Sidekiq.
    #
    # NaN and Infinity are Floats that JSON cannot write. Reported here they name
    # the job; let through, the push fails on the serializer's bare error.
    RECURSIVE_JSON_UNSAFE = { # rubocop:disable Style/MutableConstant -- frozen below, after the two setup calls
      Integer => JSON_NATIVE,
      Float => ->(val) { val unless val.finite? },
      TrueClass => JSON_NATIVE,
      FalseClass => JSON_NATIVE,
      NilClass => JSON_NATIVE,
      String => JSON_NATIVE,
      Array => lambda { |val|
        val.each do |e|
          bad = RECURSIVE_JSON_UNSAFE[e.class].call(e)
          return bad unless bad.nil?
        end
        nil
      },
      Hash => lambda { |val|
        val.each do |k, v|
          return k unless k.is_a?(String)

          bad = RECURSIVE_JSON_UNSAFE[v.class].call(v)
          return bad unless bad.nil?
        end
        nil
      }
    }
    RECURSIVE_JSON_UNSAFE.default = ->(val) { val }
    RECURSIVE_JSON_UNSAFE.compare_by_identity
    RECURSIVE_JSON_UNSAFE.freeze
    private_constant :JSON_NATIVE, :RECURSIVE_JSON_UNSAFE

    # Returns the first offending value, or nil when the tree is JSON-native.
    def json_unsafe(obj)
      RECURSIVE_JSON_UNSAFE[obj.class].call(obj)
    end
  end
end
