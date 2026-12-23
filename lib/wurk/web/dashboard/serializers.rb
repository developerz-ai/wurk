# frozen_string_literal: true

require_relative '../job_fields'

module Wurk
  module Api
    # Pure mapping from inspector objects → JSON-shaped Hashes for the
    # dashboard SPA. Keeping the serializers out of the controller lets the
    # action methods stay tiny and lets future endpoints share the same
    # field shapes without re-implementing them.
    module Serializers
      module_function

      # Wire-shape consumed by the SolidJS dashboard's landing page + SSE feed.
      # Field names match the SPA's `StatsSnapshot` interface in
      # frontend/src/hooks/useSSE.ts — keep them in sync. The canonical
      # Sidekiq-compatible accessors on Wurk::Stats use `_size` suffixes;
      # this serializer renames them for the dashboard's wire shape only.
      def stats_payload(stats)
        {
          processed: stats.processed,
          failed: stats.failed,
          expired: stats.expired,
          enqueued: stats.enqueued,
          busy: stats.workers_size,
          scheduled: stats.scheduled_size,
          retries: stats.retry_size,
          dead: stats.dead_size,
          processes: stats.processes_size,
          concurrency: stats.total_concurrency,
          latency: stats.default_queue_latency,
          queues: stats.queue_summaries.map { |q| queue_summary(q) }
        }
      end

      def queue_summary(summary)
        { name: summary.name, size: summary.size, latency: summary.latency, paused: summary.paused? }
      end

      # Host-registered custom job-info rows (spec §25.2) ride along as
      # `custom_rows` for the SPA's job-detail modal (see Config#job_info_pairs,
      # which gates on registration so the common no-extension case is free).
      # Divergence: wurk evaluates these during job-list serialization — the SPA
      # renders job detail client-side — not in a dedicated server detail view.
      def job_record(record)
        ::Wurk::Web::JobFields.encodable(job_fields(record))
      end

      def job_fields(record)
        base = ::Wurk::Web::JobFields.job(record)
        rows = ::Wurk::Web.config.job_info_pairs(record)
        rows.empty? ? base : base.merge(custom_rows: rows)
      end

      # A listing row. No `error_backtrace`: it is stored compressed, and
      # inflating it for every row of a page served a field only the detail
      # view (#sorted_entry_detail) shows.
      def sorted_entry(entry)
        fields = ::Wurk::Web::JobFields
        fields.encodable(
          job_fields(entry).merge(
            score: entry.score,
            at: fields.epoch { entry.at },
            error_class: entry['error_class'].to_s,
            error_message: entry['error_message'].to_s,
            retry_count: entry['retry_count'],
            failed_at: fields.epoch { entry.failed_at },
            retried_at: fields.epoch { entry.retried_at }
          )
        )
      end

      def sorted_entry_detail(entry)
        fields = ::Wurk::Web::JobFields
        fields.encodable(sorted_entry(entry).merge(error_backtrace: fields.read { entry.error_backtrace }))
      end

      # `leader_identity` is the cluster's `dear-leader` value (ProcessSet#leader,
      # memoized to one Redis GET per request) — comparing here avoids the N+1
      # `Process#leader?` GET-per-row that a per-process lookup would cost.
      def process_row(process, leader_identity: nil) # rubocop:disable Metrics/AbcSize
        {
          identity: process.identity,
          hostname: process['hostname'],
          pid: process['pid'],
          tag: process.tag,
          concurrency: process['concurrency'],
          busy: process['busy'],
          beat: process['beat'],
          quiet: process.stopping?,
          leader: !leader_identity.to_s.empty? && process.identity == leader_identity,
          rss: process['rss'],
          rtt_us: process['rtt_us'],
          started_at: process['started_at'],
          cpu_model: process['cpu_model'],
          cores: process['cores'],
          memory_total_kb: process['memory_total_kb'],
          cpu_limit: process['cpu_limit'],
          memory_limit_kb: process['memory_limit_kb'],
          node: process['node'],
          node_zone: process['node_zone'],
          labels: process.labels,
          queues: process.queues,
          version: process.version,
          embedded: process.embedded?
        }
      end

      # One in-flight job (WorkSet row) for the Busy page's process detail.
      def work_row(process_id, thread_id, work)
        fields = ::Wurk::Web::JobFields
        job = fields.job(work.job).slice(:klass, :args, :jid)
        fields.encodable(process_id: process_id, thread_id: thread_id, queue: work.queue, **job,
                         run_at: fields.epoch { work.run_at })
      end

      def limiter_row(name, meta)
        {
          name: name,
          type: meta['type'].to_s,
          fingerprint: meta['fingerprint'].to_s,
          options: parse_options(meta['options']),
          status: limiter_status(name, meta)
        }
      end

      # Reconstruct the limiter (read-only, `register: false`) just to read
      # its uniform `{ used, limit, reset_at, available? }` status for the
      # Limits tab. Best-effort: a malformed meta hash yields nil rather than
      # 500-ing the whole list.
      def limiter_status(name, meta)
        limiter = ::Wurk::Limiter.build(name, meta['type'], parse_options(meta['options']))
        limiter&.status
      rescue StandardError
        nil
      end

      def cron_row(loop_obj, now_epoch)
        {
          lid: loop_obj.lid,
          schedule: loop_obj.schedule,
          klass: loop_obj.klass,
          queue: loop_obj.queue,
          tz: loop_obj.tz_name,
          paused: loop_obj.paused?,
          args: loop_obj.args,
          last_fire_at: loop_obj.last_fired_at,
          next_fire_at: loop_obj.next_fire_at(now_epoch)
        }
      end

      # One row of the flow listing. Header fields only: {Wurk::Flow::Status}
      # reads its node records lazily, and a page of 25 flows that each fetched
      # a thousand of them would be 25,000 HMGETs to render a progress bar.
      def flow_row(status)
        {
          fid: status.fid,
          state: status.state,
          total: status.total,
          pending: status.pending,
          succeeded: status.succeeded_count,
          depth: status.depth,
          width: status.width,
          created_at: status.created_at,
          finished_at: status.finished_at,
          failed_at: status.failed_at,
          abandoned_at: status.abandoned_at
        }
      end

      # The graph. Nodes ride inside the same document rather than behind a
      # second request: the SPA lays the DAG out from `depends_on`, and a
      # header fetched separately from its edges can describe a different
      # revision of the flow than the one being drawn.
      def flow_detail(status)
        flow_row(status).merge(
          dead_nodes: status.dead_indexes,
          nodes: status.nodes.map { |node| flow_node(node) }
        )
      end

      # `error` carries a broken pipe's reason (slice 11 decision 2) — the one
      # node state whose cause is not discoverable from the job itself, because
      # no job ever ran.
      def flow_node(node)
        {
          index: node.index,
          name: node.name,
          klass: node.klass,
          queue: node.queue,
          jid: node.jid,
          bid: node.bid,
          state: node.state,
          depends_on: node.dependencies,
          dependents: node.dependents,
          remaining: node.remaining,
          piped: node.piped?,
          error: node.error
        }
      end

      def metric_row(klass, totals)
        { klass: klass, processed: totals[:p], failed: totals[:f], runtime_ms: totals[:ms] }
      end

      # One point in a cluster-total time-series (Wurk::Metrics::Query.history).
      # `at` is epoch seconds at the bucket start.
      def history_point(row)
        { at: row[:at], processed: row[:p], failed: row[:f], runtime_ms: row[:ms] }
      end

      # One queue's size/latency gauge series (Wurk::Metrics::Query.queue_history).
      # `points` are oldest→newest; `at` is epoch seconds at the bucket start,
      # `size` is queue depth, `latency` is head-of-line wait in seconds.
      def queue_history_series(row)
        { name: row[:name], points: row[:points].map { |p| { at: p[:at], size: p[:size], latency: p[:latency] } } }
      end

      def parse_options(raw)
        return {} if raw.nil? || raw.to_s.empty?

        ::JSON.parse(raw)
      rescue ::JSON::ParserError
        {}
      end

      # One profile row for the Profiles pane. `key` drives the view/data links.
      def profile_record(rec)
        {
          key: rec.key,
          jid: rec.jid,
          token: rec.token,
          type: rec.type,
          size: rec.size,
          elapsed: rec.elapsed,
          started_at: rec.started_at&.to_i
        }
      end
    end
  end
end
