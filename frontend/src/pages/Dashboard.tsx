import { useQuery } from '../query';
import { createSignal, createMemo, onSettled, For, Show, Switch, Match } from 'solid-js';
import { useSearchParams } from '@solidjs/router';
import { AreaChart } from '../components/charts';
import { PageHeader } from '../components/PageHeader';
import { Skeleton, SkeletonCards, SkeletonTable } from '../components/Skeleton';
import { t } from '../i18n';
import { useSSE } from '../hooks/useSSE';
import { formatBucket, formatDuration, formatNumber } from '../utils';
import { timeZone } from '../tz';
import { appHref, basePath } from '../basePath';
import { getJSON } from '../http';
import Icon from '../components/Icon';
import { HealthNotices } from '../components/HealthNotices';
import { ariaBool } from '../aria';

interface StatsData {
  processed: number;
  failed: number;
  expired: number;
  busy: number;
  enqueued: number;
  retries: number;
  scheduled: number;
  dead: number;
  processes: number;
  latency: number;
  queues: Array<{ name: string; size: number; latency: number; paused: boolean }>;
}

interface HistoryPoint {
  at: number;
  processed: number;
  failed: number;
}

interface HistoryResponse {
  bucket: string;
  window: number;
  series: HistoryPoint[];
}

// Throughput change over the trailing hour vs the hour before it, derived from
// the same buckets the chart plots — no extra request, no fabricated number.
function hourlyDeltaPct(series: HistoryPoint[], key: 'processed' | 'failed'): number | null {
  if (series.length < 2) return null;
  const now = series[series.length - 1].at;
  let cur = 0;
  let prev = 0;
  for (const p of series) {
    if (p.at > now - 3600) cur += p[key];
    else if (p.at > now - 7200) prev += p[key];
  }
  if (prev === 0) return cur === 0 ? null : 100;
  return Math.round(((cur - prev) / prev) * 100);
}

// Range buttons → rollup bucket + retention window, matching the Metrics page.
// "1h" reuses the 1m/24h rollup and slices client-side; the rest map 1:1 to a
// stored window. `desc_key` is an i18n path (resolved via t()) so the panel
// subtitle localizes alongside the rest of the dashboard copy.
const RANGES = [
  { key: '1h', bucket: '1m', window: '24h', slice: 60, desc_key: 'dashboard.range_1h_desc' },
  { key: '24h', bucket: '1m', window: '24h', desc_key: 'dashboard.range_24h_desc' },
  { key: '7d', bucket: '5m', window: '7d', desc_key: 'dashboard.range_7d_desc' },
  { key: '30d', bucket: '1h', window: '30d', desc_key: 'dashboard.range_30d_desc' },
] as const;

// Sidekiq Web's `GET /?days=N` (free §25.4, N in 1..180) opens the narrowest
// range that covers N days. History is kept for 30 days, so anything longer
// opens the 30d range.
export function rangeIndexForDays(days: string | undefined): number {
  const n = Number(days);
  if (!Number.isInteger(n) || n < 1 || n > 180) return 0;
  return n === 1 ? 1 : n <= 7 ? 2 : 3;
}

function DeltaSub(props: { pct: number | null; goodWhenUp: boolean }) {
  return (
    <Show when={props.pct !== null} fallback={<span class="obs-metric__sub">{t('dashboard.vs_last_hour')}</span>}>
      {(() => {
        const up = () => props.pct! >= 0;
        const good = () => up() === props.goodWhenUp;
        return (
          <span class="obs-metric__sub">
            <span class={good() ? 'up' : 'down'}>
              {up() ? '▲' : '▼'} {up() ? '+' : ''}{props.pct}%
            </span>{' '}
            {t('dashboard.vs_last_hour')}
          </span>
        );
      })()}
    </Show>
  );
}

export default function Dashboard() {
  const sse = useSSE();
  const [searchParams] = useSearchParams<{ days?: string }>();
  const [rangeIdx, setRangeIdx] = createSignal(rangeIndexForDays(searchParams.days)); // default 1h
  const range = () => RANGES[rangeIdx()];

  onSettled(() => {
    document.title = `${t('nav.dashboard')} — Wurk`;
  });

  const statsQuery = useQuery(() => ({
    queryKey: ['stats'],
    queryFn: () => getJSON<StatsData>(`${basePath()}/api/stats`),
    enabled: !sse.connected(),
    refetchInterval: sse.connected() ? false : 5000,
  }));

  // Throughput for the Performance Insight chart over the selected range (same
  // source as Metrics).
  const historyQuery = useQuery(() => ({
    queryKey: ['history', range().bucket, range().window],
    queryFn: () =>
      getJSON<HistoryResponse>(`${basePath()}/api/history/${range().bucket}?window=${range().window}`),
    refetchInterval: 30000,
  }));

  // Newest wins. The stream's last snapshot outlives the stream — Nav holds it
  // open for the app's lifetime — so once it drops, a poll that landed after
  // that snapshot has to replace it, or the cards freeze at the moment it died.
  const stats = (): StatsData | null => {
    const live = sse.stats();
    const polled = statsQuery.data;
    if (!live || !polled) return live ?? polled ?? null;
    return statsQuery.dataUpdatedAt > sse.statsAt() ? polled : live;
  };
  // Delta math needs the prior-hour buckets, so keep the full history for
  // hourlyDeltaPct() and slice only for chart rendering. Slicing first would
  // drop the comparison window on the 1h tab and force the 100% fallback.
  const fullSeries = createMemo(() =>
    (historyQuery.data?.series ?? []).map((p) => ({ ...p, label: formatBucket(p.at, range().bucket, timeZone) })),
  );
  const series = createMemo(() => {
    const r = range();
    const sliceN = 'slice' in r ? r.slice : undefined;
    return sliceN ? fullSeries().slice(-sliceN) : fullSeries();
  });
  const hasHistory = createMemo(() => series().some((p) => p.processed > 0 || p.failed > 0));

  // One definition, rendered by every branch. The page's <h1> lives here, so a
  // branch that omits it leaves the document untitled — which is how the dashboard
  // lost its heading in the first place. A component rather than a shared element:
  // each branch mounts its own node instead of moving one between them.
  const Header = () => (
    <PageHeader icon="gauge-high" title={t('nav.dashboard')} summary={t('summaries.dashboard')} />
  );

  return (
    <Switch>
      <Match when={statsQuery.isLoading && !stats()}>
        <div class="obs">
          <Header />
          <SkeletonCards count={4} />
          <SkeletonTable rows={6} cols={4} />
        </div>
      </Match>
      <Match when={statsQuery.isError && !stats()}>
        <div class="obs">
          <Header />
          <div class="empty-state" style={{ color: 'var(--danger)' }}>{t('common.error')}</div>
        </div>
      </Match>
      <Match when={!stats()}>
        <div class="obs">
          <Header />
          <div class="empty-state">{t('common.empty')}</div>
        </div>
      </Match>
      <Match when={stats()}>
        {(s) => (
          <div class="obs">
            <Header />
            <HealthNotices />
            <div class="obs-metrics">
              <a class="obs-card obs-metric obs-card--link" href={appHref('/metrics')}>
                <div class="obs-metric__head">
                  <span class="obs-mono">{t('dashboard.processed')}</span>
                  <Icon name="circle-check" class="obs-metric__icon" />
                </div>
                <span class="obs-metric__value">
                  {formatNumber(s().processed)}
                </span>
                <DeltaSub pct={hourlyDeltaPct(fullSeries(), 'processed')} goodWhenUp />
                <Icon name="arrow-right" class="obs-card__go" />
              </a>
              <a class="obs-card obs-metric obs-card--link" href={appHref('/retries')}>
                <div class="obs-metric__head">
                  <span class="obs-mono">{t('dashboard.failed')}</span>
                  <Icon name="triangle-exclamation" class="obs-metric__icon" />
                </div>
                <span class="obs-metric__value">
                  {formatNumber(s().failed)}
                </span>
                <DeltaSub pct={hourlyDeltaPct(fullSeries(), 'failed')} goodWhenUp={false} />
                <Icon name="arrow-right" class="obs-card__go" />
              </a>
              <a class="obs-card obs-metric obs-card--link" href={appHref('/dead')}>
                <div class="obs-metric__head">
                  <span class="obs-mono">{t('dashboard.expired')}</span>
                  <Icon name="ban" class="obs-metric__icon" />
                </div>
                <span class="obs-metric__value">
                  {formatNumber(s().expired)}
                </span>
                <span class="obs-metric__sub">{s().expired === 0 ? t('dashboard.stable_threshold') : t('dashboard.above_threshold')}</span>
                <Icon name="arrow-right" class="obs-card__go" />
              </a>
              <a class="obs-card obs-metric obs-card--link" href={appHref('/busy')}>
                <div class="obs-metric__head">
                  <span class="obs-mono">{t('dashboard.busy')}</span>
                  <Icon name="spinner" class="obs-metric__icon" />
                </div>
                <span class="obs-metric__value">
                  {formatNumber(s().busy)}
                </span>
                <span class="obs-metric__sub">{s().busy === 0 ? t('dashboard.system_idle') : t('dashboard.processing')}</span>
                <Icon name="arrow-right" class="obs-card__go" />
              </a>
            </div>

            <div class="obs-card obs-panel">
              <div class="obs-panel__head">
                <div>
                  <h2 class="obs-panel__title">{t('dashboard.performance_insight')}</h2>
                  <p class="obs-panel__sub">{t('dashboard.perf_subtitle', { range: t(range().desc_key) })}</p>
                </div>
                <div class="obs-panel__controls">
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
                  <div class="obs-legend">
                    <span><i class="dot dot--processed" /> {t('dashboard.processed')}</span>
                    <span><i class="dot dot--failed" /> {t('dashboard.failed')}</span>
                  </div>
                </div>
              </div>
              <div class="obs-chartbox">
                <Show when={!historyQuery.isPending} fallback={<Skeleton height={320} />}>
                  <Show
                    when={hasHistory()}
                    fallback={
                      // A failed load with nothing cached is not "no history yet".
                      <Show
                        when={!(historyQuery.isError && historyQuery.data === undefined)}
                        fallback={
                          <div class="empty-state" style={{ height: '320px', display: 'grid', 'place-items': 'center', color: 'var(--danger)' }}>
                            {t('common.error')}
                          </div>
                        }
                      >
                        <div class="empty-state" style={{ height: '320px', display: 'grid', 'place-items': 'center' }}>
                          {t('dashboard.no_history')}
                        </div>
                      </Show>
                    }
                  >
                    <AreaChart
                      data={series()}
                      height={320}
                      xMinTickGap={64}
                      series={[
                        { key: 'processed', name: t('dashboard.processed'), stroke: 'var(--mono-1)', strokeWidth: 2, fill: 'gradient' },
                        { key: 'failed', name: t('dashboard.failed'), stroke: 'var(--mono-3)', strokeWidth: 1.5, strokeDasharray: '5 4', fill: 'none' },
                      ]}
                    />
                  </Show>
                </Show>
              </div>
            </div>

            <div class="obs-stats">
              <a class="obs-card obs-stat obs-card--link" href={appHref('/queues')}>
                <span class="obs-mono">{t('dashboard.enqueued')}</span>
                <span class="obs-stat__value">
                  {formatNumber(s().enqueued)}
                </span>
                <Icon name="arrow-right" class="obs-card__go" />
              </a>
              <a class="obs-card obs-stat obs-card--link" href={appHref('/retries')}>
                <span class="obs-mono">{t('dashboard.retries')}</span>
                <span class="obs-stat__value">
                  {formatNumber(s().retries)}
                </span>
                <Icon name="arrow-right" class="obs-card__go" />
              </a>
              <a class="obs-card obs-stat obs-card--link" href={appHref('/scheduled')}>
                <span class="obs-mono">{t('dashboard.scheduled')}</span>
                <span class="obs-stat__value">
                  {formatNumber(s().scheduled)}
                </span>
                <Icon name="arrow-right" class="obs-card__go" />
              </a>
              <a class="obs-card obs-stat obs-card--link" href={appHref('/dead')}>
                <span class="obs-mono">{t('dashboard.dead')}</span>
                <span class="obs-stat__value">
                  {formatNumber(s().dead)}
                </span>
                <Icon name="arrow-right" class="obs-card__go" />
              </a>
            </div>

            <div class="obs-card obs-table">
              <div class="obs-table__head">
                <h2 class="obs-table__title">{t('table.queues')}</h2>
                <a class="obs-table__link" href={appHref('/queues')}>
                  {t('dashboard.viewAll')} <Icon name="arrow-right" />
                </a>
              </div>
              <Show
                when={s().queues.length > 0}
                fallback={<div class="empty-state">{t('common.empty')}</div>}
              >
                <div class="obs-tablescroll">
                  <table>
                    <thead>
                      <tr>
                        <th>{t('table.name')}</th>
                        <th>{t('table.size')}</th>
                        <th>{t('table.latency')}</th>
                        <th>{t('table.status')}</th>
                      </tr>
                    </thead>
                    <tbody>
                      <For each={s().queues}>
                        {(q) => (
                          <tr>
                            <td style={{ 'font-weight': 500, color: 'var(--obs-text)' }}>{q.name}</td>
                            <td>{formatNumber(q.size)}</td>
                            <td title={`${q.latency.toFixed(3)}s`}>{formatDuration(q.latency)}</td>
                            <td>
                              <Show
                                when={q.paused}
                                fallback={<span class="obs-chip obs-chip--active">{t('dashboard.active')}</span>}
                              >
                                <span class="obs-chip obs-chip--paused">{t('dashboard.paused')}</span>
                              </Show>
                            </td>
                          </tr>
                        )}
                      </For>
                    </tbody>
                  </table>
                </div>
              </Show>
            </div>

            <div class="obs-card obs-cta">
              <span class="obs-cta__icon"><Icon name="bolt" /></span>
              <h2 class="obs-cta__title">{t('dashboard.strapline')}</h2>
              <p class="obs-cta__text">{t('dashboard.tagline')}</p>
              <div class="obs-cta__actions">
                <a class="obs-btn obs-btn--primary" href="https://developerz-ai.github.io/wurk/" target="_blank" rel="noreferrer">
                  <Icon name="download" /> {t('dashboard.install')}
                </a>
                <a class="obs-btn obs-btn--ghost" href="https://github.com/developerz-ai/wurk/wiki" target="_blank" rel="noreferrer">
                  <Icon name="book" /> {t('dashboard.docs')}
                </a>
              </div>
            </div>
          </div>
        )}
      </Match>
    </Switch>
  );
}
