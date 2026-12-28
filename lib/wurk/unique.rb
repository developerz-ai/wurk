# frozen_string_literal: true

require 'json'
require 'digest'
require_relative 'middleware'
require_relative 'lua'

module Wurk
  # Sidekiq Enterprise unique jobs. Best-effort dedup at enqueue time keyed
  # by a SHA256 digest of `[class, queue, args]` (overridable via
  # `sidekiq_unique_context`; ActiveJob-wrapped payloads narrow to the wrapped
  # class + its arguments — see `active_job_context`). Three lock-release
  # strategies:
  #
  #   * `unique_until: :success` (default) — lock retained through retries;
  #     server middleware DELs it on successful perform. Surviving across
  #     a process crash is bounded by `unique_for` TTL.
  #   * `unique_until: :start` — server middleware DELs the lock right
  #     *before* invoking perform; a duplicate can be enqueued while the
  #     first is running.
  #
  # A job that dies *automatically* (retries exhausted / discarded) releases
  # its lock via a death handler; manual UI kills keep the lock until TTL
  # expiry (Ent wiki, Ent-Unique-Jobs).
  #
  # Wire-compat (§3.9): single-key Redis layout — `unique:<sha256>` STRING
  # holding the owning JID. Scheduled jobs extend the TTL by the delay so
  # the lock covers the entire wait+execution window (§3.4).
  #
  # This is the native replacement for the `sidekiq-unique-jobs` gem; see the
  # migration guide for the `lock:` → `unique_until:` translation table.
  #
  # @example Enable globally, then declare per worker
  #   Sidekiq::Enterprise.unique!   # activate the middleware once, at boot
  #
  #   class ChargeJob
  #     include Sidekiq::Job
  #     sidekiq_options unique_for: 10.minutes, unique_until: :success
  #
  #     # optional: customize the dedup key
  #     def self.sidekiq_unique_context(job)
  #       job["args"].first   # dedup on the first arg only
  #     end
  #   end
  #
  # Spec: docs/target/sidekiq-ent.md §3.
  module Unique
    KEY_PREFIX = 'unique:'
    DEFAULT_UNTIL = :success
    VALID_UNTIL = %i[success start].freeze

    # On a payload whose push took a lock: [pool, key], read by .release_refused.
    # An ivar, so it never reaches the job JSON.
    CLAIM_IVAR = :@wurk_unique_claim
    private_constant :CLAIM_IVAR

    # Class names that carry an ActiveJob payload as their single arg. The
    # canonical one Wurk writes is `Sidekiq::ActiveJob::Wrapper`; the others
    # appear in payloads enqueued by older Sidekiq/Rails versions still sitting
    # in Redis at gem-swap time.
    ACTIVE_JOB_WRAPPERS = [
      'Sidekiq::ActiveJob::Wrapper',
      'Wurk::ActiveJob::Wrapper',
      'ActiveJob::QueueAdapters::SidekiqAdapter::JobWrapper',
      'ActiveJob::QueueAdapters::WurkAdapter::JobWrapper'
    ].freeze

    # Raised at enqueue when a worker opts into both `unique_for:` and
    # `encrypt: true` (§3.8: mutually exclusive).
    class ConfigurationError < StandardError; end

    # Ent parity: a job that dies automatically releases its lock so a
    # duplicate can enqueue immediately. Manual API/UI kills keep the lock
    # until TTL expiry (Ent wiki, Ent-Unique-Jobs) — they reach death
    # handlers too (Sidekiq fires them on API kills), so we recognize the
    # synthesized kill exception and skip the release for it. Atomic
    # CAS-DEL via the shared Lua script mirrors ServerMiddleware#release.
    DEATH_HANDLER = lambda do |job, exception|
      next unless Wurk::Unique.enabled?
      next unless Wurk::Unique.coerce_ttl(job['unique_for'])
      next if exception.instance_of?(::RuntimeError) && exception.message == DeadSet::API_KILL_MESSAGE

      Wurk.redis do |conn|
        Wurk::Unique.lock_keys_for(job).each { |key| Wurk::Unique.release_if_owner(conn, key, job['jid']) }
      end
    end

    # Atomic compare-and-delete of a unique lock key. Two-command
    # GET-then-DEL is not a real CAS — the key can expire between the GET
    # and DEL, letting a fresh enqueue grab it, and the bare DEL would
    # then drop the new owner's lock. Routed through a single Lua script
    # (`Wurk::Lua::RELEASE_IF_OWNER`) shared by `ServerMiddleware#release`
    # (normal success/start release) and `DEATH_HANDLER` (automatic-death
    # release) so the two paths cannot drift.
    def self.release_if_owner(conn, key, jid)
      Wurk::Lua::Loader.eval_cached(conn, :release_if_owner, keys: [key], argv: [jid])
    end

    # `Sidekiq::Enterprise.unique!` flips this on. The middleware pair is
    # always loaded (so worker `sidekiq_options unique_for:` is a no-op
    # without `unique!`) — only when the flag is set does the client
    # middleware actually compute and SETNX the digest.
    @unknown_until = Set.new

    class << self
      def enabled?
        @enabled == true
      end

      # `config` selects the chains and death handlers, installed once each;
      # the enabled flag remains process-global, including for other configs
      # whose chains already carry the middleware.
      def enable!(config = Wurk.configuration)
        @enabled = true
        register_middleware!(config)
        true
      end

      # Test helper — not part of the public Sidekiq surface. Clears the
      # flag so per-test enable!/disable! does not leak across runs.
      def disable!
        @enabled = false
        nil
      end

      # Hands back the lock `payload`'s push took, for a push that was then
      # refused for good after the middleware chain: arguments that do not
      # serialize, a write Redis answered with an error, a `Batch#jobs` block that
      # raised before its flush. No job was written, and nothing else would release
      # the lock before its TTL. {Wurk::Client} calls it, and does not when the
      # outcome is unknown.
      #
      # Only a lock this push took: a re-push that found its own jid holding it
      # leaves it to the job still in its set. Never raises, the caller has the
      # push's own error to raise. Safe to call twice.
      def release_refused(payload)
        pool, key = payload.instance_variable_get(CLAIM_IVAR)
        return if key.nil?

        payload.remove_instance_variable(CLAIM_IVAR)
        release(pool, key, payload['jid'])
      end

      # The mode of a job whose `unique_until` is none of VALID_UNTIL, said once per
      # class: the option is on the class, and a line per job would bury the rest.
      def default_until(job, value)
        job_class = job['wrapped'] || job['class']
        if @unknown_until.add?(job_class)
          Wurk.logger&.warn do
            "#{job_class}: unique_until: #{value.inspect} is not :success or :start; using #{DEFAULT_UNTIL.inspect}"
          end
        end
        DEFAULT_UNTIL
      end

      # Compare-and-delete that reports a failure instead of raising it: the TTL
      # bounds a lock left behind.
      def release(pool, key, jid)
        pool.with { |conn| release_if_owner(conn, key, jid) }
      rescue StandardError => e
        Wurk.logger&.warn { "Wurk::Unique release failed: #{e.class}: #{e.message}" }
      end

      # Compute the lock key for an arbitrary `(queue, klass, args)` triple,
      # bypassing `sidekiq_unique_context`. Public so operators can compute
      # the key of a worker that uses the default context (docs §8).
      def lock_key(klass, queue, args)
        context = [klass.to_s, queue.to_s, args]
        "#{KEY_PREFIX}#{Digest::SHA256.hexdigest(JSON.dump(context))}"
      end

      # Compute the lock key from a job payload, honoring
      # `sidekiq_unique_context` when the worker class is loaded and
      # defines it.
      def lock_key_for(job)
        "#{KEY_PREFIX}#{digest_for(job)}"
      end

      # Every key the job's own lock can be under: a compare-and-delete by jid may ask
      # them all. One, except for a failed job on its `retry_queue`. The queue is part
      # of the default identity, and the lock is still under the queue it was pushed to.
      def lock_keys_for(job)
        keys = [lock_key_for(job)]
        return keys unless job['retry_count'] && job['queue'].to_s == job['retry_queue'].to_s

        keys << lock_key_for(job.merge('queue' => pushed_queue(job)))
        keys.uniq
      end

      # The identity digest on its own, without the `unique:` prefix.
      # {Wurk::Debounce} keys off the same digest under its own prefix, so a
      # class that narrows its identity via `sidekiq_unique_context` narrows
      # both policies through the one documented hook instead of growing a
      # second, near-identical one.
      def digest_for(job)
        Digest::SHA256.hexdigest(JSON.dump(unique_context(job)))
      end

      # Default: `[class, queue, args]`. Workers may override by defining
      # `self.sidekiq_unique_context(job)` returning any JSON-serializable
      # value (e.g. a subset of args). Spec §3.5. ActiveJob-wrapped payloads
      # get a narrowed default (see `active_job_context`) because their raw
      # args can never repeat.
      def unique_context(job)
        klass = resolve_class(job['class'])
        return klass.sidekiq_unique_context(job) if klass.respond_to?(:sidekiq_unique_context)

        active_job_context(job) || [job['class'], job['queue'], job['args']]
      end

      private

      # The payload of a retried job no longer says where it was pushed, but an ActiveJob's
      # argument does. For any other it is taken to be the class's own queue, so the lock
      # of a job pushed elsewhere with `set(queue:)` waits for its TTL.
      def pushed_queue(job)
        data = active_job_data(job)
        return data['queue_name'] if data

        klass = resolve_class(job['class'])
        options = klass.respond_to?(:get_sidekiq_options) ? klass.get_sidekiq_options : Wurk.default_job_options
        (options['queue'] || 'default').to_s
      end

      # An ActiveJob payload's args are `[job.serialize]`, and that hash
      # carries a fresh `job_id` plus an `enqueued_at` timestamp on every
      # push — digesting it verbatim produces a new key every time, so
      # nothing is ever deduped. Identity is therefore narrowed to the two
      # fields that describe *which* job this is:
      #
      #   * `job_class`  — the real worker; the wire `class` is only the wrapper.
      #   * `arguments`  — the serialized perform args.
      #
      # Everything else in the serialized hash is per-push state, not
      # identity: `job_id`/`provider_job_id` (fresh per push), `enqueued_at`
      # and `scheduled_at` (timestamps), `executions`/`exception_executions`
      # (retry counters, so a retry re-push would otherwise miss its own
      # lock), `priority`, `locale` and `timezone` (ambient request state —
      # the same logical job enqueued from a different locale is still the
      # same job). `queue_name` is dropped as redundant: the wire-level
      # `job["queue"]` it was copied into is already in the context, keeping
      # the "queue is part of the key" rule identical to the plain path.
      #
      # The wrapper class name stays in the context so an ActiveJob and a
      # plain worker of the same name and args can't collide on one lock.
      def active_job_context(job)
        data = active_job_data(job)
        [job['class'], job['queue'], data['job_class'], data['arguments']] if data
      end

      def active_job_data(job)
        return nil unless ACTIVE_JOB_WRAPPERS.include?(job['class'].to_s)

        data = job['args']
        data = data.first if data.is_a?(::Array) && data.size == 1
        data if data.is_a?(::Hash) && data.key?('job_class') && data.key?('arguments')
      end

      def resolve_class(name)
        return nil if name.nil? || name.to_s.empty?

        ::Object.const_get(name.to_s)
      rescue ::NameError
        nil
      end

      def register_middleware!(config)
        client_chain = config.client_middleware
        server_chain = config.server_middleware
        client_chain.add(ClientMiddleware) unless client_chain.exists?(ClientMiddleware)
        server_chain.add(ServerMiddleware) unless server_chain.exists?(ServerMiddleware)
        handlers = config.death_handlers
        handlers << DEATH_HANDLER unless handlers.include?(DEATH_HANDLER)
      end
    end

    # Coerce `unique_for` to a numeric seconds value. Accepts Integer,
    # Numeric, ActiveSupport::Duration (any `to_i`-respondent), a numeric
    # String, or `false` (skip). Returns nil when uniqueness should be skipped.
    #
    # The String is what every reader after the push sees for a Duration:
    # JSON.generate writes `5.minutes` as "300", in Sidekiq as here, so the
    # server middleware and the death handler get "300" back off the queue.
    # Refusing it left every `unique_for: 5.minutes` lock held until its TTL
    # (reported by an adopter).
    def self.coerce_ttl(value)
      return nil if value.nil? || value == false
      # `.to_i`, not `value`: ActiveSupport::Duration overrides `is_a?(Integer)`
      # to return true (it delegates to its underlying value), so `1.hour` passes
      # this guard — returning the raw Duration handed redis-client a non-Integer
      # EX arg and raised TypeError at enqueue (#253).
      return value.to_i if value.is_a?(Integer) && value.positive?
      return value.to_i if value.is_a?(Numeric)
      return value.to_f.to_i if value.is_a?(String) && value.match?(NUMERIC_TTL)
      return value.to_i if duration_like?(value)

      nil
    end

    # Duration#to_s: "300" for `5.minutes`, "90.0" for `1.5.minutes`.
    NUMERIC_TTL = /\A\d+(?:\.\d+)?\z/

    def self.duration_like?(value)
      return false unless value.respond_to?(:to_i)

      value.respond_to?(:since) || value.class.name.to_s.include?('Duration')
    end

    # ------------------------------------------------------------------
    # Introspection — `Sidekiq::Enterprise::Unique.locked?`
    # ------------------------------------------------------------------

    # @return [String, nil] owning jid, or nil when the lock is free.
    def self.locked?(queue_or_klass, klass_or_args = nil, args = nil)
      queue, klass, payload = normalize_locked_args(queue_or_klass, klass_or_args, args)
      # Routed through lock_key_for, not lock_key: the probe must honor
      # `sidekiq_unique_context` (and the ActiveJob default) or it reports
      # "free" for every worker that customizes its digest.
      key = lock_key_for('class' => klass.to_s, 'queue' => queue.to_s, 'args' => payload)
      Wurk.redis { |c| c.call('GET', key) }
    end

    # Accepts either `(klass, args)` or `(queue, klass, args)`. Without a
    # queue the default Wurk job queue is assumed — matches the Sidekiq
    # Ent docs §3.6.
    def self.normalize_locked_args(first, second, third)
      if third.nil?
        [Wurk.default_job_options['queue'] || 'default', first, Array(second)]
      else
        [first.to_s, second, Array(third)]
      end
    end
    private_class_method :normalize_locked_args

    # ------------------------------------------------------------------
    # Client middleware — SETNX lock at push time.
    # ------------------------------------------------------------------
    #
    # Drops the duplicate by returning nil from the chain (Wurk::Client
    # treats nil as "halted"; the caller's `perform_async` returns nil
    # JID). Logs the holder JID for debuggability.
    class ClientMiddleware
      include Wurk::Middleware::ClientMiddleware

      def call(_worker, job, _queue, redis_pool, &)
        return yield unless Wurk::Unique.enabled?

        ttl = effective_ttl(job)
        return yield if ttl.nil?

        reject_encrypted!(job)
        acquire_or_drop(redis_pool, job, Wurk::Unique.lock_key_for(job), ttl, &)
      end

      private

      # §3.8: unique + encryption are mutually exclusive. Both features append
      # to the same client chain, so whether the digest sees plaintext args or
      # a random-IV envelope depended purely on which initializer ran first —
      # and in the envelope case uniqueness silently never matched again.
      # Failing the push is the only outcome that is identical in both
      # orderings and impossible to miss. The check is per job, so the two
      # features still coexist fine on *different* workers.
      def reject_encrypted!(job)
        return unless job['encrypt']
        return unless defined?(Wurk::Encryption) && Wurk::Encryption.enabled?

        raise Wurk::Unique::ConfigurationError,
              "#{job['class']} sets both `unique_for` and `encrypt: true`, which cannot work: " \
              'encryption rewrites the last argument with a fresh IV on every push, so the ' \
              'unique digest never repeats. Drop one of the two options on this worker.'
      end

      # Add `at - now` delay to the base TTL so a scheduled job's lock
      # spans the wait + execution window (§3.4). Returns nil when the
      # job opts out (`unique_for: false` / missing).
      def effective_ttl(job)
        base = Wurk::Unique.coerce_ttl(job['unique_for'])
        return nil if base.nil?
        return base unless job['at']

        delay = (job['at'].to_f - ::Time.now.to_f).ceil
        delay.positive? ? base + delay : base
      end

      def acquire_or_drop(pool, job, key, ttl, &)
        case claim(pool, job, key, ttl)
        when :acquired then push_or_release(pool, job, key, &)
        when :held then yield
        end
      end

      # :acquired when this push took the lock, :held when it needs none (the job's
      # own jid holds it, or the job was accepted before), nil for a duplicate.
      def claim(pool, job, key, ttl)
        pool.with do |conn|
          next :acquired if conn.call('SET', key, job['jid'], 'NX', 'EX', ttl) == 'OK'

          holder = conn.call('GET', key)
          # The job's own jid holding the lock is a re-push, not a duplicate:
          # scheduled/retry promotion re-runs this chain while the
          # enqueue-time lock is still live (§3.4/§3.7) — dropping here would
          # silently lose the job.
          next :held if holder == job['jid']
          # nil holder: the lock expired between the failed SET NX and the
          # GET — re-acquire instead of dropping.
          next :acquired if holder.nil? && conn.call('SET', key, job['jid'], 'NX', 'EX', ttl) == 'OK'
          # Someone else holds it, and this job was accepted before: it lost its
          # lock while it waited (`unique_until: :start`, a TTL shorter than the
          # wait). Uniqueness refuses a second enqueue, not a job whose caller
          # already has a jid. It runs without a lock, and releases none: the
          # compare-and-delete is by jid.
          next :held if JobUtil.repushed?(job)

          log_duplicate(job, holder)
          nil
        end
      end

      # The lock is taken before the rest of the chain runs. When a later
      # middleware halts the push or raises, no job exists to release it, and
      # every enqueue of the same args would be dropped as a duplicate until
      # the TTL. Only a lock this call took is handed back: a re-push finding
      # its own jid leaves the original enqueue's lock alone. The claim stays on
      # the payload for a refusal that comes after the chain (.release_refused).
      def push_or_release(pool, job, key)
        job.instance_variable_set(CLAIM_IVAR, [pool, key])
        pushed = yield
      ensure
        Wurk::Unique.release_refused(job) unless pushed
      end

      def log_duplicate(job, holder)
        return unless Wurk.logger

        msg = "Wurk::Unique: duplicate #{job['class']} dropped " \
              "(jid=#{job['jid']} blocked by jid=#{holder || '?'})"
        Wurk.logger.info { msg }
      end
    end

    # ------------------------------------------------------------------
    # Server middleware — release lock per `unique_until` strategy.
    # ------------------------------------------------------------------
    #
    # `:start`   → DEL before perform. Lock-after-this-point not held; a
    #              duplicate can be re-enqueued while the first runs.
    # `:success` → DEL only on successful return. Retries keep the lock.
    #              Spec §3.7: a raise during perform leaves the lock so
    #              the retry can proceed; the TTL bounds the worst case.
    class ServerMiddleware
      include Wurk::Middleware::ServerMiddleware

      def call(_worker, job, _queue)
        return yield unless Wurk::Unique.enabled? && Wurk::Unique.coerce_ttl(job['unique_for'])

        mode = unique_until(job)
        keys = Wurk::Unique.lock_keys_for(job)

        if mode == :start
          release(keys, job['jid'])
          yield
        else
          result = yield
          release(keys, job['jid'])
          result
        end
      end

      private

      # Honor `unique_until: :start | :success`, fall back to default. The value comes
      # from the job JSON, so it may be anything JSON can hold.
      def unique_until(job)
        raw = job['unique_until']
        return DEFAULT_UNTIL if raw.nil?

        VALID_UNTIL.find { |mode| mode.to_s == raw.to_s } || Wurk::Unique.default_until(job, raw)
      end

      # Atomic CAS-DEL: only drop the key if the owning JID still matches
      # ours. Prevents a long-overdue retry from releasing a fresh lock
      # held by a re-enqueued duplicate after the original TTL expired.
      # Shares the Lua script with `DEATH_HANDLER` so both release paths
      # have identical semantics.
      def release(keys, jid) = keys.each { |key| Wurk::Unique.release(redis_pool, key, jid) }
    end
  end
end
