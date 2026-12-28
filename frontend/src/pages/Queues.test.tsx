import { describe, it, expect, vi, afterEach, beforeEach } from 'vitest';
import { screen, fireEvent, waitFor } from '@solidjs/testing-library';
import Queues from './Queues';
import { t } from '../i18n';
import { requests, renderPage, stubFetch } from '../test-page';

const QUEUES = [
  { name: 'stranded', size: 4, latency: 90, paused: false, consumers: 0 },
  { name: 'served', size: 4, latency: 1, paused: false, consumers: 2 },
  { name: 'drained', size: 0, latency: 0, paused: false, consumers: 0 },
];

function renderQueues() {
  vi.stubGlobal(
    'fetch',
    vi.fn((url: string) => {
      const body = url.includes('/api/queues') ? QUEUES : {};
      return Promise.resolve({ ok: true, status: 200, json: () => Promise.resolve(body) } as Response);
    }),
  );
  return renderPage('/', '/', Queues, { toasts: false });
}

describe('Queues no-consumer badge', () => {
  afterEach(() => {
    vi.unstubAllGlobals();
  });

  // Only a queue with jobs waiting is a problem: an empty one with no consumer
  // is what every retired queue looks like.
  it('marks only the non-empty queue nothing subscribes to', async () => {
    renderQueues();

    const badges = await screen.findAllByText('No consumer');

    expect(badges).toHaveLength(1);
    expect(badges[0].closest('tr')?.textContent).toContain('stranded');
  });
});

describe('Queues list paging', () => {
  afterEach(() => {
    vi.unstubAllGlobals();
  });

  const many = (n: number) =>
    Array.from({ length: n }, (_, i) => ({ name: `q${String(i).padStart(4, '0')}`, size: n - i, latency: 0, paused: false, consumers: 1 }));
  const names = () => screen.getAllByText(/^q\d{4}$/).map((cell) => cell.textContent);

  it('draws 100 of the queues at a time and pages through the rest', async () => {
    const fetchMock = stubFetch((url) => (url.pathname.endsWith('/api/queues') ? many(250) : {}));
    const { history } = renderPage('/queues', '/queues', Queues);
    await screen.findByText('q0000');
    expect(names()).toHaveLength(100);

    fireEvent.click(screen.getByRole('button', { name: t('actions.next') }));
    await screen.findByText('q0100');
    expect(names()).toHaveLength(100);
    const frame = screen.getByRole('table').parentElement!;
    frame.scrollTop = 500;
    fireEvent.click(screen.getByRole('button', { name: t('actions.next') }));
    await screen.findByText('q0249');
    expect(names()).toHaveLength(50);
    expect(frame.scrollTop).toBe(0);

    expect(requests(fetchMock).filter(({ url }) => url.pathname.endsWith('/api/queues'))).toHaveLength(1);
    // `?page=` belongs to an open queue's jobs.
    expect(history.get()).toBe('/queues');
  });

  it('sorts all the queues, not the page, and goes back to the first page', async () => {
    stubFetch((url) => (url.pathname.endsWith('/api/queues') ? many(250) : {}));
    renderPage('/queues', '/queues', Queues);
    await screen.findByText('q0000');
    fireEvent.click(screen.getByRole('button', { name: t('actions.next') }));
    await screen.findByText('q0100');

    fireEvent.click(screen.getByText(t('table.size')));

    await screen.findByText('q0249');
    expect(names()[0]).toBe('q0249');
  });

  it('falls back to the last page left when queues disappear under the reader', async () => {
    let queues = many(150);
    stubFetch((url) => (url.pathname.endsWith('/api/queues') ? queues : {}));
    const { client } = renderPage('/queues', '/queues', Queues);
    await screen.findByText('q0000');
    fireEvent.click(screen.getByRole('button', { name: t('actions.next') }));
    await screen.findByText('q0149');

    queues = many(40);
    await client.refetchQueries({ queryKey: ['queues'] });

    await screen.findByText('q0000');
    expect(names()).toHaveLength(40);
    expect(screen.queryByRole('button', { name: t('actions.next') })).toBeNull();

    queues = many(150);
    await client.refetchQueries({ queryKey: ['queues'] });

    await waitFor(() => expect(names()).toHaveLength(100));
    expect(names()[0]).toBe('q0000');
  });
});

describe('queue page ?direction=asc', () => {
  // jsdom has no <dialog> modality; Modal only needs the calls to exist.
  const saved = { showModal: HTMLDialogElement.prototype.showModal, close: HTMLDialogElement.prototype.close };
  afterEach(() => {
    vi.unstubAllGlobals();
    Object.assign(HTMLDialogElement.prototype, saved);
  });

  const detail = { name: 'default', size: 2, latency: 0, paused: false, page: 0, count: 25, jobs: [] };
  const detailRequests = (fetchMock: ReturnType<typeof stubFetch>) =>
    requests(fetchMock).filter(({ url }) => url.pathname === '/wurk/api/queues/default');

  it('carries direction=asc from the URL to the request, and the toggle drops it', async () => {
    HTMLDialogElement.prototype.showModal = vi.fn(function (this: HTMLDialogElement) {
      this.setAttribute('open', '');
    });
    HTMLDialogElement.prototype.close = vi.fn();
    const fetchMock = stubFetch((url) => (url.pathname.endsWith('/api/queues') ? QUEUES : detail));
    const { history } = renderPage('/queues/default?direction=asc', '/queues/:name', Queues);

    const toggle = await screen.findByRole('button', { name: t('queues.oldest_first') });
    expect(toggle).toHaveAttribute('aria-pressed', 'true');
    expect(detailRequests(fetchMock)[0].url.searchParams.get('direction')).toBe('asc');

    fireEvent.click(toggle);

    expect(await screen.findByRole('button', { name: t('queues.newest_first') })).toHaveAttribute('aria-pressed', 'false');
    await waitFor(() => expect(detailRequests(fetchMock).at(-1)!.url.searchParams.get('direction')).toBeNull());
    expect(history.get()).not.toContain('direction');
  });
});

describe('queue page paging', () => {
  const saved = { showModal: HTMLDialogElement.prototype.showModal, close: HTMLDialogElement.prototype.close };
  beforeEach(() => {
    HTMLDialogElement.prototype.showModal = vi.fn(function (this: HTMLDialogElement) {
      this.setAttribute('open', '');
    });
    HTMLDialogElement.prototype.close = vi.fn();
  });
  afterEach(() => {
    vi.unstubAllGlobals();
    Object.assign(HTMLDialogElement.prototype, saved);
  });

  const job = (jid: string) => ({ jid, klass: `Job-${jid}`, args: [], queue: 'served', enqueued_at: 1, created_at: 1 });
  const served = (page: number) => ({ name: 'served', size: 75, latency: 0, paused: false, page, max_page: 2, count: 25, jobs: [job(`p${page + 1}`)] });

  it('opens the next queue on its first page, not on the page the last one was left on', async () => {
    const fetchMock = stubFetch((url) => (url.pathname.endsWith('/api/queues') ? QUEUES : served(Number(url.searchParams.get('page')))));
    const { history } = renderPage('/queues', '/queues', Queues);

    fireEvent.click(await screen.findByText('served'));
    fireEvent.click(await screen.findByRole('button', { name: t('queues.newest_first') }));
    fireEvent.click(await screen.findByRole('button', { name: t('actions.next') }));
    await waitFor(() => expect(history.get()).toContain('page=2'));
    fireEvent.click(screen.getAllByRole('button', { name: t('common.close') })[0]);
    await waitFor(() => expect(history.get()).toBe('/queues'));

    fireEvent.click(screen.getByText('stranded'));
    await waitFor(() => expect(requests(fetchMock).at(-1)!.url.pathname).toBe('/wurk/api/queues/stranded'));
    const { searchParams } = requests(fetchMock).at(-1)!.url;
    expect([searchParams.get('page'), searchParams.get('direction')]).toEqual(['0', null]);
  });

  it('keeps the pager, and the focus on it, while the next page loads', async () => {
    let resolveSecond: (v: unknown) => void = () => {};
    stubFetch((url) => {
      if (url.pathname.endsWith('/api/queues')) return QUEUES;
      return url.searchParams.get('page') === '1' ? new Promise((resolve) => (resolveSecond = resolve)) : served(0);
    });
    const { history } = renderPage('/queues', '/queues', Queues);
    fireEvent.click(await screen.findByText('served'));

    const next = await screen.findByRole('button', { name: t('actions.next') });
    next.focus();
    fireEvent.click(next);
    await waitFor(() => expect(history.get()).toContain('page=2'));
    expect(document.activeElement).toBe(next);

    resolveSecond(served(1));
    expect(await screen.findByText('Job-p2')).toBeInTheDocument();
    expect(document.activeElement).toBe(next);
    expect(history.get()).toContain('page=2');
  });
});

describe('queue page rows', () => {
  const saved = { showModal: HTMLDialogElement.prototype.showModal, close: HTMLDialogElement.prototype.close };
  afterEach(() => {
    vi.unstubAllGlobals();
    Object.assign(HTMLDialogElement.prototype, saved);
  });

  // The shape Serializers#job_record answers with, custom_rows included.
  const job = {
    jid: 'jid-invoice-1',
    klass: 'InvoiceJob',
    args: [42],
    queue: 'default',
    enqueued_at: Date.now() / 1000 - 60,
    created_at: Date.now() / 1000 - 90,
    custom_rows: [['Tenant', 'acme']],
  };

  it('shows each job\'s class, and its detail with the host\'s custom rows', async () => {
    HTMLDialogElement.prototype.showModal = vi.fn();
    HTMLDialogElement.prototype.close = vi.fn();
    stubFetch((url) =>
      url.pathname.endsWith('/api/queues')
        ? QUEUES
        : { name: 'default', size: 1, latency: 60, paused: false, page: 0, count: 25, jobs: [job] },
    );
    renderPage('/queues/default', '/queues/:name', Queues);

    const cell = await screen.findByText('InvoiceJob');
    fireEvent.click(cell);

    expect(await screen.findByText('Tenant')).toBeInTheDocument();
    expect(screen.getByText('acme')).toBeInTheDocument();
    // The row, the modal's title and its Class field.
    expect(screen.getAllByText('InvoiceJob')).toHaveLength(3);
  });
});

describe('queue trend', () => {
  afterEach(() => vi.unstubAllGlobals());

  const minute = Math.floor(Date.now() / 60_000) * 60;
  const series = (name: string, sizes: number[]) => ({
    name,
    points: sizes.map((size, i) => ({ at: minute - (sizes.length - i) * 60, size, latency: 1 })),
  });
  const queue = (name: string, size: number, latency = 1) => ({ name, size, latency, paused: false, consumers: 1 });

  it('says which queues grow, which drain and by when, asking only for those with jobs', async () => {
    const fetchMock = stubFetch((url) =>
      url.pathname.includes('/queue-history/')
        ? { queues: [series('growing', [100, 140, 180, 220]), series('draining', [400, 300, 200, 100])] }
        : [queue('growing', 220), queue('draining', 100), queue('idle', 0)],
    );
    renderPage('/queues', '/queues', Queues);

    await waitFor(() =>
      expect(screen.getByText('growing').closest('tr')).toHaveTextContent(t('queues.growing', { n: 40 })),
    );
    expect(screen.getByText('draining').closest('tr')).toHaveTextContent(t('queues.draining', { n: 100, time: '1m' }));
    expect(screen.getByText('idle').closest('tr')).toHaveTextContent('—');

    const history = requests(fetchMock).filter(({ url }) => url.pathname.endsWith('/api/queue-history/1m'));
    expect(history.at(-1)!.url.searchParams.getAll('queues[]')).toEqual(['draining', 'growing']);
  });

  it('keeps a row, and the focus in it, when a poll brings new numbers', async () => {
    let size = 100;
    stubFetch((url) => (url.pathname.includes('/queue-history/') ? { queues: [] } : [queue('busy', size, size)]));
    const { client } = renderPage('/queues', '/queues', Queues);
    const row = (await screen.findByText('busy')).closest('tr')!;
    row.focus();

    size = 250;
    await client.invalidateQueries({ queryKey: ['queues'] });

    await waitFor(() => expect(row).toHaveTextContent('250'));
    expect(document.activeElement).toBe(row);
  });
});
