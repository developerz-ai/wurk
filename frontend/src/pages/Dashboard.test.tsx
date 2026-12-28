import { describe, it, expect, vi, afterEach } from 'vitest';
import { screen, waitFor } from '@solidjs/testing-library';
import Dashboard, { rangeIndexForDays } from './Dashboard';
import { t } from '../i18n';
import { requests, renderPage, stubFetch } from '../test-page';

// The charts need a measured container width under jsdom; the dashboard's own
// numbers are what these tests are about, so stub them to a marker element.
vi.mock('../components/charts', () => ({
  AreaChart: () => <div data-testid="areachart" />,
}));

// No EventSource in jsdom, and the live stream is not what is under test.
const sse = vi.hoisted(() => ({ stats: null as unknown, statsAt: 0, connected: false }));
vi.mock('../hooks/useSSE', () => ({
  useSSE: () => ({ stats: () => sse.stats, statsAt: () => sse.statsAt, connected: () => sse.connected }),
}));

const STATS = { processed: 1200, failed: 12, enqueued: 3, busy: 1, scheduled: 4, retries: 0, dead: 2, latency: 0.4, processes: 2, concurrency: 60, expired: 0, queues: [] };
const HISTORY = { bucket: '1m', window: 3600, series: [] };

/** Route every fetch the page makes; `stats` decides which branch renders. */
function mockFetch(stats: 'ok' | 'error' | 'empty') {
  return vi.fn((url: string) => {
    if (url.includes('/api/history/')) {
      return Promise.resolve({ ok: true, status: 200, json: () => Promise.resolve(HISTORY) } as Response);
    }
    if (stats === 'error') return Promise.reject(new Error('stats unavailable'));
    const body = stats === 'empty' ? null : STATS;
    return Promise.resolve({ ok: true, status: 200, json: () => Promise.resolve(body) } as Response);
  });
}

function renderDashboard() {
  return renderPage('/', '/', Dashboard, { toasts: false });
}

/**
 * The dashboard is the product's front page, and for a while it had no `<h1>` at
 * all — it was one of two pages that skipped `PageHeader`. Fixing the populated
 * state alone is not enough: a visitor whose API is down or whose realm is idle
 * sees a different branch, and each one has to title the document too.
 */
describe('Dashboard heading', () => {
  afterEach(() => {
    vi.unstubAllGlobals();
  });

  // Each case waits for copy unique to its branch BEFORE asserting the heading.
  // Waiting on the h1 alone passes on the loading frame, which always had one —
  // so the assertion has to be pinned to the branch it claims to cover.
  const BRANCHES = [
    { state: 'ok', marker: 'Processed' },
    { state: 'error', marker: 'Error loading data' },
    { state: 'empty', marker: 'No items' },
  ] as const;

  for (const { state, marker } of BRANCHES) {
    it(`renders exactly one h1 in the ${state} state`, async () => {
      vi.stubGlobal('fetch', mockFetch(state));
      const { container } = renderDashboard();
      // findAllBy: the populated state prints "Processed" twice, as a card label
      // and again in the chart legend.
      expect((await screen.findAllByText(marker)).length).toBeGreaterThan(0);
      expect(container.querySelectorAll('h1')).toHaveLength(1);
      expect(container.querySelector('h1')?.textContent).toBe('Dashboard');
    });
  }
});

// Nav holds the stream open for the app's lifetime, so its last snapshot
// outlives a dropped connection; the dashboard then polls /api/stats.
describe('Dashboard stats after the live stream drops', () => {
  afterEach(() => {
    vi.unstubAllGlobals();
    Object.assign(sse, { stats: null, statsAt: 0, connected: false });
  });

  it('shows the polled numbers over a snapshot the stream left behind', async () => {
    Object.assign(sse, { stats: { ...STATS, processed: 111 }, statsAt: Date.now() - 60_000, connected: false });
    stubFetch((url) => (url.pathname.includes('/api/history/') ? HISTORY : url.pathname.endsWith('/api/stats') ? STATS : []));
    renderPage('/', '/', Dashboard);

    expect(await screen.findByText('1,200')).toBeInTheDocument();
    expect(screen.queryByText('111')).toBeNull();
  });

  it('keeps the live snapshot while it is newer than the last poll', async () => {
    Object.assign(sse, { stats: { ...STATS, processed: 111 }, statsAt: Date.now() + 60_000, connected: false });
    const fetchMock = stubFetch((url) => (url.pathname.includes('/api/history/') ? HISTORY : url.pathname.endsWith('/api/stats') ? STATS : []));
    renderPage('/', '/', Dashboard);

    expect(await screen.findByText('111')).toBeInTheDocument();
    await waitFor(() => expect(requests(fetchMock).some(({ url }) => url.pathname.endsWith('/api/stats'))).toBe(true));
    await new Promise((resolve) => setTimeout(resolve, 0));
    expect(screen.queryByText('1,200')).toBeNull();
  });
});

describe('Sidekiq Web ?days=N', () => {
  afterEach(() => vi.unstubAllGlobals());

  it('picks the narrowest range covering N days, ignoring anything outside 1..180', () => {
    expect([undefined, '0', 'x', '181', '1.5'].map(rangeIndexForDays)).toEqual([0, 0, 0, 0, 0]);
    expect(['1', '2', '7', '8', '30', '180'].map(rangeIndexForDays)).toEqual([1, 2, 2, 3, 3, 3]);
  });

  it('opens the 7d history for ?days=7', async () => {
    const fetchMock = stubFetch((url) => (url.pathname.includes('/api/history/') ? HISTORY : url.pathname.endsWith('/api/stats') ? STATS : []));
    renderPage('/?days=7', '/', Dashboard);

    await screen.findByRole('heading', { level: 1 });
    const history = requests(fetchMock).find(({ url }) => url.pathname.includes('/api/history/'))!;
    expect(history.url.pathname).toBe('/wurk/api/history/5m');
    expect(history.url.searchParams.get('window')).toBe('7d');
  });
});

describe('Health notices strip', () => {
  afterEach(() => vi.unstubAllGlobals());

  it('shows what wurk verify would warn about from /api/processes and /api/queues', async () => {
    stubFetch((url) => {
      if (url.pathname.includes('/api/history/')) return HISTORY;
      if (url.pathname.endsWith('/api/stats')) return STATS;
      if (url.pathname.endsWith('/api/processes')) return [{ identity: 'w:1', version: '1.14.0', cores: 4 }];
      return [{ name: 'orphan', size: 3, paused: false, consumers: 0 }];
    });
    renderPage('/', '/', Dashboard);

    expect(await screen.findByText(t('notices.unconsumed', { names: 'orphan' }))).toBeInTheDocument();
    expect(screen.getByRole('region', { name: t('notices.title') })).toBeInTheDocument();
  });
});

describe('Dashboard tile captions', () => {
  afterEach(() => vi.unstubAllGlobals());

  function stub(stats: object, history: (bucket: string) => unknown[] = () => []) {
    return vi.fn(async (url: string) => {
      const bucket = /\/api\/history\/(\w+)/.exec(url)?.[1];
      const body = bucket ? { bucket, window: 0, series: history(bucket) } : { ...STATS, ...stats };
      return { ok: true, status: 200, json: async () => body } as Response;
    });
  }

  it('says what Expired counts and how many threads are in use', async () => {
    vi.stubGlobal('fetch', stub({ busy: 24, concurrency: 60 }));
    renderDashboard();
    expect(await screen.findByText('Dropped past their expiry')).toBeInTheDocument();
    expect(screen.getByText('24 of 60 threads')).toBeInTheDocument();
  });

  it('says that no worker is running instead of "0 of 0 threads"', async () => {
    vi.stubGlobal('fetch', stub({ busy: 0, concurrency: 0, processes: 0 }));
    renderDashboard();
    expect(await screen.findByText('No workers')).toBeInTheDocument();
  });

  it('gives the count when there is no hour before to compare with', async () => {
    const minutes = Array.from({ length: 180 }, (_, i) => ({ at: i * 60, processed: i < 170 ? 0 : 5, failed: 0 }));
    vi.stubGlobal('fetch', stub({}, () => minutes));
    renderDashboard();
    expect(await screen.findByText('45 in the last hour')).toBeInTheDocument();
    expect(screen.getByText('0 in the last hour')).toBeInTheDocument();
  });

  // hh:02 at a steady 100 jobs a minute: the hourly bucket under way holds 2
  // minutes, which against the whole hour before it read as -97%.
  it('compares whole hours whatever range the chart is on', async () => {
    const now = 1_766_484_120;
    const minutes = Array.from({ length: 1440 }, (_, i) => ({ at: now - (1439 - i) * 60, processed: i === 1439 ? 0 : 100, failed: i % 2 }));
    const hours = Array.from({ length: 720 }, (_, i) => ({ at: now - 120 - (719 - i) * 3600, processed: i === 719 ? 200 : 6000, failed: i === 719 ? 1 : 30 }));
    const fetch = stub({}, (bucket) => (bucket === '1h' ? hours : minutes));
    vi.stubGlobal('fetch', fetch);
    renderPage('/?days=30', '/', Dashboard, { toasts: false });
    await waitFor(() => expect(screen.getAllByText('0%')).toHaveLength(2));
    expect(fetch.mock.calls.some(([url]) => url.includes('/api/history/1h'))).toBe(true);
  });
});

// The stream sends every queue again every two seconds.
describe('Dashboard queue rows', () => {
  afterEach(() => vi.unstubAllGlobals());

  it('updates a row in place instead of rebuilding the table', async () => {
    const queue = (size: number) => ({ name: 'mailers', size, latency: 1, paused: false });
    let size = 5;
    stubFetch((url) => (url.pathname.includes('/api/history/') ? HISTORY : url.pathname.endsWith('/api/stats') ? { ...STATS, queues: [queue(size)] } : []));
    const { client } = renderPage('/', '/', Dashboard);
    const row = (await screen.findByText('mailers')).closest('tr')!;

    size = 250;
    await client.invalidateQueries({ queryKey: ['stats'] });

    await waitFor(() => expect(screen.getByText('mailers').closest('tr')).toHaveTextContent('250'));
    expect(row).toHaveTextContent('250');
  });
});

describe('Dashboard queue table', () => {
  afterEach(() => {
    vi.unstubAllGlobals();
  });

  it('draws the 100 deepest queues, however many there are', async () => {
    const queues = Array.from({ length: 300 }, (_, i) => ({ name: `q${i}`, size: 300 - i, latency: 0, paused: false }));
    stubFetch((url) => (url.pathname.includes('/api/history/') ? HISTORY : { ...STATS, queues }));
    renderPage('/', '/', Dashboard, { toasts: false });

    expect(await screen.findByText('q0')).toBeInTheDocument();
    expect(screen.getAllByText(/^q\d+$/).map((cell) => cell.textContent)).toEqual(queues.slice(0, 100).map((q) => q.name));
  });
});
