import { describe, it, expect, vi, afterEach } from 'vitest';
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
