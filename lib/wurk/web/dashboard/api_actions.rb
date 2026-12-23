# frozen_string_literal: true

require_relative 'serializers'
require_relative 'pagination'
require_relative 'error_groups'
require_relative 'job_filter'
require_relative 'job_scan'

module Wurk
  class Web
    module Dashboard
      # The JSON API the SolidJS SPA reads, shared by the engine's
      # ApiController and the standalone Rack mount (Dashboard::ApiEndpoint).
      # Each includer supplies the controller interface: `params`, `render`,
      # `head`, `request`, `response` (Dashboard::Controller, or
      # ActionController in the engine) and its own `stream` action, which is
      # the one place the two transports differ.
      #
      # Wire-compat: every payload field reads from the canonical Wurk inspector
      # objects (Stats, Queue, RetrySet, ScheduledSet, DeadSet, ProcessSet,
      # BatchSet, Cron::LoopSet) so dashboards stay aligned with the Redis schema
      # in `docs/target/sidekiq-{free,pro,ent}.md`.
      module ApiActions # rubocop:disable Metrics/ModuleLength
        STREAM_TICK_SECONDS = 2.0
        # Short so a capped slot rotates: a tab parked on the dashboard gives its
        # thread back every half-minute and has to win a slot again to reopen.
        STREAM_MAX_DURATION = 30.0
        # Positive floor for `?tick=`: a zero/negative tick would `sleep 0` the SSE
        # loop into a tight Redis-read/write spin (Live runs it in a spawned thread)
        # for up to STREAM_MAX_DURATION. Clamp before it reaches drive_stream.
        STREAM_MIN_TICK_SECONDS = 0.1

        HISTORY_WINDOW_UNITS = { 's' => 1, 'm' => 60, 'h' => 3600, 'd' => 86_400 }.freeze
        DEFAULT_HISTORY_WINDOW = 24 * 3600
        # Sidekiq Web's dashboard `?days=N` range (free §25.4).
        MAX_HISTORY_DAYS = 180
        # Far past any real set; bounds a `?cursor=` before it reaches LRANGE.
        MAX_CURSOR = 1 << 40
        # Entries one sweep request acts on, the cap the bulk `keys[]` action
        # already has.
        SWEEP_LIMIT = 1_000
        # The longest time retries can be spread over: a day.
        MAX_SPREAD_MINUTES = 1_440
        # The share of its window a request that carries a spread on must have.
        SPREAD_LEAST_LEFT = 0.1

        # Per-set action whitelists. Maps the SPA's action name to the
        # SortedEntry/JobSet method. Anything not listed 400s — keeps the bulk/
        # single dispatchers from reaching arbitrary methods off a request param.
        RETRY_ACTIONS     = { 'retry' => :retry, 'delete' => :delete, 'kill' => :kill }.freeze
        SCHEDULED_ACTIONS = { 'delete' => :delete, 'add_to_queue' => :add_to_queue }.freeze
        DEAD_ACTIONS      = { 'retry' => :retry, 'delete' => :delete }.freeze

        # Boot-time flags the SPA reads once to shape the UI (e.g. hide destructive
        # actions and show the read-only banner). Always a GET, so it stays
        # reachable while read-only mode blocks mutations.
        def meta
          config = ::Wurk::Web.config
          render json: {
            version: ::Wurk::VERSION,
            read_only: config.read_only? || !mutations_authorized?(config),
            read_only_message: config.read_only_message,
            custom_tabs: config.custom_tabs
          }
        end

        def stats
          render json: ::Wurk::Api::Serializers.stats_payload(::Wurk::Stats::Snapshot.new)
        end

        def queues
          snapshot = ::Wurk::Stats::Snapshot.new(consumers: true)
          render json: snapshot.queue_summaries.map { |q|
            ::Wurk::Api::Serializers.queue_summary(q).merge(consumers: snapshot.consumers.fetch(q.name, 0))
          }
        end

        # `?direction=asc` lists oldest first, the job the next fetch takes at the
        # top, as Sidekiq Web's queue page does (free §25.4).
        def queue
          q = ::Wurk::Queue.new(params[:name].to_s)
          gauges, paging, jobs = queue_page(q, params[:direction].to_s == 'asc')
          render json: { name: q.name, size: gauges.size, latency: gauges.latency, paused: gauges.paused?, **paging,
                         jobs: jobs.map { |record| ::Wurk::Api::Serializers.job_record(record) } }
        end

        # Empties one queue (UNLINK list + drop from the `queues` set).
        def clear_queue
          ::Wurk::Queue.new(params[:name].to_s).clear
          render json: { ok: true }
        end

        # Removes a single job from a queue by jid — one Lua round-trip
        # (Fast::QueueExt#delete_job) instead of a paged find_job walk.
        def delete_queue_job
          jid = params[:jid].to_s
          return render(json: { error: 'jid required' }, status: :bad_request) if jid.empty?

          removed = ::Wurk::Queue.new(params[:name].to_s).delete_job(jid)
          return render(json: { error: 'unknown job' }, status: :not_found) if removed.nil?

          render json: { ok: true, deleted: true }
        end

        # Pause/unpause a queue (Pro §6, §10.1). Idempotent; returns the resulting
        # state so the SPA can update its toggle without a refetch round-trip.
        def pause_queue
          ::Wurk::Queue.new(params[:name].to_s).pause!
          render json: { ok: true, paused: true }
        end

        def unpause_queue
          ::Wurk::Queue.new(params[:name].to_s).unpause!
          render json: { ok: true, paused: false }
        end

        def retries   = render_sorted_set(::Wurk::RetrySet.new)
        def scheduled = render_sorted_set(::Wurk::ScheduledSet.new)
        def dead      = render_sorted_set(::Wurk::DeadSet.new)

        # One entry with its backtrace, which listing rows leave out: inflating
        # it costs a base64 decode, an inflate and a JSON parse per row, for a
        # field only the detail view shows. `:key` is "<score>|<jid>".
        def retry_entry     = render_sorted_entry(::Wurk::RetrySet.new)
        def scheduled_entry = render_sorted_entry(::Wurk::ScheduledSet.new)
        def dead_entry      = render_sorted_entry(::Wurk::DeadSet.new)

        # --- Retry set mutations -------------------------------------------------
        def retry_job    = single_entry_action(::Wurk::RetrySet.new, RETRY_ACTIONS, params[:cmd])
        def retries_bulk = bulk_entry_action(::Wurk::RetrySet.new, RETRY_ACTIONS)

        def retry_groups = render_error_groups(::Wurk::RetrySet.new)

        def retries_group
          set = ::Wurk::RetrySet.new
          params[:cmd].to_s == 'spread' ? spread_matching(set) : sweep_matching(set, RETRY_ACTIONS)
        end

        def retries_all
          set = ::Wurk::RetrySet.new
          return spread_matching(set) if params[:cmd].to_s == 'spread'
          return sweep_matching(set, RETRY_ACTIONS) if filtered_sweep?

          count = case params[:cmd].to_s
                  when 'retry'  then set.retry_all
                  when 'kill'   then set.kill_all
                  when 'delete' then clear_set(set)
                  else return render(json: { error: 'unknown action' }, status: :bad_request)
                  end
          render json: { ok: true, count: count }
        end

        # --- Scheduled set mutations ---------------------------------------------
        def scheduled_job  = single_entry_action(::Wurk::ScheduledSet.new, SCHEDULED_ACTIONS, params[:cmd])
        def scheduled_bulk = bulk_entry_action(::Wurk::ScheduledSet.new, SCHEDULED_ACTIONS)

        def scheduled_all
          set = ::Wurk::ScheduledSet.new
          return sweep_matching(set, SCHEDULED_ACTIONS) if filtered_sweep?

          case params[:cmd].to_s
          when 'delete'       then render json: { ok: true, count: clear_set(set) }
          when 'add_to_queue' then drain_set(set, :add_to_queue)
          else render(json: { error: 'unknown action' }, status: :bad_request)
          end
        end

        # --- Dead set mutations --------------------------------------------------
        def dead_job  = single_entry_action(::Wurk::DeadSet.new, DEAD_ACTIONS, params[:cmd])
        def dead_bulk = bulk_entry_action(::Wurk::DeadSet.new, DEAD_ACTIONS)

        def dead_groups = render_error_groups(::Wurk::DeadSet.new)
        def dead_group  = sweep_matching(::Wurk::DeadSet.new, DEAD_ACTIONS)

        def dead_all
          set = ::Wurk::DeadSet.new
          return sweep_matching(set, DEAD_ACTIONS) if filtered_sweep?

          count = case params[:cmd].to_s
                  when 'retry'  then set.retry_all
                  when 'delete' then clear_set(set)
                  else return render(json: { error: 'unknown action' }, status: :bad_request)
                  end
          render json: { ok: true, count: count }
        end

        def processes
          set = ::Wurk::ProcessSet.new
          live = set.to_a # before #leader: the walk reads `dear-leader` in its pipeline
          leader_identity = set.leader
          render json: live.map { |p| ::Wurk::Api::Serializers.process_row(p, leader_identity: leader_identity) }
        end

        # Currently-executing jobs across the cluster (WorkSet), oldest first.
        # The Busy page's process-detail modal filters client-side by process_id.
        def workers
          render json: ::Wurk::WorkSet.new.map { |pid, tid, work| ::Wurk::Api::Serializers.work_row(pid, tid, work) }
        end

        # Busy-page controls: SIGTSTP (quiet — drop fetch, drain in-flight) and
        # SIGTERM (stop — graceful shutdown). Both are async; the target notices on
        # its next heartbeat (≤10s). `identity` absent or "all" signals every live
        # process.
        def quiet_process = signal_processes(:quiet!)
        def stop_process  = signal_processes(:stop!)

        # Rows are Batch::Status#summary: #data with the failed and dead jid sets
        # counted rather than listed. GET /api/batches/:bid carries the jids.
        # `?dead=1` lists `dead-batches` instead (Pro's Dead batches tab);
        # `?tag=` narrows either to the batches carrying that tag, and takes the
        # place of `?substr=` (BatchSet#tagged_snapshot).
        def batches
          page = ::Wurk::Api::Pagination.window(params)
          set = %w[1 true].include?(params[:dead].to_s) ? ::Wurk::Batch::DeadSet.new : ::Wurk::BatchSet.new
          total, rows = batch_rows(set, page, params[:tag].to_s)
          render json: { total: total, **::Wurk::Api::Pagination.meta(page), batches: rows }
        end

        def batch
          status = ::Wurk::Batch::Status.new(params[:bid].to_s)
          return render(json: { error: 'unknown batch' }, status: :not_found) unless status.exists?

          render json: status.data.transform_keys(&:to_sym)
        rescue ::ArgumentError
          render json: { error: 'unknown batch' }, status: :not_found
        end

        def flows
          page = ::Wurk::Api::Pagination.window(params)
          total, rows = page_rows(::Wurk::FlowSet.new, page) { |status| ::Wurk::Api::Serializers.flow_row(status) }
          render json: { total: total, **::Wurk::Api::Pagination.meta(page), flows: rows }
        end

        def flow
          status = flow_status
          return render(json: { error: 'unknown flow' }, status: :not_found) unless status&.exists?

          render json: ::Wurk::Api::Serializers.flow_detail(status)
        end

        # The kill switch (slice 11 decision 4). Read-only mode 403s it via the
        # Authorization middleware, like every other non-GET here. `abandoned`
        # comes back false for a flow that had already finished or been abandoned —
        # neither is stuck, and neither is touched.
        def abandon_flow
          status = flow_status
          return render(json: { error: 'unknown flow' }, status: :not_found) unless status&.exists?

          render json: { ok: true, abandoned: ::Wurk::Flow.abandon(status.fid) }
        end

        def limiters
          page = ::Wurk::Api::Pagination.window(params)
          total, rows = ::Wurk::Web::Enterprise::Limits.page(
            filter: page[:substr], offset: ::Wurk::Api::Pagination.offset(page), count: page[:count]
          )
          render json: { total: total, **::Wurk::Api::Pagination.meta(page),
                         limiters: rows.map { |name, meta| ::Wurk::Api::Serializers.limiter_row(name, meta) } }
        end

        def reset_limiter
          ::Wurk::Web::Enterprise::Limits.reset(params[:name].to_s)
          render json: { ok: true }
        end

        def cron
          render json: ::Wurk::Web::Enterprise::Periodic.rows
        end

        def pause_cron   = render_cron_action(::Wurk::Web::Enterprise::Periodic.pause(params[:lid].to_s))
        def unpause_cron = render_cron_action(::Wurk::Web::Enterprise::Periodic.unpause(params[:lid].to_s))

        def enqueue_cron
          jid = ::Wurk::Web::Enterprise::Periodic.enqueue_now(params[:lid].to_s)
          return render(json: { error: 'unknown loop' }, status: :not_found) if jid.nil?

          render json: { ok: true, jid: jid }
        end

        def cron_history
          render json: { lid: params[:lid].to_s, history: ::Wurk::Web::Enterprise::Periodic.history(params[:lid].to_s) }
        end

        # `?minutes=` (default 60) is served raw — the Query layer routes ≤480 to
        # per-minute buckets and >480 onto the 10-minute buckets, raising
        # WindowTooWide (400 below) past the 30-day ceiling; a non-positive window
        # raises ArgumentError there and 400s the same way. `?hours=` is clamped
        # to MAX_HOURS (default 24 when present) and always takes the 10-minute
        # path. The response echoes the REQUESTED window so the SPA's label
        # matches the served period.
        def metrics
          minutes, hours = metrics_window_raw(params)
          prefix = ::Wurk::Api::Pagination.substr(params)
          rows = ::Wurk::Web::Enterprise::Historical.top(minutes: minutes, hours: hours, class_filter: prefix)
          payload = { minutes: hours ? hours * 60 : minutes,
                      top_jobs: rows.map { |(klass, totals)| ::Wurk::Api::Serializers.metric_row(klass, totals) } }
          # hours is echoed only when the request used it, so a minutes request
          # keeps the two-key shape (minutes + top_jobs) it has always had.
          payload[:hours] = hours if hours
          render json: payload
        rescue ::ArgumentError, ::Wurk::Metrics::Query::WindowTooWide => e
          render json: { error: e.message }, status: :bad_request
        end

        def metrics_for_job
          klass = params[:klass].to_s
          minutes, hours = metrics_window(params)
          rows = ::Wurk::Web::Enterprise::Historical.for_job(klass, minutes: minutes, hours: hours)
          series = rows.map { |row| row.merge(at: row[:at].to_f) }
          render json: { klass: klass, minutes: minutes, hours: hours, series: series }
        rescue ::ArgumentError, ::Wurk::Metrics::Query::WindowTooWide => e
          render json: { error: e.message }, status: :bad_request
        end

        # Cluster-total throughput/failures time-series for the dashboard charts.
        # `:bucket` is 1m/5m/1h; `?window=24h` (s/m/h/d suffix) or `?days=N`
        # (1..180, wins over window) is clamped to the bucket's retention.
        # Chart-ready array under `series`.
        def history
          window = history_window(params)
          series = ::Wurk::Web::Enterprise::Historical.history(params[:bucket].to_s, window: window)
          render json: { bucket: params[:bucket].to_s, window: window, series: series.map { |row| ::Wurk::Api::Serializers.history_point(row) } }
        rescue ::ArgumentError => e
          render json: { error: e.message }, status: :bad_request
        end

        # Ent §5.3 Historical snapshots from the capped `history:metrics` stream.
        # `?limit=N` (default 1000) most-recent points, oldest→newest, each
        # `{at:, processed:, failures:, …}`. Fields are read generically so a
        # migrated Sidekiq Ent stream renders as-is.
        def history_snapshots
          limit = ::Wurk::Api::Pagination.clamp_int(
            params[:limit], 1, ::Wurk::History::STREAM_CAP, ::Wurk::History::STREAM_DEFAULT_LIMIT
          )
          render json: { snapshots: ::Wurk::Web::Enterprise::Historical.snapshots(limit: limit) }
        end

        # Per-queue size/latency gauge time-series for the Metrics/Historical tab.
        # `:bucket` is 1m/5m/1h; `?window=24h` (s/m/h/d) is clamped to the bucket's
        # retention (`?days=N` as on #history); optional `?queue=<name>` narrows
        # to one queue, `?queues[]=` to several (Metrics::Query::MAX_QUEUE_SERIES
        # at most). Each queue's `points` are chart-ready. Without a queue named,
        # `totals` is the depth of every queue together, past that cap too.
        def queue_history # rubocop:disable Metrics/AbcSize
          window = history_window(params)
          named = [*params[:queues], params[:queue]].map(&:to_s).reject(&:empty?)
          queues = named unless named.empty?
          series = ::Wurk::Web::Enterprise::Historical.queue_history(params[:bucket].to_s, window: window,
                                                                                           queues: queues)
          body = {
            bucket: params[:bucket].to_s,
            window: window,
            queues: series.map { |row| ::Wurk::Api::Serializers.queue_history_series(row) }
          }
          body[:totals] = ::Wurk::Web::Enterprise::Historical.queue_depths(body[:bucket], window: window) unless queues
          render json: body
        rescue ::ArgumentError => e
          render json: { error: e.message }, status: :bad_request
        end

        def search
          substr = ::Wurk::Api::Pagination.substr(params)
          return render(json: { substr: substr, total: 0, hits: [], truncated: false }) if substr.empty?

          search = ::Wurk::Web::Search.new(substr, kinds: parse_search_kinds(params), limit: parse_search_limit(params))
          hits = search.to_a
          render json: { substr: substr, total: hits.size, hits: hits, truncated: search.truncated? }
        end

        # Profiles list (v8.0+). The SPA links each row to /profiles/:key (view)
        # and /profiles/:key/data (raw blob). Newest first.
        def profiles
          records = ::Wurk::ProfileSet.new.map { |rec| ::Wurk::Api::Serializers.profile_record(rec) }
          render json: records.sort_by { |r| -(r[:started_at] || 0) }
        end

        # Engine-relative path probed as a representative mutation. Must be a real
        # mutating route (POST /api/retries — bulk retry/delete/kill) so that a
        # path-sensitive hook resolves it the same way the Authorization middleware
        # will resolve the actual mutation. Probing `request.path_info` (which here
        # is the GET /api/meta path) would let such a hook allow the probe while
        # still 403ing real mutations, reviving the "button shows, then 403s" gap.
        MUTATION_PROBE_PATH = '/api/retries'
        private_constant :MUTATION_PROBE_PATH

        private

        # [tick, max duration] in seconds for the `stream` action. `?tick=` and
        # `?max_duration=` are test/debug knobs; the SPA never sets them.
        # `?max_duration=0` emits one tick and closes.
        def stream_window
          clamp = ::Wurk::Api::Pagination.method(:clamp_float)
          [clamp.call(params[:tick], STREAM_MIN_TICK_SECONDS, STREAM_TICK_SECONDS, STREAM_TICK_SECONDS),
           clamp.call(params[:max_duration], 0.0, STREAM_MAX_DURATION, STREAM_MAX_DURATION)]
        end

        # Per-request read-only signal for the SPA. When a registered authorization
        # hook would reject a *mutating* request for this user (e.g. a viewer role
        # that may GET but not retry/kill), report `read_only` so the SPA hides the
        # destructive actions — the Authorization middleware already 403s the
        # mutation itself, this just stops the buttons from showing. With no hook
        # registered, `authorized?` is always true, so this is a no-op and the flag
        # keeps reflecting the global read-only mode. Probes POST on a canonical
        # mutating path (SAFE_METHODS are GET/HEAD/OPTIONS) so a path-sensitive hook
        # answers for a real mutation, not the GET /api/meta request carrying it.
        def mutations_authorized?(config)
          config.authorized?(request.env, 'POST', MUTATION_PROBE_PATH)
        end

        # nil for an empty fid, which Flow::Status refuses rather than reading
        # `flow:` — the key prefix itself, which is not a flow. Both callers turn
        # that into the same 404 a fid nothing was created under gets, because from
        # outside there is no difference worth telling apart.
        def flow_status
          ::Wurk::Flow::Status.new(params[:fid].to_s)
        rescue ::ArgumentError
          nil
        end

        # Resolves a single entry by "<score>|<jid>" key and applies a whitelisted
        # action. 400 on an unknown action, 404 when the key matches nothing (e.g.
        # the entry was already retried/deleted from another tab).
        def single_entry_action(set, actions, cmd)
          method = actions[cmd.to_s]
          return render(json: { error: 'unknown action' }, status: :bad_request) unless method

          entries = entries_for(set, [params[:key]])
          return render(json: { error: 'unknown job' }, status: :not_found) if entries.empty?

          count, failures = apply(set, method, entries)
          render_applied(count, failures)
        end

        # Bulk variant: `keys[]` + a single `cmd` applied to every resolved entry.
        def bulk_entry_action(set, actions)
          method = actions[params[:cmd].to_s]
          return render(json: { error: 'unknown action' }, status: :bad_request) unless method

          keys = Array(params[:keys]).map(&:to_s).uniq
          # Each key costs a pipelined ZRANGEBYSCORE plus per-entry mutations; an uncapped
          # list lets one POST issue tens of thousands of round-trips. The UI's
          # per-row selections accumulate across pages (toggleAll works against
          # the visible page's keys only) and the bulk POST sends the whole Set,
          # so this cap — not the page size — is the bound.
          return render(json: { error: 'too many keys (max 1000)' }, status: :bad_request) if keys.size > 1000

          count, failures = apply(set, method, entries_for(set, keys))
          render_applied(count, failures)
        end

        # [how many entries `method` was applied to, the failures].
        #
        # One entry the client rejects (a payload failing validation, a raising
        # middleware) must not 500 the request with every later entry unapplied.
        # JobSet#bulk has already put a failed entry back in its set, so the
        # failure is reported per key and the rest is done. A Redis error is not
        # per-entry — it propagates to the 503 handler instead of failing every
        # remaining key one by one.
        def apply(set, method, entries)
          failures = []
          count = set.bulk(method, entries) do |failed, error|
            raise error if ::Wurk::Configuration::REDIS_ERROR_CLASSES.any? { |klass| error.is_a?(klass) }

            failed.each do |entry|
              ::Wurk.configuration.handle_exception(error, context: "Wurk::ApiController##{method}", jid: entry.jid)
              failures << { key: entry.id, error: refusal(error) }
            end
          end
          [count, failures]
        end

        # A validation error quotes the arguments it refuses.
        def refusal(error) = ::Wurk::Redact.hook ? error.class.to_s : "#{error.class}: #{error.message}"

        # 422 when any entry failed, so the SPA's error toast fires; `count` is
        # what was applied either way, short of the jobs another process got to
        # first.
        def render_applied(count, failures, extra = {})
          body = { ok: failures.empty?, count: count, **extra }
          return render(json: body) if failures.empty?

          render json: body.merge(failed: failures), status: 422
        end

        # Sends `method` (:quiet! / :stop!) to one process by identity, or to every
        # live process when identity is blank/"all". Embedded processes are skipped
        # (they raise on quiet!/stop! — there's no separate process to signal). 404s
        # when a named identity isn't in the live set.
        def signal_processes(method) # rubocop:disable Metrics/AbcSize
          identity = params[:identity].to_s
          if identity.empty? || identity == 'all'
            count = ::Wurk::ProcessSet.new.reject(&:embedded?).each { |p| p.public_send(method) }.size
            return render(json: { ok: true, count: count })
          end

          process = ::Wurk::ProcessSet[identity]
          return render(json: { error: 'unknown process' }, status: :not_found) unless process

          process.public_send(method) unless process.embedded?
          render json: { ok: true, count: process.embedded? ? 0 : 1 }
        end

        # Maps "<score>|<jid>" keys to live SortedEntry objects via score-bracketed
        # fetch (exact float match, narrowed by jid) — avoids depending on float→
        # string round-tripping between JS and Ruby. Skips malformed/empty keys.
        # One pipelined round trip for every key (JobSet#fetch_pairs).
        def entries_for(set, keys)
          pairs = keys.filter_map do |key|
            score, jid = key.to_s.split('|', 2)
            [score.to_f, jid] unless jid.nil? || jid.empty?
          end
          set.fetch_pairs(pairs)
        end

        def batch_rows(set, page, tag)
          symbolize = ->(summary) { summary.transform_keys(&:to_sym) }
          return page_rows(set, page, &symbolize) if tag.empty?

          total, summaries = set.tagged_snapshot(tag, ::Wurk::Api::Pagination.offset(page), page[:count])
          [total, summaries.map(&symbolize)]
        end

        def filtered_sweep? = !params[:substr].to_s.empty? || !params[:group].to_s.empty?

        # `<set>/all/:cmd?substr=` and `<set>/groups/:group/:cmd`: applies `cmd`
        # to the entries the same narrowed listing shows, newest first, at most
        # SWEEP_LIMIT of them within the scan budget per request. The answer
        # carries `done` (the walk reached the end of the set) and `cursor`, the
        # raw offset to send back as `?cursor=` to carry on: the rows examined
        # minus those this request moved out of the set. Entries added or removed
        # meanwhile above that offset shift it, so a resumed sweep can re-examine
        # or skip a few rows.
        def sweep_matching(set, actions)
          method = actions[params[:cmd].to_s]
          return render(json: { error: 'unknown action' }, status: :bad_request) unless method
          return refuse_group if malformed_group?

          scan = JobScan.over_set(set, scan_cursor)
          entries = first_matches(scan)
          count, failures = apply(set, method, entries)
          render_applied(count, failures, swept(scan, entries.size, failures.size))
        end

        # At most SWEEP_LIMIT of the entries this request is narrowed to.
        def first_matches(scan)
          entries = []
          scan.each_match(job_filter) { |entry| break if (entries << entry).size >= SWEEP_LIMIT }
          entries
        end

        # Where a sweep stands. The entries it matched are out of the rows it
        # has walked past, save those it had to put back.
        def swept(scan, matched, kept = 0)
          { matched: matched, done: scan.done?, cursor: scan.from + scan.scanned - matched + kept }
        end

        # `retries/all/spread` and `retries/groups/:group/spread`: retries due
        # after the next `?minutes=` are moved to times spread evenly over them,
        # so a backlog does not land on whatever just recovered all at once. A
        # sweep like #sweep_matching, over a set read latest first: it is done at
        # the first entry due by `until`, whose own time stands, and where the
        # moved entries land behind it. `until` is answered for the client to
        # send back, or every request would open a window of its own.
        def spread_matching(set)
          return refuse_group if malformed_group?

          window = spread_window
          scan = JobScan.over_set(set, scan_cursor, above: window.end)
          jobs = first_matches(scan)
          moved = set.spread(jobs.map(&:value), window)
          render json: { ok: true, count: moved, **swept(scan, jobs.size), until: window.end }
        end

        # From now to `?until=`, which cannot reach past `?minutes=` from now.
        # Refused when hardly any of it is left: what is still to be moved would
        # all fall due at once, the very thing a spread is for.
        def spread_window
          now = ::Time.now.to_f
          seconds = spread_minutes * 60
          ends = ::Wurk::Api::Pagination.clamp_float(params[:until], now, now + seconds, now + seconds)
          return now..ends if ends - now >= seconds * SPREAD_LEAST_LEFT

          raise ::Wurk::Api::Pagination::BadParam, 'the time to spread these retries over has run out: start again'
        end

        def spread_minutes
          minutes = ::Wurk::Api::Pagination.clamp_int(params[:minutes], 0, MAX_SPREAD_MINUTES + 1, 0)
          return minutes if minutes.between?(1, MAX_SPREAD_MINUTES)

          raise ::Wurk::Api::Pagination::BadParam, 'bad minutes'
        end

        def scan_cursor = ::Wurk::Api::Pagination.clamp_int(params[:cursor], 0, MAX_CURSOR, 0)

        # What narrows this request's jobs, nil when nothing does.
        def job_filter
          substr = ::Wurk::Api::Pagination.substr(params)
          text = JobFilter::Substring.new(substr) unless substr.empty?
          params[:group].to_s.empty? ? text : JobFilter::Group.new(params[:group].to_s, within: text)
        end

        # Refused, never ignored: without its group an action would reach more
        # than was asked for.
        def malformed_group? = !params[:group].to_s.empty? && !params[:group].to_s.match?(JobFilter::Group::ID)

        def refuse_group = render(json: { error: 'bad group' }, status: :bad_request)

        # The errors behind a set, from the stretch of it `?cursor=` starts.
        # Counts cover that stretch only; #scan_meta's `next_cursor` says so.
        def render_error_groups(set)
          scan = JobScan.over_set(set, scan_cursor)
          tally = ErrorGroups::Tally.new
          scan.each_match(nil) { |entry| tally.add(entry) }
          render json: { total: scan.total, cursor: scan.from, scanned: scan.scanned, next_cursor: scan.next_offset,
                         folded: tally.folded, groups: tally.to_a }
        end

        # UNLINKs the whole set, returning the count removed (read before clearing
        # so the response reports what was deleted).
        def clear_set(set)
          total = set.size
          set.clear
          total
        end

        # Drains a set by applying `method` to every entry. Snapshot first, then
        # apply: mutating while the paged iterator scans would shift ZRANGE
        # offsets mid-scan, and the old "loop until empty" alternative never
        # terminates on a busy app (concurrent perform_in keeps the set non-empty)
        # while wrongly enqueueing jobs scheduled *after* the operator clicked.
        # Entries removed concurrently no-op their apply.
        def drain_set(set, method)
          count, failures = apply(set, method, set.to_a)
          render_applied(count, failures)
        end

        def render_sorted_set(set)
          return refuse_group if malformed_group?

          page = ::Wurk::Api::Pagination.window(params)
          total, paging, entries = sorted_set_page(set, page, job_filter)
          render json: { total: total, **paging,
                         entries: entries.map { |entry| ::Wurk::Api::Serializers.sorted_entry(entry) } }
        end

        # [size, paging fields, entries] of one page. Unfiltered, it is read
        # straight off Redis at its offset, so page 999 costs what page 0 does; a
        # filter counts matches, so it scans the set up to its budget.
        def sorted_set_page(set, page, filter)
          offset = ::Wurk::Api::Pagination.offset(page)
          unless filter
            total, entries = set.snapshot(offset, page[:count])
            return [total, ::Wurk::Api::Pagination.meta(page), entries]
          end

          scan = JobScan.over_set(set, scan_cursor)
          matched, entries = scan.page(filter, offset, page[:count])
          [scan.total, ::Wurk::Api::Pagination.scan_meta(page, scan, matched), entries]
        end

        # [total, rows] of one batch or flow page: the set's #snapshot at its
        # offset, or a walk of it under a filter.
        def page_rows(set, page, &)
          if page[:substr].empty?
            total, members = set.snapshot(::Wurk::Api::Pagination.offset(page), page[:count])
            return [total, members.map(&)]
          end

          rows = ::Wurk::Api::Pagination.walk { |offset, count| set.snapshot(offset, count).last }
          [set.size, ::Wurk::Api::Pagination.slice(rows, page, &)]
        end

        # [the gauges (anything answering size/latency/paused?), paging fields,
        # the page's records].
        def queue_page(queue, oldest_first)
          page = ::Wurk::Api::Pagination.window(params)
          offset = ::Wurk::Api::Pagination.offset(page)
          filter = job_filter
          unless filter
            snapshot, records = queue_records(queue, offset, page[:count], oldest_first)
            return [snapshot, ::Wurk::Api::Pagination.meta(page), records]
          end

          scan = JobScan.over_queue(scan_cursor) { |at, count| queue_records(queue, at, count, oldest_first) }
          matched, records = scan.page(filter, offset, page[:count])
          [queue, ::Wurk::Api::Pagination.scan_meta(page, scan, matched), records]
        end

        # [snapshot, its records in listing order]. Oldest first reads the same
        # LRANGE from the tail: negative indexes `-(offset + count)..-(offset + 1)`,
        # which Redis clamps at the head, then reversed.
        def queue_records(queue, offset, count, oldest_first)
          snapshot = queue.snapshot(oldest_first ? -(offset + count) : offset, count)
          [snapshot, oldest_first ? snapshot.records.reverse : snapshot.records]
        end

        def render_sorted_entry(set)
          entry = entries_for(set, [params[:key]]).first
          return render(json: { error: 'unknown job' }, status: :not_found) unless entry

          render json: ::Wurk::Api::Serializers.sorted_entry_detail(entry)
        end

        def render_cron_action(success)
          return render(json: { error: 'unknown loop' }, status: :not_found) unless success

          render json: { ok: true }
        end

        def parse_search_kinds(params)
          params[:kinds].is_a?(::Array) ? params[:kinds] : params[:kinds].to_s.split(',')
        end

        def parse_search_limit(params)
          ::Wurk::Api::Pagination.clamp_int(
            params[:limit], 1, ::Wurk::Web::Search::MAX_LIMIT, ::Wurk::Web::Search::DEFAULT_LIMIT
          )
        end

        # `?days=N` (1..MAX_HISTORY_DAYS) in seconds when it parses, else
        # `?window=`.
        def history_window(params)
          days = ::Wurk::Api::Pagination.clamp_int(params[:days], 1, MAX_HISTORY_DAYS, nil)
          days ? days * HISTORY_WINDOW_UNITS.fetch('d') : parse_window(params[:window])
        end

        # Resolves the per-class metrics window. `minutes:` wins when present;
        # `hours:` is used otherwise; default falls back to 60 minutes so callers
        # that pass neither still get a useful series.
        # `?window=24h` → seconds. Accepts an s/m/h/d suffix (bare number = seconds).
        # Falls back to 24h on a missing or unparseable value; the Query layer
        # clamps the result to the bucket's retention.
        def parse_window(raw)
          match = raw.to_s.strip.downcase.match(/\A(\d+)([smhd]?)\z/)
          return DEFAULT_HISTORY_WINDOW unless match

          Integer(match[1]) * HISTORY_WINDOW_UNITS.fetch(match[2].empty? ? 's' : match[2])
        end

        # `?hours=` wins over `?minutes=`; minutes > MAX_MINUTES (480) promote onto
        # the 10-minute buckets in the Query layer, so the clamp ceiling is the
        # 30-day equivalent (MAX_HOURS * 60 minutes), not 480. Absent both, the
        # window defaults to 60 minutes.
        def metrics_window(params)
          pagination = ::Wurk::Api::Pagination
          max_hours = ::Wurk::Metrics::Query::MAX_HOURS
          if params[:hours]
            [nil, pagination.clamp_int(params[:hours], 1, max_hours, 24)]
          else
            [pagination.clamp_int(params[:minutes], 1, max_hours * 60, 60), nil]
          end
        end

        # #metrics variant: `?minutes=` goes through raw so a window past the
        # 30-day ceiling (MAX_HOURS * 60) reaches the Query layer and raises
        # WindowTooWide — the endpoint answers 400 rather than silently serving
        # a shorter window than the SPA's label claims. Unparseable values fall
        # back to the 60-minute default; `?hours=` is clamped as above.
        def metrics_window_raw(params)
          pagination = ::Wurk::Api::Pagination
          max_hours = ::Wurk::Metrics::Query::MAX_HOURS
          if params[:hours]
            [nil, pagination.clamp_int(params[:hours], 1, max_hours, 24)]
          elsif params[:minutes]
            [Integer(params[:minutes], 10), nil]
          else
            [60, nil]
          end
        rescue ::ArgumentError, ::TypeError
          [60, nil]
        end
      end
    end
  end
end
