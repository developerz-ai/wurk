# frozen_string_literal: true

require 'etc'

require_relative 'component'
require_relative 'fetcher/oom_drain'
require_relative 'heartbeat/memory_step'
require_relative 'keys'
require_relative 'lua'
require_relative 'processor'
require_relative 'queue_slot'

module Wurk
  # Single-purpose owner of the Redis-side process heartbeat. Lifted out of
  # Wurk::Launcher so the launcher can stay focused on lifecycle and so the
  # heartbeat schema lives in one place readers can grep for.
  #
  # Each beat is two pipelined round-trips. The identity write:
  #   SADD   processes <identity>
  #   HSET   <identity>          info concurrency busy beat quiet rss rtt_us
  #   EXPIRE <identity>          60
  #   UNLINK <identity>:work
  #   HSET   <identity>:work     <tid> <json> ...    (only if WORK_STATE non-empty)
  #   EXPIRE <identity>:work     60                  (only if WORK_STATE non-empty)
  #   EVALSHA refresh_slots      <held slots>        (only if QueueSlot::HELD non-empty)
  # then the signal drain:
  #   RPOP   <identity>-signals  BEAT_PAUSE
  # Two rather than one because only the first is safe to replay — see
  # #pipelined_beat and #drain_signals.
  #
  # The work hash is UNLINK-then-rewritten on every beat — a dropped beat
  # momentarily empties it, and ProcessSet#cleanup compensates by SREM-ing
  # identities whose `info` field has expired.
  #
  # Heartbeat owns only the wire. Signals queued by the dashboard are pulled
  # out of the pipelined results and returned to the caller for dispatch —
  # TSTP/TERM semantics live in Launcher.
  #
  # `:heartbeat` fires once on the first successful beat and again after any
  # network partition (rearmed when beat! rescues). `:beat` fires every tick.
  #
  # Spec: docs/target/sidekiq-free.md §12 (Launcher#❤️).
  class Heartbeat # rubocop:disable Metrics/ClassLength
    include Component

    # Cadence in seconds. Key TTL is 60s — a process is dead after ~6 misses.
    BEAT_PAUSE = 10
    TTL_SECONDS = 60

    # The machine a container runs on, which its hostname (the pod's name)
    # does not say. Set from the downward API (`spec.nodeName`); nil when unset,
    # as on a bare host, where the hostname already is the machine.
    NODE_NAME_ENV = %w[WURK_NODE_NAME K8S_NODE_NAME NODE_NAME].freeze
    NODE_ZONE_ENV = %w[WURK_NODE_ZONE].freeze

    OOM_REFRESH_SLOTS = "#{Fetcher::OomDrain::HEADER}#{Lua::SCRIPTS.fetch(:refresh_slots)}".freeze

    # KEYS = [processes, identity, work], ARGV = [info_json, beat, ttl_seconds, tid, work_json, ...]
    OOM_BEAT = <<~LUA.freeze
      #{Fetcher::OomDrain::HEADER}if redis.call('EXISTS', KEYS[2]) == 0 then
        redis.call('HSET', KEYS[2], 'info', ARGV[1])
        redis.call('SADD', KEYS[1], KEYS[2])
      end
      redis.call('HSET', KEYS[2], 'beat', ARGV[2])
      redis.call('EXPIRE', KEYS[2], ARGV[3])
      redis.call('UNLINK', KEYS[3])
      for i = 4, #ARGV, 2 do
        redis.call('HSET', KEYS[3], ARGV[i], ARGV[i + 1])
      end
      redis.call('EXPIRE', KEYS[3], ARGV[3])
      return 1
    LUA
    FALLBACK_PAGE_SIZE = 4096

    # statm counts pages, and a page is not 4 KB everywhere: arm64 kernels
    # commonly run 16 KB or 64 KB pages, where a hard-coded ×4 under-reports
    # RSS by 4–16×.
    def self.page_size(etc = Etc)
      size = etc.sysconf(Etc::SC_PAGESIZE)
      size.is_a?(Integer) && size.positive? ? size : FALLBACK_PAGE_SIZE
    # NotImplementedError (a ScriptError) is what Etc raises without sysconf.
    rescue StandardError, NotImplementedError
      FALLBACK_PAGE_SIZE
    end

    PAGE_SIZE = page_size

    # Resident KB from a /proc/<pid>/statm line (field 1 is resident pages).
    # Shared with Swarm, which reads its children's statm to recycle bloat.
    def self.statm_rss_kb(statm)
      statm.split[1].to_i * PAGE_SIZE / 1024
    end

    # Sum of `fields` (kB) in /proc/<pid>/smaps_rollup; nil when none is
    # there. Raises SystemCallError when the file cannot be read. Shared with
    # Swarm::MemoryWatch and Metrics::Prometheus.
    def self.smaps_kb(pid, fields, proc_root: '/proc')
      total = nil
      ::File.foreach("#{proc_root}/#{pid}/smaps_rollup") do |line|
        name, value = line.split(':', 2)
        total = total.to_i + value.to_i if value && fields.include?(name)
      end
      total
    end

    attr_reader :identity, :rtt_us, :last_beat_at

    # `quiet:` is a callable so Launcher can keep ownership of its `@done`
    # flag without an awkward setter contract.
    def initialize(identity:, config:, started_at: nil, embedded: false, quiet: nil)
      @identity = identity
      @config = config
      @started_at = started_at || Time.now.to_f
      @embedded = embedded
      @quiet_proc = quiet || -> { false }
      @first_heartbeat = true
      @rtt_us = 0
      @known_queues = []
      @rss_kb = 0
      @memory_step = MemoryStep.new(config)
    end

    # Pipelined beat. Returns the drained signals as Array<String> on
    # success, or nil if Redis raised — the next successful beat refires
    # `:heartbeat` so partition recovery is observable.
    def beat!
      work, started = Processor::WORK_STATE.snapshot
      sigs, @rtt_us = pipelined_beat(work)
      @last_beat_at = Time.now.to_f
      if @first_heartbeat
        @first_heartbeat = false
        fire_event(:heartbeat)
      end
      fire_event(:beat, oneshot: false)
      emit_statsd_gauges
      watch_memory(work, started)
      sigs
    rescue StandardError => e
      @first_heartbeat = true
      handle_exception(e, { context: 'heartbeat' })
      nil
    end

    # Best-effort teardown. SREM removes us from the live list; UNLINK
    # drops the identity hash and its work mirror. Idempotent: if Redis
    # is down the next process boot's ProcessSet#cleanup prunes us.
    def stop!
      redis do |conn|
        conn.pipelined do |pipe|
          pipe.call('SREM', Keys::PROCESSES, @identity)
          pipe.call('UNLINK', @identity, "#{@identity}:work")
        end
      end
    rescue StandardError
      nil
    end

    private

    # Every command in #write_beat converges on the state this snapshot
    # describes however many times it lands, so the beat claims apply-safety and
    # rides out a blip the way it did before the pool started splitting replay
    # by it. `rtt_us` measures this write alone — the signal drain that follows
    # is a separate checkout and deliberately not part of the gauge.
    # Wrapped in `pipelined_eval` rather than a bare `pipelined` because the
    # slot refresh below is an EVALSHA, and a pipelined one surfaces NOSCRIPT
    # only when the pipeline finalizes — a flushed script cache would otherwise
    # cost this process every beat until some other caller reloaded the script.
    # A beat that refreshes nothing queues no EVALSHA and so cannot reach the
    # recovery arm at all: for an install that caps no queue this is the same
    # single pipeline it was.
    def pipelined_beat(work_snapshot)
      t0 = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :microsecond)
      redis(idempotent: true) do |conn|
        Wurk::Lua::Loader.pipelined_eval(conn) { |pipe, eval_method| write_beat(pipe, work_snapshot, eval_method) }
      rescue RedisClient::OutOfMemoryError => e
        beat_at_maxmemory(conn, e, work_snapshot)
      end
      rtt = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC, :microsecond) - t0
      [drain_signals, rtt]
    end

    # At maxmemory the beat's HSET and SADD are refused. A worker with every thread
    # in a long job claims nothing, so nothing else proves it alive: its `beat`
    # would stand still and Swarm::Liveness would TERM it, just when the fleet has
    # to stay up. Its global-concurrency holds would lapse the same way, and the
    # cap then over-admit. Shebang scripts, so by EVAL for the reason
    # Fetcher::OomDrain gives. A server refusing one raises the original OOM, the
    # failure without this.
    def beat_at_maxmemory(conn, error, work_snapshot = {})
      work = work_snapshot.flat_map { |tid, hash| [tid.to_s, Wurk.dump_json(hash)] }
      conn.call('EVAL', OOM_BEAT, 3, Keys::PROCESSES, @identity, "#{@identity}:work",
                info_json, Time.now.to_f.to_s, TTL_SECONDS, *work)
      refresh_holds_at_maxmemory(conn)
    rescue RedisClient::ConnectionError
      raise
    rescue RedisClient::CommandError
      raise error
    end

    def refresh_holds_at_maxmemory(conn)
      held = QueueSlot::HELD.snapshot
      return if held.empty?

      conn.call('EVAL', OOM_REFRESH_SLOTS, held.size, *held.values, QueueSlot::TTL_SECONDS, *held.keys)
    end

    def write_beat(pipe, work_snapshot, eval_method = :eval_cached)
      pipe.call('SADD', Keys::PROCESSES, @identity)
      pipe.call('HSET', @identity, *beat_hash_args(work_snapshot.size))
      pipe.call('EXPIRE', @identity, TTL_SECONDS)
      write_work_hash(pipe, work_snapshot)
      # Global-concurrency holds ride the beat instead of a timer of their own:
      # a hold expires so a killed holder's capacity comes back on its own, and
      # the beat is the statement "still alive" this process already makes every
      # BEAT_PAUSE seconds. Nothing held → nothing queued, so the cost to a
      # process that caps nothing is one Hash read per beat.
      QueueSlot.refresh_in(pipe, eval_method)
    end

    def beat_hash_args(busy)
      [
        'info', info_json,
        'concurrency', total_concurrency.to_s,
        'busy', busy.to_s,
        'beat', Time.now.to_f.to_s,
        'quiet', @quiet_proc.call.to_s,
        'rss', (@rss_kb = memory_usage_kb).to_s,
        'rtt_us', @rtt_us.to_s
      ]
    end

    def write_work_hash(pipe, work_snapshot)
      work_key = "#{@identity}:work"
      return pipe.call('UNLINK', work_key) if work_snapshot.empty?

      args = work_snapshot.flat_map { |tid, hash| [tid.to_s, Wurk.dump_json(hash)] }
      # In a transaction because UNLINK is allowed at maxmemory and HSET is not: on
      # its own that erased the mirror of jobs still running. On Redis and Valkey a
      # refused queued command aborts the EXEC, so the old mirror stays. Dragonfly
      # does not abort, so there the mirror is still erased, as it always was.
      pipe.call('MULTI')
      pipe.call('UNLINK', work_key)
      pipe.call('HSET', work_key, *args)
      pipe.call('EXPIRE', work_key, TTL_SECONDS)
      pipe.call('EXEC')
    end

    # Its own checkout, and never an idempotent one: RPOP is destructive and
    # carries its result in the reply, so a replay after a lost reply discards
    # whatever the first attempt already popped — and a discarded entry is a
    # dashboard TERM or TSTP this process never acts on. The pool never
    # replays it; redis-client's own single re-send on a dropped socket
    # (RedisPool::DEFAULT_RECONNECT_ATTEMPTS) still can, and an entry popped by
    # the lost first attempt is a signal this process never acts on — the same
    # exposure Sidekiq has. Fused into the beat pipeline it would have dragged
    # those writes down to the same no-replay default, or worse, invited a
    # later sweep to claim the RPOPs alongside them. Runs after the beat so a signal only leaves Redis once the write
    # that reports us alive has landed.
    #
    # RPOP because ProcessSet::Process#signal LPUSHes: signals run in the
    # order they were sent (Sidekiq's launcher pops the same end), and a counted
    # RPOP returns them in the order it pops them. One entry per second of
    # cadence so a flood of queued signals can't stall the beat; anything newer
    # drains on the next beat. One counted command, where it used to be
    # BEAT_PAUSE single pops in a pipeline: the same round trip and the same
    # entries, a tenth of the commands. Nil, not an empty Array, when the list
    # is missing.
    def drain_signals
      redis { |conn| conn.call('RPOP', "#{@identity}-signals", BEAT_PAUSE) } || []
    end

    # Every `info` field is fixed once the config is frozen (Launcher#boot
    # freezes it before the first beat), so the JSON is built once rather than
    # re-dumped every beat. Same bytes as #info_hash dumped fresh, field order
    # included: ProcessSet, the dashboard and Sidekiq Web parse it.
    def info_json
      return Wurk.dump_json(info_hash) unless @config.frozen?

      @info_json ||= Wurk.dump_json(info_hash).freeze
    end

    # The hostname is read once per Heartbeat, like the identity it is paired
    # with, rather than a gethostname syscall every beat.
    def info_hash
      caps = @config.capsules.each_value
      {
        'hostname' => (@hostname ||= hostname),
        'started_at' => @started_at,
        'pid' => ::Process.pid,
        'tag' => @config[:tag] || default_tag,
        'concurrency' => total_concurrency,
        'capsules' => capsules_info,
        'queues' => caps.flat_map(&:queues).uniq,
        'weights' => caps.map(&:weights),
        'labels' => Array(@config[:labels]),
        'identity' => @identity,
        'version' => Wurk::VERSION,
        'embedded' => @embedded
      }.merge(host_facts)
    end

    # Static hardware facts for the Busy page's per-host grouping. Additive
    # `info` fields only — Sidekiq Web ignores keys it doesn't know, so the
    # drop-in wire contract holds. Best-effort: nil/0 when the platform has
    # no readable source (the dashboard renders a dash).
    #
    # `node` and `node_zone` name the Kubernetes node (and its zone) a pod
    # runs on, from env; nil elsewhere.
    #
    # `cores` and `memory_total_kb` are the machine's, which inside a
    # container is the node's. `cpu_limit` (CPUs, may be fractional) and
    # `memory_limit_kb` are the cgroup's caps, nil when nothing caps tighter
    # than the machine — what the process can actually use. Read once, like
    # the rest: the info JSON is cached per process, and an in-place pod
    # resize shows from the next restart, as it reaches the swarm size.
    def host_facts
      @host_facts ||= begin
        total_kb = memory_total_kb
        host_cores = cores
        {
          'cpu_model' => cpu_model,
          'cores' => host_cores,
          'memory_total_kb' => total_kb,
          'cpu_limit' => cpu_limit(host_cores),
          'memory_limit_kb' => memory_limit_kb(total_kb),
          'node' => node_env(NODE_NAME_ENV),
          'node_zone' => node_env(NODE_ZONE_ENV)
        }
      end
    end

    def node_env(names, env = ENV)
      names.each do |name|
        value = env[name].to_s.strip
        return value unless value.empty?
      end
      nil
    end

    def cpu_limit(host_cores, **cgroup)
      quota = CpuCount.quota(**cgroup)
      return nil if quota.nil? || (host_cores && quota >= host_cores)

      # 4 places: the smallest quota the kernel takes, 1ms per 1s, is 0.001.
      quota.to_f.round(4)
    rescue StandardError
      nil
    end

    def memory_limit_kb(total_kb, **cgroup)
      bytes = MemoryLimit.detect(**cgroup)
      return nil if bytes.nil?

      kb = bytes / 1024
      kb if total_kb.to_i <= 0 || kb < total_kb
    rescue StandardError
      nil
    end

    def cores(etc = Etc)
      etc.nprocessors
    # NotImplementedError is a ScriptError, outside StandardError — and it's
    # exactly what Etc raises on platforms without sysconf.
    rescue StandardError, NotImplementedError
      nil
    end

    def cpu_model
      if ::File.exist?('/proc/cpuinfo')
        line = ::File.open('/proc/cpuinfo') { |f| f.find { |l| l.start_with?('model name') } }
        line.nil? ? nil : line.split(':', 2).last&.strip
      else
        model = `sysctl -n machdep.cpu.brand_string 2>/dev/null`.strip
        model.empty? ? nil : model
      end
    rescue StandardError
      nil
    end

    def memory_total_kb
      if ::File.exist?('/proc/meminfo')
        line = ::File.open('/proc/meminfo') { |f| f.find { |l| l.start_with?('MemTotal') } }
        line.to_s[/\d+/].to_i
      else
        `sysctl -n hw.memsize 2>/dev/null`.to_i / 1024
      end
    rescue StandardError
      0
    end

    def capsules_info
      @config.capsules.transform_values do |cap|
        { 'concurrency' => cap.concurrency, 'mode' => cap.mode.to_s, 'weights' => cap.weights }
      end
    end

    def total_concurrency
      @config.capsules.each_value.sum(&:concurrency)
    end

    # Best-effort statsd snapshot per beat. Emits `sidekiq.busy` (this
    # process's in-flight job count) and `sidekiq.queue.size` (per queue
    # LLEN). Tagged with `process:<identity>`. `queue.size` is a cluster
    # value, so only the leader sends it: every process LLEN-ing every queue
    # each beat cost O(processes x queues) commands fleet-wide for one number
    # per queue. `max` across the process tag still reads it. So the leader also
    # reports the queues only other processes serve (#emit_queue_sizes). No-op when
    # `config.dogstatsd` is unset (Statsd.gauge short-circuits on nil
    # client) so the LLEN pipeline is also skipped.
    # Spec hint: docs/target/sidekiq-ent.md §5.2 names (`busy`, `queue.size`).
    def emit_statsd_gauges
      return unless Wurk::Metrics::Statsd.client

      busy = Processor::WORK_STATE.size
      Wurk::Metrics::Statsd.gauge('busy', busy, tags: ["process:#{@identity}"])
      emit_queue_sizes if leader?
    rescue StandardError => e
      handle_exception(e, { context: 'heartbeat metrics' })
    end

    # The names in the `queues` set ride along with the sizes and are used on the
    # next beat: a queue this process does not serve is one beat late, and the
    # emission stays at one round trip.
    def emit_queue_sizes
      queues = @config.capsules.each_value.flat_map(&:queues) | @known_queues
      *sizes, @known_queues = redis do |conn|
        conn.pipelined do |pipe|
          queues.each { |q| pipe.call('LLEN', "queue:#{q}") }
          pipe.call('SMEMBERS', Keys::QUEUES_SET)
        end
      end
      queues.zip(sizes).each do |queue, size|
        Wurk::Metrics::Statsd.gauge(
          'queue.size', size,
          tags: ["queue:#{queue}", "process:#{@identity}"]
        )
      end
    end

    # After the write, on the figure that write sampled. Rescued on its own: a raise
    # here would lose the signals the beat has already popped.
    def watch_memory(work, started)
      @memory_step.observe(@rss_kb, work, started)
    rescue StandardError => e
      handle_exception(e, { context: 'heartbeat memory' })
    end

    # Linux first via /proc/self/statm[1] (resident pages × page size);
    # `ps` fallback for macOS/BSD test runners. Zero on failure — the
    # dashboard shows "—" rather than crashing.
    def memory_usage_kb
      if ::File.exist?('/proc/self/statm')
        Heartbeat.statm_rss_kb(::File.read('/proc/self/statm'))
      else
        `ps -o rss= -p #{::Process.pid}`.to_i
      end
    rescue StandardError
      0
    end
  end
end
