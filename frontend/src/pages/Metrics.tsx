import { useQuery } from '../query';
import { createSignal, createMemo, onSettled, For, Show } from 'solid-js';
import { useNavigate, useParams } from '@solidjs/router';
import { AreaChart, BarChart, LineChart, type Datum } from '../components/charts';
import { PageHeader } from '../components/PageHeader';
import { Skeleton } from '../components/Skeleton';
import Modal from '../components/Modal';
import { RefreshError } from '../components/RefreshError';
import { t } from '../i18n';
import { formatDuration, formatNumber, hourlyChange, lastTwoHours, rolledUp, threadsInUse, truncate, withLabels } from '../utils';
import { basePath } from '../basePath';
import { getJSON } from '../http';
import Icon from '../components/Icon';
import { ariaBool } from '../aria';

// Matches Wurk::Api::Serializers.metric_row — processed (every execution,
// failures included, as Sidekiq counts it), failed, and runtime ms of the
// executions that did not fail.
interface TopJob {
  klass: string;
  processed: number;
  failed: number;
  runtime_ms: number;
}

interface MetricsResponse {
  minutes: number;
  top_jobs: TopJob[];
}

// GET /api/metrics/:klass (Wurk::Api::ApiController#metrics_for_job). Wire
// field names differ from the cluster-wide history endpoints — `p`/`f`/`ms`
// ride straight off Wurk::Metrics::Query.for_job's rows rather than through
// the history_point serializer.
interface JobMetricPoint {
  at: number;
  p: number;
  f: number;
  ms: number;
}

interface JobMetricsResponse {
  klass: string;
  minutes: number | null;
  hours: number | null;
  series: JobMetricPoint[];
}

interface HistoryPoint {
  at: number;
  processed: number;
  failed: number;
  runtime_ms: number;
}

interface HistoryResponse {
  bucket: string;
  window: number;
  series: HistoryPoint[];
}

interface QueueGaugePoint {
  at: number;
  size: number;
  latency: number;
}

interface QueueSeries {
  name: string;
  points: QueueGaugePoint[];
}

interface QueueHistoryResponse {
  bucket: string;
  window: number;
  queues: QueueSeries[];
  /** All queues together, not only those listed. */
  totals?: { at: number; size: number }[];
}

interface StatsData {
  processed: number;
  failed: number;
  busy: number;
  processes: number;
  concurrency: number;
  queues?: Array<{ name: string; latency: number; paused: boolean }>;
}

const QUEUE_COLORS = [
  'var(--accent)', 'var(--series-1)', 'var(--series-2)', 'var(--series-3)',
  'var(--series-4)', 'var(--series-5)', 'var(--series-6)', 'var(--series-7)',
] as const;
const queueColor = (i: number) => QUEUE_COLORS[i % QUEUE_COLORS.length];

// Dots for the Top Job Types table: the ink ladder, so ranking reads as
// contrast rather than hue.
const JOB_DOTS = ['var(--mono-1)', 'var(--mono-2)', 'var(--mono-3)', 'var(--mono-4)', 'var(--mono-5)', 'var(--mono-6)'];

// Range buttons → rollup bucket + retention window. "1h" reuses the 1m/24h
// rollup and slices client-side; the rest map 1:1 to a stored window.
// `hours` is the corresponding /api/metrics window so Top Job Types tracks
// the toolbar instead of being permanently pinned to the last hour.
const RANGES = [
  { key: '1h', bucket: '1m', window: '24h', slice: 60, hours: 1 },
  { key: '24h', bucket: '1m', window: '24h', hours: 24 },
  { key: '7d', bucket: '5m', window: '7d', hours: 7 * 24 },
  { key: '30d', bucket: '1h', window: '30d', hours: 30 * 24 },
] as const;

// The last hour against the one before it; nothing when that one had no job.
function Delta(props: { minutes: HistoryPoint[] | undefined; stat: 'processed' | 'failed'; goodWhenUp: boolean }) {
  const pct = createMemo(() => (props.minutes ? hourlyChange(lastTwoHours(props.minutes, props.stat)) : null));
  const color = () => (pct() === 0 ? 'var(--obs-muted)' : pct()! > 0 === props.goodWhenUp ? 'var(--success)' : 'var(--danger)');
  return (
    <Show when={pct() !== null}>
      <span title={t('dashboard.vs_last_hour')} style={{ 'font-size': '12px', 'margin-inline-start': '8px', color: color() }}>
        {pct()! > 0 ? '↑' : pct()! < 0 ? '↓' : ''}{Math.abs(pct()!)}%
      </span>
    </Show>
  );
}

// The leader samples a gauge once a minute, so the bucket under way reads 0
// until it has: not a queue that emptied.
const sampled = <T,>(rows: T[], isEmpty: (row: T) => boolean): T[] =>
  rows.length > 1 && isEmpty(rows[rows.length - 1]) ? rows.slice(0, -1) : rows;

// The part of a series its range button names (RANGES).
const inRange = <T,>(rows: T[], r: (typeof RANGES)[number]): T[] => ('slice' in r ? rows.slice(-r.slice) : rows);

// `n` equal stretches of the series, each as its deepest point. One point picked
// out of each would miss a backlog that came and went between two picks.
const deepest = <T extends { size: number }>(points: T[], n: number): T[] =>
  points.length <= n
    ? points
    : Array.from({ length: n }, (_, i) =>
        points
          .slice(Math.floor((i * points.length) / n), Math.floor(((i + 1) * points.length) / n))
          .reduce((max, p) => (p.size > max.size ? p : max)),
      );

// Centered spinner sized to a chart/table box. Shown while a query is pending —
// i.e. the initial load and every range-filter change, where the query key flips
// and there's no cached data yet — so the panel doesn't flash an empty state for
// a beat before the data lands.
function ChartLoader(props: { height: number }) {
  return (
    <div style={{ height: `${props.height}px` }} role="status" aria-label={t('common.loading')}>
      <Skeleton height="100%" />
    </div>
  );
}

export default function Metrics() {
  const [rangeIdx, setRangeIdx] = createSignal(2); // default 7d, matching the mock
  // `/metrics/:klass` (Sidekiq's per-job metrics page) opens the drill-down.
  const params = useParams();
  const navigate = useNavigate();
  const [drilldownKlass, setDrilldownKlass] = createSignal<string | null>(params.klass ?? null);
  const closeDrilldown = () => {
    setDrilldownKlass(null);
    if (params.klass) navigate('/metrics', { replace: true });
  };
  const range = () => RANGES[rangeIdx()];

  onSettled(() => {
    document.title = `${t('nav.metrics')} — Wurk`;
  });

  const statsQuery = useQuery(() => ({
    queryKey: ['stats'],
    queryFn: () => getJSON<StatsData>(`${basePath()}/api/stats`),
    refetchInterval: 5000,
  }));

  const historyQuery = useQuery(() => ({
    queryKey: ['history', range().bucket, range().window],
    queryFn: () =>
      getJSON<HistoryResponse>(`${basePath()}/api/history/${range().bucket}?window=${range().window}`),
    refetchInterval: 30000,
  }));

  // The minute buckets of the last day, whatever range the charts are on (the 1h
  // and 24h ranges plot these same ones).
  const minutesQuery = useQuery(() => ({
    queryKey: ['history', '1m', '24h'],
    queryFn: () => getJSON<HistoryResponse>(`${basePath()}/api/history/1m?window=24h`),
    refetchInterval: 30000,
  }));

  const metricsQuery = useQuery(() => ({
    queryKey: ['metrics', range().hours],
    queryFn: () => getJSON<MetricsResponse>(`${basePath()}/api/metrics?hours=${range().hours}`),
    refetchInterval: 30000,
  }));

  const queueQuery = useQuery(() => ({
    queryKey: ['queue-history', range().bucket, range().window],
    queryFn: () => getJSON<QueueHistoryResponse>(`${basePath()}/api/queue-history/${range().bucket}?window=${range().window}`),
    refetchInterval: 30000,
  }));

  const series = createMemo(() => {
    const r = range();
    return withLabels(inRange(rolledUp(historyQuery.data?.series ?? []), r));
  });
  const hasThroughput = createMemo(() => series().some((p) => p.processed > 0 || p.failed > 0));

  // Queue depth = total jobs enqueued across all queues per bucket, folded into
  // a readable number of bars; the busiest bar is highlighted (design spec).
  // The per-queue series stop at 25 queues, so the total is the server's.
  const depthRows = createMemo(() => {
    const { totals = [], queues = [] } = queueQuery.data ?? {};
    if (queues.length === 0 && totals.every((p) => p.size === 0)) return [];
    return withLabels(deepest(inRange(sampled(totals, (p) => p.size === 0), range()), 16));
  });
  const maxDepth = createMemo(() => Math.max(0, ...depthRows().map((r) => r.size)));

  // % Total compares each top job against the full returned volume — the
  // jobs.slice(0, 6) trims the displayed rows only; computing the total off
  // the slice would let three jobs at 30/30/30 each report 33%.
  const allJobs = createMemo(() =>
    (metricsQuery.data?.top_jobs ?? [])
      .map((j) => ({ klass: j.klass, count: j.processed }))
      .sort((a, b) => b.count - a.count),
  );
  const jobsTotal = createMemo(() => allJobs().reduce((s, j) => s + j.count, 0));
  const jobs = createMemo(() => allJobs().slice(0, 6));

  // A count the server never sent is unknown, not zero: "0 processed, no
  // workers" during an API outage reads as a dead fleet.
  const stat = (key: 'processed' | 'failed' | 'processes') => {
    const n = statsQuery.data?.[key];
    return typeof n === 'number' ? formatNumber(n) : '—';
  };
  // The queue whose oldest job has waited longest. `stats.latency` covers only
  // `default`; a paused queue is waiting because someone asked it to.
  const slowest = createMemo(() =>
    (statsQuery.data?.queues ?? [])
      .filter((q) => !q.paused)
      .reduce<{ name: string; latency: number } | null>((worst, q) => (q.latency > (worst?.latency ?? 0) ? q : worst), null),
  );
  // Same for the panels: a failed load with nothing cached is an error, and
  // only a successful empty answer is "no data".
  const failed = (q: { isError: boolean; data: unknown }) => q.isError && q.data === undefined;
  const outdated = () => [statsQuery, historyQuery, metricsQuery, queueQuery].some((q) => q.isError && q.data !== undefined);
  const loadError = (height: number) => (
    <div class="empty-state" style={{ height: `${height}px`, display: 'grid', 'place-items': 'center', color: 'var(--danger)' }}>
      {t('common.error')}
    </div>
  );

  return (
    <div class="obs">
      <PageHeader icon="chart-line" title={t('nav.metrics')} summary={t('summaries.metrics')} />
      <RefreshError when={outdated()} />
      <div class="obs-toolbar">
        <span class="obs-toolbar__label"><Icon name="calendar" /> {t('metrics.time_range')}</span>
        <div class="obs-seg" role="tablist" aria-label={t('metrics.time_range')}>
          <For each={RANGES}>
            {(r, i) => (
              <button
                role="tab"
                aria-selected={ariaBool(i() === rangeIdx())}
                class={i() === rangeIdx() ? 'is-active' : ''}
                onClick={() => setRangeIdx(i())}
              >
                {r.key}
              </button>
            )}
          </For>
        </div>
      </div>

      <div class="obs-metrics">
        <div class="obs-card obs-metric">
          <div class="obs-metric__head">
            <span class="obs-mono">{t('metrics.total_processed')}</span>
            <Icon name="circle-check" class="obs-metric__icon" />
          </div>
          <span class="obs-metric__value">
            {stat('processed')}
            <Delta minutes={minutesQuery.data?.series} stat="processed" goodWhenUp />
          </span>
          <span class="obs-metric__sub">{t('metrics.across_all_queues')}</span>
        </div>
        <div class="obs-card obs-metric">
          <div class="obs-metric__head">
            <span class="obs-mono">{t('metrics.failed_jobs')}</span>
            <Icon name="triangle-exclamation" class="obs-metric__icon" />
          </div>
          <span class="obs-metric__value">
            {stat('failed')}
            <Delta minutes={minutesQuery.data?.series} stat="failed" goodWhenUp={false} />
          </span>
          <span class="obs-metric__sub">{t('metrics.failed_hint')}</span>
        </div>
        <div class="obs-card obs-metric">
          <div class="obs-metric__head">
            <span class="obs-mono">{t('metrics.worst_latency')}</span>
            <Icon name="stopwatch" class="obs-metric__icon" />
          </div>
          <span class="obs-metric__value">{statsQuery.data?.queues ? formatDuration(slowest()?.latency ?? 0) : '—'}</span>
          <span class="obs-metric__sub" title={slowest()?.name}>{slowest()?.name ?? (statsQuery.data ? t('metrics.queues_empty') : '')}</span>
        </div>
        <div class="obs-card obs-metric">
          <div class="obs-metric__head">
            <span class="obs-mono">{t('metrics.active_workers')}</span>
            <Icon name="gears" class="obs-metric__icon" />
          </div>
          <span class="obs-metric__value">{stat('processes')}</span>
          <span class="obs-metric__sub">
            {typeof statsQuery.data?.processes === 'number' ? threadsInUse(statsQuery.data) : ''}
          </span>
        </div>
      </div>

      <div class="obs-card obs-panel">
        <div class="obs-panel__head">
          <div>
            <h2 class="obs-panel__title">{t('metrics.throughput_failures')}</h2>
            <p class="obs-panel__sub">{t('metrics.throughput_sub', { range: range().key })}</p>
          </div>
          <div class="obs-legend">
            <span><i class="dot dot--processed" /> {t('dashboard.processed')}</span>
            <span><i class="dot dot--failed" /> {t('dashboard.failed')}</span>
          </div>
        </div>
        <div class="obs-chartbox">
          <Show when={!historyQuery.isPending} fallback={<ChartLoader height={300} />}>
            <Show
              when={hasThroughput()}
              fallback={
                <Show when={!failed(historyQuery)} fallback={loadError(300)}>
                  <div class="empty-state" style={{ height: '300px', display: 'grid', 'place-items': 'center' }}>
                    {t('dashboard.no_history')}
                  </div>
                </Show>
              }
            >
              <AreaChart
                data={series()}
                height={300}
                unit={t(`metrics.per_${range().bucket}`)}
                yDecimals={false}
                xMinTickGap={56}
                series={[
                  { key: 'processed', name: t('dashboard.processed'), stroke: 'var(--mono-1)', strokeWidth: 2, fill: 'gradient' },
                  { key: 'failed', name: t('dashboard.failed'), stroke: 'var(--mono-3)', strokeWidth: 1.5, strokeDasharray: '5 4', fill: 'none' },
                ]}
              />
            </Show>
          </Show>
        </div>
      </div>

      <div class="obs-grid2">
        <div class="obs-card obs-panel">
          <div class="obs-panel__head">
            <h2 class="obs-panel__title" style={{ 'font-size': '18px' }}>{t('metrics.queue_depth')}</h2>
            <span class="obs-mono">{maxDepth() > 0 ? t('metrics.peak', { n: formatNumber(maxDepth()) }) : ''}</span>
          </div>
          <div class="obs-chartbox">
            <Show when={!queueQuery.isPending} fallback={<ChartLoader height={240} />}>
              <Show
                when={depthRows().length > 0}
                fallback={
                  <Show when={!failed(queueQuery)} fallback={loadError(240)}>
                    <div class="empty-state" style={{ height: '240px', display: 'grid', 'place-items': 'center' }}>
                      {t('metrics.no_queue_history')}
                    </div>
                  </Show>
                }
              >
                <BarChart
                  data={depthRows().map((r) => ({
                    label: r.label,
                    value: r.size,
                    color: r.size === maxDepth() && maxDepth() > 0 ? 'var(--mono-1)' : 'var(--mono-6)',
                  }))}
                  height={240}
                  name={t('metrics.queue_depth')}
                  yDecimals={false}
                  xMinTickGap={40}
                />
              </Show>
            </Show>
          </div>
        </div>

        <div class="obs-card obs-table">
          <div class="obs-table__head">
            <h2 class="obs-table__title" style={{ 'font-size': '18px' }}>{t('metrics.top_job_types')}</h2>
          </div>
          <Show when={!metricsQuery.isPending} fallback={<ChartLoader height={240} />}>
            <Show
              when={jobs().length > 0}
              fallback={
                <Show when={!failed(metricsQuery)} fallback={loadError(240)}>
                  <div class="obs-empty">{t('common.empty')}</div>
                </Show>
              }
            >
              <div class="obs-tablescroll">
                <table>
                  <thead>
                    <tr>
                      <th>{t('metrics.job_class')}</th>
                      <th style={{ 'text-align': 'end' }}>{t('table.count')}</th>
                      <th style={{ 'text-align': 'end' }}>{t('metrics.pct_total')}</th>
                    </tr>
                  </thead>
                  <tbody>
                    <For each={jobs()}>
                      {(j, i) => (
                        <tr>
                          <td style={{ color: 'var(--obs-text)' }} title={j.klass}>
                            <button
                              type="button"
                              class="obs-jobbtn"
                              onClick={() => setDrilldownKlass(j.klass)}
                              title={t('metrics.view_job_detail')}
                            >
                              <span class="obs-jobdot" style={{ background: JOB_DOTS[i() % JOB_DOTS.length] }} />
                              {truncate(j.klass.split('::').pop() ?? j.klass, 36)}
                            </button>
                          </td>
                          <td style={{ 'text-align': 'end', 'font-variant-numeric': 'tabular-nums' }}>{formatNumber(j.count)}</td>
                          <td class="obs-pct" style={{ 'text-align': 'end' }}>
                            {jobsTotal() > 0 ? Math.round((j.count / jobsTotal()) * 100) : 0}%
                          </td>
                        </tr>
                      )}
                    </For>
                  </tbody>
                </table>
              </div>
            </Show>
          </Show>
        </div>
      </div>

      <QueueLatencyHistory range={range()} />
      <HistoricalSnapshots />

      <JobMetricsModal klass={drilldownKlass()} hours={range().hours} onClose={closeDrilldown} />
    </div>
  );
}

// Per-job-class drill-down (#29): clicking a Top Job Types row opens this
// modal, which hits the previously-unused GET /api/metrics/:klass with the
// same window as the toolbar range so the chart matches what's on screen.
function JobMetricsModal(props: { klass: string | null; hours: number; onClose: () => void }) {
  const data = useQuery(() => ({
    queryKey: ['metrics-job', props.klass, props.hours],
    queryFn: () => getJSON<JobMetricsResponse>(`${basePath()}/api/metrics/${encodeURIComponent(props.klass!)}?hours=${props.hours}`),
    enabled: props.klass !== null,
  }));

  const rows = createMemo(() =>
    withLabels(rolledUp((data.data?.series ?? []).map((p) => ({ at: p.at, processed: p.p, failed: p.f })))),
  );
  const hasData = createMemo(() => rows().some((r) => r.processed > 0 || r.failed > 0));
  const totals = createMemo(() =>
    (data.data?.series ?? []).reduce((acc, p) => ({ processed: acc.processed + p.p, failed: acc.failed + p.f }), { processed: 0, failed: 0 }),
  );

  return (
    <Modal open={props.klass !== null} onClose={props.onClose} title={props.klass ?? ''} width={720}>
      <Show when={props.klass}>
        <div style={{ display: 'flex', gap: '1.5rem', 'margin-bottom': '1rem' }}>
          <div>
            <div class="obs-mono">{t('dashboard.processed')}</div>
            <div style={{ 'font-size': '18px', 'font-weight': 600 }}>{formatNumber(totals().processed)}</div>
          </div>
          <div>
            <div class="obs-mono">{t('dashboard.failed')}</div>
            <div style={{ 'font-size': '18px', 'font-weight': 600, color: 'var(--danger)' }}>{formatNumber(totals().failed)}</div>
          </div>
        </div>
        <Show when={!data.isPending} fallback={<ChartLoader height={240} />}>
          <Show
            when={!data.isError}
            fallback={<div class="empty-state" style={{ height: '240px', display: 'grid', 'place-items': 'center' }}>{t('common.error')}</div>}
          >
            <Show
              when={hasData()}
              fallback={<div class="empty-state" style={{ height: '240px', display: 'grid', 'place-items': 'center' }}>{t('dashboard.no_history')}</div>}
            >
              <LineChart
                data={rows()}
                height={240}
                unit={t('metrics.per_10m')}
                yDecimals={false}
                xMinTickGap={48}
                legend
                series={[
                  { key: 'processed', name: t('dashboard.processed'), stroke: 'var(--mono-1)', strokeWidth: 2 },
                  { key: 'failed', name: t('dashboard.failed'), stroke: 'var(--mono-3)', strokeWidth: 1.5 },
                ]}
              />
            </Show>
          </Show>
        </Show>
      </Show>
    </Modal>
  );
}

// Per-queue head-of-line latency over the selected window (Ent Historical tab,
// §5.2) — kept below the mock layout so the feature isn't lost.
function QueueLatencyHistory(props: { range: (typeof RANGES)[number] }) {
  const data = useQuery(() => ({
    queryKey: ['queue-history', props.range.bucket, props.range.window],
    queryFn: () => getJSON<QueueHistoryResponse>(`${basePath()}/api/queue-history/${props.range.bucket}?window=${props.range.window}`),
    refetchInterval: 30000,
  }));

  const queues = createMemo(() => data.data?.queues ?? []);
  // Dots in a queue name (`emails.critical`) were a nested-object-accessor
  // hazard in recharts, so we pivot through synthetic `queue_<i>` keys and carry
  // the real queue name for the legend + tooltip.
  const queueKeys = createMemo(() => queues().map((q, i) => ({ key: `queue_${i}`, name: q.name })));
  const ats = createMemo(() => queues()[0]?.points.map((p) => p.at) ?? []);
  const idle = (row: Record<string, number>) => queueKeys().every((q) => row[q.key] === 0);
  const rows = createMemo<Datum[]>(() => {
    const points = ats().map((at, i) => {
      const row: Record<string, number> & { at: number } = { at };
      queues().forEach((q, qi) => { row[queueKeys()[qi].key] = q.points[i]?.latency ?? 0; });
      return row;
    });
    return withLabels(inRange(sampled(points, idle), props.range));
  });
  const lineSeries = createMemo(() =>
    queueKeys().map((q, i) => ({ key: q.key, name: q.name, stroke: queueColor(i), strokeWidth: 2 })),
  );
  const hasData = createMemo(() => rows().some((row) => queueKeys().some((q) => Number(row[q.key]) > 0)));

  return (
    <Show when={hasData()}>
      <div class="obs-card obs-panel">
        <div class="obs-panel__head">
          <h2 class="obs-panel__title" style={{ 'font-size': '18px' }}>{t('metrics.queue_latency_seconds')}</h2>
        </div>
        <div class="obs-chartbox">
          <LineChart data={rows()} series={lineSeries()} height={240} legend xMinTickGap={48} />
        </div>
      </div>
    </Show>
  );
}

interface Snapshot {
  at: number;
  [field: string]: number;
}
const CUMULATIVE_FIELDS = new Set(['processed', 'failures']);

function HistoricalSnapshots() {
  const data = useQuery(() => ({
    queryKey: ['history-snapshots'],
    queryFn: () => getJSON<{ snapshots: Snapshot[] }>(`${basePath()}/api/history/snapshots?limit=1000`),
    refetchInterval: 30000,
  }));

  const snapshots = createMemo(() => data.data?.snapshots ?? []);
  const fields = createMemo(() =>
    Array.from(
      new Set(
        snapshots().flatMap((s) =>
          Object.keys(s).filter((k) => k !== 'at' && !CUMULATIVE_FIELDS.has(k) && typeof s[k] === 'number'),
        ),
      ),
    ),
  );
  const rows = createMemo<Datum[]>(() => withLabels(snapshots()));
  const lineSeries = createMemo(() =>
    fields().map((f, i) => ({ key: f, name: f, stroke: queueColor(i), strokeWidth: 2 })),
  );

  return (
    <Show when={snapshots().length > 0 && fields().length > 0}>
      <div class="obs-card obs-panel">
        <div class="obs-panel__head">
          <h2 class="obs-panel__title" style={{ 'font-size': '18px' }}>{t('metrics.historical_snapshots')}</h2>
        </div>
        <div class="obs-chartbox">
          <LineChart data={rows()} series={lineSeries()} height={240} legend yDecimals={false} xMinTickGap={48} />
        </div>
      </div>
    </Show>
  );
}
