# frozen_string_literal: true

require 'logger'
require 'wurk'
require 'wurk/metrics/prometheus'
require_relative 'support'

# What five reads and one list cost as the data behind them grows. Each once
# grew with something it did not need to: the queues that were empty, the fleet's
# whole `info` on every scrape, a month of closed metrics buckets on every poll,
# the locks ahead of an orphan, the jobs a unique lock had ever run.
#
# Counts only, no rates. Besides round trips and commands (Tally) two rows need
# another measure: the bytes of the replies, summed client-side, and the commands
# the server runs inside a script, from `INFO commandstats`, which is server-wide,
# so point REDIS_URL at a private server.
#
#   eval "$(bin/redis env algobench)"
#   bundle exec ruby -Ilib bench/algo/scaling.rb
#
# Dedicated logical DB (default 13), FLUSHDB'd before and after. Never DB 0.
module Scaling
  # redis-client middleware: the bytes of every string a reply held.
  module ReplyBytes
    @total = 0

    class << self
      attr_accessor :total

      def of(reply)
        case reply
        when String then reply.bytesize
        when Array then reply.sum { |item| of(item) }
        when Hash then of(reply.to_a)
        else 0
        end
      end
    end

    def call(command, config) = super.tap { |reply| ReplyBytes.total += ReplyBytes.of(reply) }
    def call_pipelined(commands, config) = super.tap { |replies| ReplyBytes.total += ReplyBytes.of(replies) }
  end

  module_function

  def redis(*) = Wurk.redis { |c| c.call(*) }

  def reply_bytes
    before = ReplyBytes.total
    yield
    ReplyBytes.total - before
  end

  # Calls of the commands `names` the server ran for the block, scripts included.
  def server_calls(*names)
    calls = lambda do
      stats = redis('INFO', 'commandstats')
      names.sum { |name| stats[/^cmdstat_#{name}:calls=(\d+)/, 1].to_i }
    end
    before = calls.call
    yield
    calls.call - before
  end

  # One non-blocking pass over `count` queues that are all empty.
  def empty_fetch(count)
    config = Wurk::Configuration.new
    config.logger = Logger.new(IO::NULL)
    config.redis = AlgoBench.redis_options('13')
    config.queues = Array.new(count) { |i| "scaling-#{i}" }
    config.default_capsule.prepare!
    fetcher = config.default_capsule.fetcher
    server_calls('lmove', 'exists') { fetcher.send(:claim_rest, fetcher.queues_cmd) }
  ensure
    config.reset_redis_pools!
  end

  def fleet(processes, queues)
    names = Array.new(queues) { |i| "team-#{i}-background" }
    rows = Array.new(processes) do |i|
      id = "worker-#{i}:1:#{format('%012x', i)}"
      info = Wurk.dump_json('hostname' => "worker-#{i}", 'started_at' => 1_766_000_000.5 + i, 'pid' => 1,
                            'concurrency' => 5, 'queues' => names, 'weights' => [names.to_h { |name| [name, 1] }],
                            'identity' => id)
      [['SADD', Wurk::Keys::PROCESSES, id],
       ['HSET', id, 'info', info, 'busy', '0', 'concurrency', '5', 'beat', '1766000000.5', 'rss', '1',
        'quiet', 'false']]
    end
    AlgoBench.seed(Wurk.redis_pool, rows.flatten(1) << ['SADD', Wurk::Keys::QUEUES_SET, *names])
  end

  def month_of_metrics(classes, now)
    fields = Array.new(classes) { |i| ["Job#{i}|p", 5, "Job#{i}|f", 1, "Job#{i}|ms", 100] }.flatten
    rows = Array.new(4_320) { |back| ['HSET', Wurk::Metrics::History.ten_minute_key(now - (back * 600)), *fields] }
    AlgoBench.seed(Wurk.redis_pool, rows, slice: 200)
  end

  # `held` locks of jobs in the retry set, all older than `orphans` locks of none.
  def locks(held, orphans)
    old = Time.now.to_f - 86_400
    rows = Array.new(held + orphans) do |i|
      digest = "uniquejobs:#{format('%032x', i)}"
      [['ZADD', Wurk::UniqueJobs::DIGESTS, old + i, digest], ['HSET', "#{digest}:LOCKED", "jid#{i}", old.to_s],
       (['ZADD', 'retry', Time.now.to_f + 60, Wurk.dump_json('jid' => "jid#{i}", 'lock_digest' => digest)] if i < held)]
    end
    AlgoBench.seed(Wurk.redis_pool, rows.flatten(1).compact)
  end

  # Entries left in QUEUED by `runs` jobs that took and released one lock.
  def wake_signals(runs, limit)
    digest = 'uniquejobs:scaling'
    runs.times do |i|
      item = { 'jid' => "run#{i}", 'lock_digest' => digest, 'lock' => 'until_executed', 'lock_limit' => limit }
      Wurk::UniqueJobs::Locksmith.new(item).lock
      Wurk::UniqueJobs::Locksmith.new(item).unlock
    end
    redis('LLEN', "#{digest}:QUEUED")
  end

  def replace_miss
    AlgoBench.count do
      item = { 'queue' => 'scaling', 'lock_digest' => 'uniquejobs:nobody' }
      Wurk::UniqueJobs::OnConflict::Replace.new(item).send(:delete_job_by_digest)
    end
  end
end

config = Wurk.configuration
config.logger = Logger.new(IO::NULL)
config.redis = AlgoBench.redis_options('13').merge(middlewares: [AlgoBench::Tally, Scaling::ReplyBytes])
pool = AlgoBench.check_pool!(config.redis_pool)
# As a swarm child does at boot. On a server that has never seen a script, its first call
# costs two more round trips, once; the budgets are for every call after that.
pool.with { |c| Wurk::Lua::Loader.script_load_all(c) }
flush = -> { pool.with { |c| c.call('FLUSHDB') } }

flush.call
begin
  puts "wurk scaling — counts per operation\n\n"

  # 16 queues go to the script and are tried one by one; past that, one EXISTS a run of 16.
  AlgoBench.budget!('empty fetch, 17 queues (server commands)', Scaling.empty_fetch(17), 16)
  AlgoBench.budget!('empty fetch, 101 queues (server commands)', Scaling.empty_fetch(101), 7)
  AlgoBench.budget!('empty fetch, 1001 queues (server commands)', Scaling.empty_fetch(1_001), 63)

  Scaling.fleet(100, 50)
  scrape = -> { Wurk::Metrics::Prometheus.new(config, ttl: 0).snapshot.ok || abort('the scrape could not read Redis') }
  scrape.call
  AlgoBench.budget!('repeat scrape, 100 processes x 50 queues (reply bytes)', Scaling.reply_bytes(&scrape), 6_000)
  # Per process an HMGET of its gauges and an HSTRLEN of its `info`.
  AlgoBench.budget_count!('repeat scrape, 100 processes', AlgoBench.count(&scrape), [2, 315])
  consumers = -> { Wurk::Stats::Snapshot.new(consumers: true).consumers }
  AlgoBench.budget!('repeat Queues page read (reply bytes)', Scaling.reply_bytes(&consumers), 4_000)
  flush.call

  now = Time.now
  Scaling.month_of_metrics(100, now)
  top_jobs = -> { Wurk::Metrics::Query.top_jobs(hours: 720, now: now) }
  first = top_jobs.call
  again = nil
  cost = AlgoBench.count { again = top_jobs.call }
  raise 'a repeat poll of the 30-day window changed its totals' unless again.to_h == first.to_h

  AlgoBench.budget_count!('repeat poll of top jobs, 30 days', cost, [1, 8])
  flush.call

  Scaling.locks(3_000, 50)
  Wurk::UniqueJobs.config.reaper_count = 1_000
  released = nil
  cost = AlgoBench.count { released = Wurk::UniqueJobs::Orphans::Reaper.call }
  raise "#{released} of the 50 orphans behind 3000 held locks were released" unless released == 50

  AlgoBench.print_count('orphan run, 3000 held locks ahead', cost)
  AlgoBench.budget!('orphan run, 3000 held locks ahead (round trips)', cost.round_trips, 45)
  flush.call

  AlgoBench.budget!('wake signals after 500 runs, lock_limit 1', Scaling.wake_signals(500, 1), 1)
  AlgoBench.budget!('wake signals after 500 runs, lock_limit 3', Scaling.wake_signals(500, 3), 3)
  flush.call

  job = Wurk.dump_json('class' => 'Bench', 'args' => [])
  AlgoBench.seed(pool, Array.new(2) { ['LPUSH', 'queue:scaling', *Array.new(1_000, job)] })
  AlgoBench.budget_count!('replace, no holder in 2000 jobs', Scaling.replace_miss, [1, 1])
  AlgoBench.seed(pool, Array.new(8) { ['LPUSH', 'queue:scaling', *Array.new(1_000, job)] })
  cost = nil
  reads = Scaling.server_calls('lrange', 'zrange') { cost = Scaling.replace_miss }
  AlgoBench.budget_count!('replace, no holder in 10000 jobs', cost, [15, 15])
  # One script reading all 10000 is a single round trip, and stops the server for it.
  AlgoBench.budget!('replace, no holder in 10000 jobs (reads per script)', reads.fdiv(cost.by_command['evalsha']), 1)
ensure
  flush.call
end
AlgoBench.finish!
