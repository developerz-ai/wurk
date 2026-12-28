import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { screen, waitFor, fireEvent } from '@solidjs/testing-library';
import Metrics from './Metrics';
import { renderPage } from '../test-page';
import { t } from '../i18n';
import { formatDuration } from '../utils';

// Stub the hand-rolled SVG charts so chart logic (one series per queue/field,
// pivoted rows) is observable without a real layout — the charts need a measured
// container width to render under jsdom. Each series' `name ?? key` is rendered
// into a distinct testid so the per-queue latency lines and the throughput area
// series can be told apart, mirroring the old recharts <Line>/<Area> mock.
vi.mock('../components/charts', () => {
  type Series = { key: string; name?: string };
  return {
    AreaChart: (props: { series: Series[] }) => (
      <div data-testid="areachart">
        {props.series.map((s) => (
          <span data-testid="area">{s.name ?? s.key}</span>
        ))}
      </div>
    ),
    LineChart: (props: { series: Series[] }) => (
      <div data-testid="linechart">
        {props.series.map((s) => (
          <span data-testid="line">{s.name ?? s.key}</span>
        ))}
      </div>
    ),
    BarChart: (props: { data: { label: string; value: number }[] }) => (
      <div data-testid="barchart">
        {props.data.map((d) => (
          <span data-testid="bar">{`${d.label} = ${d.value}`}</span>
        ))}
      </div>
    ),
  };
});

function renderMetrics(path = '/metrics') {
  return renderPage(path, ['/metrics', '/metrics/:klass'], Metrics, { toasts: false });
}

// The Metrics toolbar's four range tabs, as the exact URLs they request.
// The mock dispatches on the whole URL string, so a corrupted bucket or a
// dropped query parameter lands on an unmapped URL instead of quietly
// matching a substring — the panel it feeds stays empty and the test fails.
const RANGE_URLS = [
  { bucket: '1m', window: '24h', windowSeconds: 86_400, hours: 1 },
  { bucket: '1m', window: '24h', windowSeconds: 86_400, hours: 24 },
  { bucket: '5m', window: '7d', windowSeconds: 604_800, hours: 168 },
  { bucket: '1h', window: '30d', windowSeconds: 2_592_000, hours: 720 },
];

// Route the component's fetches by their exact URL. Defaults render an
// empty-but-valid page; each test overrides the payload it cares about.
// Every requested URL is recorded on `urls`, so a test can pin the strings
// the page asks for rather than only what it renders.
function mockFetch(
  opts: {
    queueHistory?: unknown;
    snapshots?: unknown[];
    topJobs?: unknown[];
    series?: unknown[];
    stats?: unknown;
  } = {},
) {
  const { queueHistory = { bucket: '1m', window: 86400, queues: [] }, snapshots = [], topJobs = [], series = [], stats = {} } = opts;

  const bodies = new Map<string, unknown>([
    ['/wurk/api/stats', stats],
    ['/wurk/api/history/snapshots?limit=1000', { snapshots }],
  ]);
  for (const r of RANGE_URLS) {
    bodies.set(`/wurk/api/history/${r.bucket}?window=${r.window}`, { bucket: r.bucket, window: r.windowSeconds, series });
    bodies.set(`/wurk/api/metrics?hours=${r.hours}`, { minutes: r.hours * 60, top_jobs: topJobs });
    bodies.set(`/wurk/api/queue-history/${r.bucket}?window=${r.window}`, queueHistory);
  }

  const urls: string[] = [];
  const fetchMock = vi.fn((url: string) => {
    urls.push(url);
    // An unmapped URL is one the page should never ask for (or one whose
    // shape drifted): answer with an empty body so nothing renders from it
    // and the recorded-URL assertion reports the mismatch.
    const body = bodies.get(url) ?? {};
    return Promise.resolve({ ok: true, status: 200, json: () => Promise.resolve(body) } as Response);
  });
  return Object.assign(fetchMock, { urls });
}

describe('Metrics page', () => {
  beforeEach(() => {
    vi.stubGlobal('fetch', mockFetch({ stats: { processed: 100, failed: 5, latency: 1.2, processes: 4 } }));
  });
  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it('gives the document exactly one h1', async () => {
    // Not just "a heading exists": this page began at h2 for a while, because it was
    // one of two that skipped <PageHeader>. Rendered, not read from the source.
    const { container } = renderMetrics();
    await screen.findByText('Total Processed');
    const h1s = container.querySelectorAll('h1');
    expect(h1s).toHaveLength(1);
    expect(h1s[0]?.textContent).toBe('Metrics');
  });

  it('renders the four metric cards', async () => {
    renderMetrics();
    expect(await screen.findByText('Total Processed')).toBeInTheDocument();
    expect(screen.getByText('Failed Jobs')).toBeInTheDocument();
    expect(screen.getByText(t('metrics.worst_latency'))).toBeInTheDocument();
    expect(screen.getByText('Active Workers')).toBeInTheDocument();
  });

  // `stats.latency` is the `default` queue's alone, so it can read 0 while
  // another queue has waited an hour. A paused queue waits on purpose.
  it('shows the longest wait among the queues that are running, and names it', async () => {
    const queue = (name: string, latency: number, paused = false) => ({ name, size: 1, latency, paused });
    vi.stubGlobal(
      'fetch',
      mockFetch({
        stats: {
          processed: 100, failed: 5, latency: 0, processes: 4,
          queues: [queue('default', 0), queue('critical', 1187), queue('mailers', 40), queue('thumbnails', 90_000, true)],
        },
      }),
    );
    renderMetrics();

    const tile = (await screen.findByText(t('metrics.worst_latency'))).closest('.obs-metric')!;
    await waitFor(() => expect(tile).toHaveTextContent(formatDuration(1187)));
    expect(tile).toHaveTextContent('critical');
  });

  it('renders the throughput, queue depth, and top-job sections', async () => {
    renderMetrics();
    expect(await screen.findByText('Throughput & Failures')).toBeInTheDocument();
    expect(screen.getByText('Queue Depth')).toBeInTheDocument();
    expect(screen.getByText('Top Job Types (Volume)')).toBeInTheDocument();
  });

  it('lists top job types with their share of total volume', async () => {
    vi.stubGlobal(
      'fetch',
      mockFetch({
        stats: { processed: 100, failed: 5, latency: 1.2, processes: 4 },
        topJobs: [
          { klass: 'App::FooJob', processed: 100, failed: 20, runtime_ms: 0 },
          { klass: 'BarJob', processed: 50, failed: 0, runtime_ms: 0 },
        ],
      }),
    );
    renderMetrics();
    // `processed` already counts failures (Sidekiq's `p`), so volume is
    // processed alone: foo = 100, bar = 50, total = 150 → 67% / 33%.
    expect(await screen.findByText('FooJob')).toBeInTheDocument();
    expect(screen.getByText('67%')).toBeInTheDocument();
    expect(screen.getByText('33%')).toBeInTheDocument();
  });

  it('shows the throughput empty state when there is no history', async () => {
    renderMetrics();
    await waitFor(() => expect(screen.getByText(/No history yet/i)).toBeInTheDocument());
  });

  it('switches the time range when a segment is clicked', async () => {
    renderMetrics();
    const btn = await screen.findByRole('tab', { name: '24h' });
    fireEvent.click(btn);
    await waitFor(() => expect(btn.getAttribute('aria-selected')).toBe('true'));
  });
});

describe('Metrics — queue latency history', () => {
  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it('renders one latency line per queue when data exists', async () => {
    const at = 1_781_000_000;
    vi.stubGlobal(
      'fetch',
      mockFetch({
        stats: { processed: 1, failed: 0, latency: 0, processes: 1 },
        queueHistory: {
          bucket: '1m',
          window: 86400,
          queues: [
            { name: 'default', points: [{ at, size: 5, latency: 1.2 }] },
            { name: 'critical', points: [{ at, size: 2, latency: 0.4 }] },
          ],
        },
      }),
    );
    renderMetrics();
    expect(await screen.findByText('Queue Latency (seconds)')).toBeInTheDocument();
    const lines = screen.getAllByTestId('line').map((n) => n.textContent);
    expect(lines).toContain('default');
    expect(lines).toContain('critical');
  });

  it('hides the latency section when there is no queue latency', async () => {
    vi.stubGlobal('fetch', mockFetch({ stats: { processed: 1, failed: 0, latency: 0, processes: 1 } }));
    renderMetrics();
    await screen.findByText('Throughput & Failures');
    expect(screen.queryByText('Queue Latency (seconds)')).toBeNull();
  });
});

describe('Metrics — historical snapshots', () => {
  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it('is hidden when the history:metrics stream is empty', async () => {
    vi.stubGlobal('fetch', mockFetch({ stats: { processed: 1, failed: 0, latency: 0, processes: 1 } }));
    renderMetrics();
    await screen.findByText('Throughput & Failures');
    expect(screen.queryByText('Historical Snapshots')).toBeNull();
  });

  it('charts the backlog gauge fields and hides the cumulative counters', async () => {
    const snapshots = [{ at: 1_781_000_000, processed: 100, failures: 2, enqueued: 5, dead: 1 }];
    vi.stubGlobal('fetch', mockFetch({ stats: { processed: 1, failed: 0, latency: 0, processes: 1 }, snapshots }));
    renderMetrics();
    expect(await screen.findByText('Historical Snapshots')).toBeInTheDocument();
    const lines = screen.getAllByTestId('line').map((n) => n.textContent);
    expect(lines).toContain('enqueued');
    expect(lines).toContain('dead');
    expect(lines).not.toContain('processed');
    expect(lines).not.toContain('failures');
  });
});

describe('Metrics — requested API URLs', () => {
  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it('requests the queue history with the range bucket and the window parameter', async () => {
    const at = 1_781_000_000;
    const fetchMock = mockFetch({
      stats: { processed: 1, failed: 0, latency: 0, processes: 1 },
      queueHistory: {
        bucket: '5m',
        window: 604_800,
        queues: [{ name: 'default', points: [{ at, size: 5, latency: 1.2 }] }],
        totals: [{ at, size: 5 }],
      },
    });
    vi.stubGlobal('fetch', fetchMock);
    renderMetrics();
    // Wait for both queue-history panels to render. The assertions
    // below are about the recorded URLs, so their render gates must not be
    // able to suppress them when the requested URL is wrong.
    await screen.findByText('Queue Latency (seconds)');
    await waitFor(() => expect(screen.getByTestId('barchart')).toBeInTheDocument());

    const urls = fetchMock.urls;
    // The depth panel and the latency panel share one query, so the page
    // fetches the queue history once (a production HAR caught it twice): the
    // range's bucket in the path, with the window as a parameter.
    expect(urls.filter((u) => u.startsWith('/wurk/api/queue-history/'))).toEqual([
      '/wurk/api/queue-history/5m?window=7d',
    ]);
    // Nothing else the default range requests may drift either.
    expect([...new Set(urls)].sort()).toEqual([
      '/wurk/api/history/1m?window=24h',
      '/wurk/api/history/5m?window=7d',
      '/wurk/api/history/snapshots?limit=1000',
      '/wurk/api/metrics?hours=168',
      '/wurk/api/queue-history/5m?window=7d',
      '/wurk/api/stats',
    ]);
  });

  it('requests the historical snapshots with their limit parameter', async () => {
    const fetchMock = mockFetch({
      stats: { processed: 1, failed: 0, latency: 0, processes: 1 },
      snapshots: [{ at: 1_781_000_000, processed: 100, failures: 2, enqueued: 5, dead: 1 }],
    });
    vi.stubGlobal('fetch', fetchMock);
    renderMetrics();
    // The panel renders only after the snapshots response lands.
    expect(await screen.findByText('Historical Snapshots')).toBeInTheDocument();

    expect(fetchMock.urls.filter((u) => u.startsWith('/wurk/api/history/snapshots'))).toEqual([
      '/wurk/api/history/snapshots?limit=1000',
    ]);
  });
});

describe('Metrics when the API is failing', () => {
  afterEach(() => vi.unstubAllGlobals());

  it('says so, instead of reporting zero jobs, no workers and no history', async () => {
    vi.stubGlobal(
      'fetch',
      vi.fn(async () => ({ ok: false, status: 503, json: async () => ({ error: 'redis_unavailable' }) }) as Response),
    );
    renderMetrics();

    // Throughput, queue depth and top job types each report the failure.
    await waitFor(() => expect(screen.getAllByText(t('common.error'))).toHaveLength(3));
    expect(screen.queryByText(t('dashboard.no_history'))).toBeNull();
    expect(screen.queryByText(t('metrics.no_queue_history'))).toBeNull();
    expect(screen.queryByText(t('metrics.no_workers'))).toBeNull();
    expect(screen.queryByText('0')).toBeNull();
    // processed, failed, latency, workers
    expect(screen.getAllByText('—')).toHaveLength(4);
  });
});

describe('Metrics queue depth', () => {
  afterEach(() => vi.unstubAllGlobals());

  // The per-queue series name the first 25 queues only; the 26th held the jobs.
  it('charts the total over all queues, not over the ones listed', async () => {
    const points = [0, 300, 600].map((at) => ({ at, size: 0, latency: 0 }));
    const totals = [40, 50, 0].map((size, i) => ({ at: i * 300, size }));
    vi.stubGlobal('fetch', mockFetch({ queueHistory: { bucket: '5m', window: 604800, queues: [{ name: 'a', points }], totals } }));
    renderMetrics();
    expect(await screen.findByText('peak 50')).toBeInTheDocument();
  });

  const MINUTE = 60;
  const from = Math.floor(Date.now() / 1000 / MINUTE) * MINUTE - 1440 * MINUTE;
  // A day of minutes at 10 jobs, but for the ones named.
  const day = (spikes: Record<number, number>) => Array.from({ length: 1440 }, (_, i) => ({ at: from + i * MINUTE, size: spikes[i] ?? 10 }));
  const show = async (range: string, totals: { at: number; size: number }[], latency: Record<number, number> = {}) => {
    const queues = [{ name: 'mailers', points: totals.map((p, i) => ({ ...p, latency: latency[i] ?? 0 })) }];
    vi.stubGlobal('fetch', mockFetch({ queueHistory: { bucket: '1m', window: 86400, queues, totals } }));
    renderMetrics();
    fireEvent.click(await screen.findByRole('tab', { name: range }));
    await waitFor(() => expect(screen.getAllByTestId('bar').length).toBeGreaterThan(1));
  };

  // 16 single minutes out of a day drew 16 bars of 10 through this incident.
  it('shows a spike that falls between two bars', async () => {
    await show('24h', day({ 700: 40_000 }));
    expect(screen.getByText('peak 40,000')).toBeInTheDocument();
    const bars = screen.getAllByTestId('bar').map((n) => n.textContent!);
    expect(bars).toHaveLength(16);
    expect(bars.filter((text) => text.endsWith('= 40000'))).toHaveLength(1);
  });

  it('covers the last hour, not the day, on the 1h range', async () => {
    await show('1h', day({ 700: 40_000, 1420: 30 }), { 700: 600 });
    expect(screen.getByText('peak 30')).toBeInTheDocument();
    expect(screen.queryByText(t('metrics.queue_latency_seconds'))).toBeNull();
  });

  it('dates the buckets of a week', async () => {
    const totals = Array.from({ length: 2016 }, (_, i) => ({ at: from - (2016 - i) * 300, size: 5 }));
    await show('7d', totals);
    for (const bar of screen.getAllByTestId('bar')) expect(bar.textContent).toMatch(/^\d+\/\d+, \d\d:\d\d = 5$/);
  });
});

describe('Metrics tile captions', () => {
  afterEach(() => vi.unstubAllGlobals());

  it('says how many threads are in use and that no job is waiting', async () => {
    vi.stubGlobal('fetch', mockFetch({ stats: { processed: 1, failed: 0, processes: 3, busy: 24, concurrency: 60, queues: [] } }));
    renderMetrics();
    expect(await screen.findByText('24 of 60 threads')).toBeInTheDocument();
    expect(screen.getByText('Active queues are empty')).toBeInTheDocument();
  });
});
