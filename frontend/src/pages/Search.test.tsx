import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { screen, fireEvent, waitFor } from '@solidjs/testing-library';
import Search from './Search';
import { renderPage, requests, stubFetch } from '../test-page';
import { t } from '../i18n';

const NOW = Date.now() / 1000;

const RETRY_HIT = {
  kind: 'retry',
  name: 'retry',
  jid: 'jid-boom-1',
  klass: 'BoomJob',
  args: [1, 2],
  queue: 'default',
  enqueued_at: NOW - 100,
  created_at: NOW - 200,
  score: NOW + 60,
  at: NOW + 60,
  error_class: 'RuntimeError',
  error_message: 'kaboom',
  retry_count: 2,
};

const QUEUE_HIT = {
  kind: 'queue',
  name: 'default',
  jid: 'jid-boom-2',
  klass: 'BoomJob',
  args: [],
  queue: 'default',
  enqueued_at: NOW - 10,
  created_at: NOW - 20,
};

function mockFetch(searchBody: unknown) {
  return vi.fn((url: string) => {
    let body: unknown = { entries: [] };
    if (url.includes('/api/search')) body = searchBody;
    return Promise.resolve({ ok: true, status: 200, json: () => Promise.resolve(body) } as Response);
  });
}

function renderSearch(path = '/search') {
  return renderPage(path, '/search', Search, { toasts: false });
}

describe('Search', () => {
  afterEach(() => vi.unstubAllGlobals());

  it('hits GET /api/search with the term and renders sorted-entry fields', async () => {
    const fetchMock = mockFetch({ substr: 'Boom', total: 2, hits: [RETRY_HIT, QUEUE_HIT], truncated: false });
    vi.stubGlobal('fetch', fetchMock);
    // Seed the term via the URL so the query fires without waiting on debounce.
    renderSearch('/search?q=Boom');

    // The backend endpoint is used — not the old per-set client-side scan.
    await waitFor(() =>
      expect(fetchMock.mock.calls.some(([u]) => String(u).includes('/api/search?substr=Boom'))).toBe(true),
    );

    // error_class (once always "—") now renders from the search payload.
    expect(await screen.findByText('RuntimeError')).toBeInTheDocument();
    expect(screen.getAllByText('BoomJob')).toHaveLength(2);
    // Kind badges: both the retry and the queue hit are surfaced.
    expect(screen.getByText(t('search.kind.retry'))).toBeInTheDocument();
    expect(screen.getByText(t('search.kind.queue'))).toBeInTheDocument();
  });

  describe('acting on a hit', () => {
    const saved = { showModal: HTMLDialogElement.prototype.showModal, close: HTMLDialogElement.prototype.close };
    beforeEach(() => {
      HTMLDialogElement.prototype.showModal = vi.fn();
      HTMLDialogElement.prototype.close = vi.fn();
      vi.spyOn(window, 'confirm').mockReturnValue(true);
    });
    afterEach(() => {
      Object.assign(HTMLDialogElement.prototype, saved);
      vi.restoreAllMocks();
    });

    const open = async (hit: unknown, options = {}) => {
      const fetchMock = stubFetch(
        (url) => (url.pathname.endsWith('/api/search') ? { substr: 'Boom', total: 1, hits: [hit], truncated: false } : { ok: true }),
        options,
      );
      renderPage('/search?q=Boom', '/search', Search);
      const row = (await screen.findByText('BoomJob')).closest('tr')!;
      expect(row).toHaveAttribute('tabindex', '0');
      fireEvent.keyDown(row, { key: 'Enter' });
      await screen.findByText(t('job.args'));
      return fetchMock;
    };
    const posts = (fetchMock: ReturnType<typeof stubFetch>) =>
      requests(fetchMock).filter(({ method }) => method === 'POST').map(({ url, init }) => [decodeURIComponent(url.pathname), JSON.parse(String(init!.body))]);

    it('opens a retry and retries it in place', async () => {
      const fetchMock = await open(RETRY_HIT);

      fireEvent.click(screen.getByRole('button', { name: t('actions.retry'), hidden: true }));

      await waitFor(() => expect(posts(fetchMock)).toEqual([[`/wurk/api/retries/${RETRY_HIT.score}|jid-boom-1`, { cmd: 'retry' }]]));
    });

    it('can only delete a job still waiting in a queue', async () => {
      const fetchMock = await open(QUEUE_HIT);
      expect(screen.queryByRole('button', { name: t('actions.retry'), hidden: true })).toBeNull();

      fireEvent.click(screen.getByRole('button', { name: t('actions.delete'), hidden: true }));

      await waitFor(() => expect(posts(fetchMock)).toEqual([['/wurk/api/queues/default/delete', { jid: 'jid-boom-2' }]]));
    });

    // A queue delete would look for it in the wrong place.
    it('offers no action on a set hit it cannot address', async () => {
      await open({ ...RETRY_HIT, score: undefined });

      expect(screen.queryByRole('button', { name: t('actions.delete'), hidden: true })).toBeNull();
    });

    it('offers no action in read-only mode', async () => {
      await open(RETRY_HIT, { readOnly: true });

      await waitFor(() => expect(screen.queryByRole('button', { name: t('actions.delete'), hidden: true })).toBeNull());
    });
  });

  it('shows the truncated banner when the scan stopped early', async () => {
    vi.stubGlobal('fetch', mockFetch({ substr: 'Boom', total: 1, hits: [RETRY_HIT], truncated: true }));
    renderSearch('/search?q=Boom');
    expect(await screen.findByText(t('search.truncated'))).toBeInTheDocument();
  });

  it('shows the empty prompt and skips the search endpoint below the min length', async () => {
    const fetchMock = mockFetch({ substr: '', total: 0, hits: [], truncated: false });
    vi.stubGlobal('fetch', fetchMock);
    renderSearch('/search');

    expect(await screen.findByText(t('search.emptyTitle'))).toBeInTheDocument();
    expect(fetchMock.mock.calls.some(([u]) => String(u).includes('/api/search'))).toBe(false);
  });

  it('debounces typed input into a single /api/search request', async () => {
    const fetchMock = mockFetch({ substr: 'Xyz', total: 0, hits: [], truncated: false });
    vi.stubGlobal('fetch', fetchMock);
    renderSearch('/search');

    const input = await screen.findByPlaceholderText(t('search.placeholder'));
    fireEvent.input(input, { target: { value: 'Xyz' } });

    await waitFor(() =>
      expect(fetchMock.mock.calls.some(([u]) => String(u).includes('/api/search?substr=Xyz'))).toBe(true),
    );
  });

  it('resyncs the field and results when the URL query changes (history navigation)', async () => {
    const fetchMock = vi.fn((url: string) => {
      let body: unknown = { entries: [] };
      if (url.includes('/api/search?substr=Boom')) body = { substr: 'Boom', total: 1, hits: [RETRY_HIT], truncated: false };
      else if (url.includes('/api/search?substr=Other')) body = { substr: 'Other', total: 1, hits: [QUEUE_HIT], truncated: false };
      return Promise.resolve({ ok: true, status: 200, json: () => Promise.resolve(body) } as Response);
    });
    vi.stubGlobal('fetch', fetchMock);
    const { history } = renderSearch('/search?q=Boom');

    const input = (await screen.findByPlaceholderText(t('search.placeholder'))) as HTMLInputElement;
    await waitFor(() => expect(input.value).toBe('Boom'));
    expect(await screen.findByText('RuntimeError')).toBeInTheDocument();

    // Back/forward navigation (or any same-route ?q= change) must drive the
    // field + results without the user re-typing.
    history.set({ value: '/search?q=Other' });

    await waitFor(() => expect(input.value).toBe('Other'));
    await waitFor(() =>
      expect(fetchMock.mock.calls.some(([u]) => String(u).includes('/api/search?substr=Other'))).toBe(true),
    );
    expect(await screen.findByText(t('search.kind.queue'))).toBeInTheDocument();
  });
});
