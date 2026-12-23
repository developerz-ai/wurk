import { describe, it, expect, vi, afterEach, beforeEach } from 'vitest';
import { screen, fireEvent, waitFor } from '@solidjs/testing-library';
import Retries from './Retries';
import { t } from '../i18n';
import { dismissToast, toasts } from '../toast';
import { requests, renderPage, stubFetch } from '../test-page';

const NOW = Math.floor(Date.now() / 1000);

function entry(i: number) {
  return {
    jid: `jid${i}`,
    klass: `Job${i}`,
    args: [i],
    error_class: 'RuntimeError',
    error_message: 'boom',
    at: NOW + 60,
    retry_count: 1,
    score: NOW + 60 + i,
  };
}

type Handler = (url: URL) => Promise<unknown> | unknown;

function stub(handler: Handler) {
  const fetchMock = vi.fn(async (input: RequestInfo | URL) => {
    const url = new URL(String(input), 'http://x');
    const body = url.pathname.endsWith('/api/meta') ? { read_only: false } : await handler(url);
    return { ok: true, status: 200, json: async () => body } as Response;
  });
  vi.stubGlobal('fetch', fetchMock);
  return fetchMock;
}

function renderRetries(path = '/retries') {
  return renderPage(path, '/retries', Retries).history;
}

const retryRequests = (fetchMock: ReturnType<typeof stub>) =>
  fetchMock.mock.calls.map((c) => new URL(String(c[0]), 'http://x')).filter((u) => u.pathname.endsWith('/api/retries'));

afterEach(() => {
  vi.unstubAllGlobals();
  for (const toast of toasts()) dismissToast(toast.id);
});

describe('job-set filter (W4)', () => {
  it('keeps the filter input mounted and focused while the filtered page loads', async () => {
    const fetchMock = stub((url) => {
      // The filtered request never settles: the page sits in its loading state.
      if (url.searchParams.get('substr')) return new Promise(() => {});
      return { total: 2, page: 0, count: 25, entries: [entry(1), entry(2)] };
    });
    renderRetries();

    const input = (await screen.findByRole('searchbox')) as HTMLInputElement;
    input.focus();
    fireEvent.input(input, { target: { value: 'Job1' } });

    await waitFor(() => expect(retryRequests(fetchMock).some((u) => u.searchParams.get('substr') === 'Job1')).toBe(true));
    expect(screen.getByRole('searchbox')).toBe(input);
    expect(input.isConnected).toBe(true);
    expect(document.activeElement).toBe(input);
    expect(input.value).toBe('Job1');
  });
});

describe('job-set filter in the URL', () => {
  const listing = { total: 2, page: 0, count: 25, entries: [entry(1)] };
  const substrs = (fetchMock: ReturnType<typeof stub>) => retryRequests(fetchMock).map((u) => u.searchParams.get('substr'));

  it('opens filtered from ?substr=, so a filtered list can be shared', async () => {
    const fetchMock = stub(() => listing);
    renderRetries('/retries?substr=boom');

    expect(await screen.findByRole('searchbox')).toHaveValue('boom');
    await screen.findByText('Job1');
    expect(substrs(fetchMock)).toEqual(['boom']);
  });

  it('writes the filter to the URL, dropping the page it no longer applies to', async () => {
    stub(() => listing);
    const history = renderRetries('/retries?page=1');

    fireEvent.input(await screen.findByRole('searchbox'), { target: { value: 'boom' } });

    await waitFor(() => expect(history.get()).toBe('/retries?substr=boom'));
  });

  // `/retries/:key` seeds the box with the jid; emptying it must not bring
  // the jid straight back.
  it('lets a deep link\'s jid filter be cleared', async () => {
    const fetchMock = stub(() => listing);
    renderPage('/retries/1700000000.5-jid1', '/retries/:key', Retries);

    const box = await screen.findByRole('searchbox');
    expect(box).toHaveValue('jid1');
    fireEvent.input(box, { target: { value: '' } });

    await waitFor(() => expect(substrs(fetchMock).at(-1)).toBe(''));
    expect(box).toHaveValue('');
  });
});

describe('a filter that read only part of the set', () => {
  // 30,001 entries, a 20,000 scan budget, and the only match past it.
  const partly = (url: URL) => {
    const cursor = Number(url.searchParams.get('cursor') ?? 0);
    const base = { total: 30_001, page: 0, count: 25, filtered_total_exact: false, cursor };
    if (!url.searchParams.get('substr')) return { ...base, entries: [entry(1)] };
    return cursor === 0
      ? { ...base, entries: [], filtered_total: 0, scanned: 20_000, next_cursor: 20_000 }
      : { ...base, entries: [entry(7)], filtered_total: 1, scanned: 10_001, next_cursor: null };
  };

  it('says how far it got instead of claiming there is nothing, and searches on', async () => {
    const fetchMock = stub(partly);
    renderRetries('/retries?substr=SSLError');

    expect(await screen.findByText(new RegExp(t('common.none_scanned')))).toHaveTextContent('20,000 of 30,001');
    expect(screen.queryByText(t('common.empty'))).toBeNull();
    // The actions reach the whole set, so they stay on offer.
    expect(screen.getByRole('button', { name: `${t('actions.retry')} ${t('actions.matching_suffix')}` })).not.toBeDisabled();

    fireEvent.click(screen.getByRole('button', { name: t('common.scan_next') }));

    expect(await screen.findByText('Job7')).toBeInTheDocument();
    expect(retryRequests(fetchMock).at(-1)!.searchParams.get('cursor')).toBe('20000');
    expect(screen.getByText(new RegExp('20,001–30,001'))).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: t('common.scan_restart') }));
    expect(await screen.findByText(new RegExp(t('common.none_scanned')))).toBeInTheDocument();
  });

  it('starts from the top again when the filter changes', async () => {
    const fetchMock = stub(partly);
    renderRetries('/retries?substr=SSLError');
    fireEvent.click(await screen.findByRole('button', { name: t('common.scan_next') }));
    await screen.findByText('Job7');

    fireEvent.input(screen.getByRole('searchbox'), { target: { value: 'other' } });

    await waitFor(() => expect(retryRequests(fetchMock).at(-1)!.searchParams.get('substr')).toBe('other'));
    expect(retryRequests(fetchMock).at(-1)!.searchParams.get('cursor')).toBeNull();
  });
});

describe('a scan position left behind', () => {
  it('is not carried into the whole list by way of the errors', async () => {
    const fetchMock = stub((url) => {
      if (url.pathname.endsWith('/groups')) return { total: 0, cursor: 0, scanned: 0, next_cursor: null, folded: 0, groups: [] };
      const base = { total: 30_001, page: 0, count: 25, entries: [entry(1)] };
      return url.searchParams.get('substr') ? { ...base, filtered_total: 1, filtered_total_exact: false, cursor: 0, scanned: 20_000, next_cursor: 20_000 } : base;
    });
    renderRetries('/retries?substr=boom');
    fireEvent.click(await screen.findByRole('button', { name: t('common.scan_next') }));
    await waitFor(() => expect(retryRequests(fetchMock).at(-1)!.searchParams.get('cursor')).toBe('20000'));

    fireEvent.click(screen.getByRole('button', { name: t('groups.errors') }));
    await waitFor(() => expect(retryRequests(fetchMock).at(-1)!.searchParams.get('substr')).toBe(''));
    expect(retryRequests(fetchMock).at(-1)!.searchParams.get('cursor')).toBeNull();
  });
});

describe('spreading retries', () => {
  it('sends the whole set through the spread path, never as a retry of everything', async () => {
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(true);
    const fetchMock = stubFetch((_url, init) =>
      init?.method === 'POST'
        ? { ok: true, count: 2, matched: 2, done: true, cursor: 0, until: 1 }
        : { total: 2, page: 0, count: 25, entries: [entry(1), entry(2)] },
    );
    renderRetries();
    await screen.findByText('Job1');

    fireEvent.change(screen.getByRole('combobox', { name: t('actions.spread') }), { target: { value: '5' } });
    fireEvent.click(screen.getByRole('button', { name: `${t('actions.retry')} ${t('actions.all_suffix')}` }));

    expect(await screen.findByText(t('toast.spread', { n: '2', time: '5 minutes' }))).toBeInTheDocument();
    expect(confirm).toHaveBeenCalledOnce();
    const posts = requests(fetchMock).filter(({ method }) => method === 'POST').map(({ url }) => `${url.pathname}${url.search}`);
    expect(posts).toEqual(['/wurk/api/retries/all/spread?minutes=5&cursor=0']);
    confirm.mockRestore();
  });
});

describe('job-set columns', () => {
  // The wide, least useful column goes last: at laptop widths whatever does
  // not fit is what scrolls out of sight.
  it('puts the error, the count and the next retry ahead of the args', async () => {
    stub(() => ({ total: 1, page: 0, count: 25, entries: [entry(1)] }));
    renderRetries();

    await screen.findByText('Job1');
    const headers = screen.getAllByRole('columnheader').map((th) => th.textContent?.trim()).filter(Boolean);
    expect(headers).toEqual([t('table.class'), t('table.error'), t('table.count'), t('table.retry_at'), t('table.args')]);
    // The message sits under its error class, in the same cell.
    expect(screen.getByText('RuntimeError').closest('td')).toBe(screen.getByText('boom').closest('td'));
  });
});

describe('job-set pagination (W5)', () => {
  it('adopts the page the server actually served when it clamps ?page=', async () => {
    const fetchMock = stub((url) => {
      const requested = Number(url.searchParams.get('page'));
      return { total: 1_000_000, page: Math.min(requested, 999), count: 25, max_page: 999, entries: [entry(1)] };
    });
    renderRetries('/retries?page=5001');

    await waitFor(() => expect(retryRequests(fetchMock).some((u) => u.searchParams.get('page') === '999')).toBe(true));
    expect(await screen.findByText(`${t('common.page')} 1000 ${t('common.of')} 1000`)).toBeInTheDocument();
    expect(screen.getByRole('button', { name: t('actions.next') })).toBeDisabled();
  });
});

/** An "all" button of a narrowed list, once its rows have arrived. */
async function matchingButton(label: string) {
  const button = await screen.findByRole('button', { name: `${label} ${t('actions.matching_suffix')}` });
  await waitFor(() => expect(button).not.toBeDisabled());
  return button;
}

describe('job-set "all" actions under a filter (#101 W4)', () => {
  it('turns Retry/Kill/Delete All into actions over the matches and shows the matching count', async () => {
    stub((url) =>
      url.searchParams.get('substr')
        ? { total: 500, page: 0, count: 25, entries: [entry(1)], filtered_total: 20_000, filtered_total_exact: false }
        : { total: 500, page: 0, count: 25, entries: [entry(1), entry(2)] },
    );
    renderRetries();

    const allRetry = () => screen.getByRole('button', { name: `${t('actions.retry')} ${t('actions.all_suffix')}` });
    await waitFor(() => expect(allRetry()).not.toBeDisabled());

    fireEvent.input(screen.getByRole('searchbox'), { target: { value: 'Job1' } });

    await matchingButton(t('actions.retry'));
    await matchingButton(t('actions.kill'));
    await matchingButton(t('actions.delete'));
    expect(await screen.findByText(t('actions.matching', { n: '20,000+' }))).toBeInTheDocument();
    expect(screen.getByText(t('common.matching', { n: '20,000+' }))).toBeInTheDocument();
    // The whole-set badge still reports the unfiltered total.
    expect(screen.getByText('500')).toBeInTheDocument();
  });

  it('confirms, then follows the sweep cursor until the server reports done', async () => {
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(true);
    const fetchMock = stubFetch((url) => {
      if (url.pathname.endsWith('/all/retry')) {
        return url.searchParams.get('cursor') === '0'
          ? { ok: true, count: 1000, matched: 1000, done: false, cursor: 19000 }
          : { ok: true, count: 4, matched: 4, done: true, cursor: 25000 };
      }
      return { total: 500, page: 0, count: 25, entries: [entry(1)], filtered_total: 1004, filtered_total_exact: true };
    });
    renderRetries();

    await screen.findByText('Job1');
    fireEvent.input(screen.getByRole('searchbox'), { target: { value: 'boom' } });
    fireEvent.click(await matchingButton(t('actions.retry')));

    expect(await screen.findByText(t('toast.swept', { n: '1,004' }))).toBeInTheDocument();
    expect(confirm).toHaveBeenCalledOnce();
    const sweeps = requests(fetchMock).filter(({ url }) => url.pathname.endsWith('/api/retries/all/retry'));
    expect(sweeps.map(({ url }) => [url.searchParams.get('substr'), url.searchParams.get('cursor')])).toEqual([
      ['boom', '0'],
      ['boom', '19000'],
    ]);
    expect(sweeps.every(({ method }) => method === 'POST')).toBe(true);
    confirm.mockRestore();
  });

  // The rows and the count of the old filter stay on screen until the new ones
  // arrive; "Delete Matching" would then ask about 60 jobs and delete 120.
  it('offers no action while the new filter is still loading', async () => {
    let answer: (body: unknown) => void = () => {};
    const page = (n: number) => ({ total: 500, page: 0, count: 25, entries: [entry(1)], filtered_total: n, filtered_total_exact: true });
    stub((url) => {
      if (url.searchParams.get('substr') === 'beta') return new Promise((resolve) => (answer = resolve));
      return page(60);
    });
    renderRetries('/retries?substr=alpha');
    const remove = () => screen.getByRole('button', { name: `${t('actions.delete')} ${t('actions.matching_suffix')}` });
    await waitFor(() => expect(remove()).not.toBeDisabled());

    fireEvent.input(screen.getByRole('searchbox'), { target: { value: 'beta' } });
    await waitFor(() => expect(remove()).toBeDisabled());
    expect(screen.queryByText(t('actions.matching', { n: '60' }))).toBeNull();
    answer(page(120));
    expect(await screen.findByText(t('actions.matching', { n: '120' }))).toBeInTheDocument();
    expect(remove()).not.toBeDisabled();
  });

  async function startSweep(onSweep: (url: URL) => unknown) {
    const fetchMock = stubFetch((url) => {
      if (url.pathname.endsWith('/all/retry')) return onSweep(url);
      return { total: 500, page: 0, count: 25, entries: [entry(1)], filtered_total: 1004, filtered_total_exact: true };
    });
    renderRetries();
    await screen.findByText('Job1');
    fireEvent.input(screen.getByRole('searchbox'), { target: { value: 'boom' } });
    fireEvent.click(await matchingButton(t('actions.retry')));
    return fetchMock;
  }

  const sweepsOf = (fetchMock: ReturnType<typeof stubFetch>) =>
    requests(fetchMock).filter(({ url }) => url.pathname.endsWith('/api/retries/all/retry'));
  const listReadsOf = (fetchMock: ReturnType<typeof stubFetch>) =>
    requests(fetchMock).filter(({ url, method }) => method === 'GET' && url.pathname.endsWith('/api/retries'));

  it('stops after 100 requests on a set that never ends and says there is more', async () => {
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(true);
    let cursor = 0;
    const fetchMock = await startSweep(() => ({ ok: true, count: 10, matched: 10, done: false, cursor: (cursor += 1000) }));

    expect(await screen.findByText(t('toast.swept_partial', { n: '1,000' }))).toBeInTheDocument();
    expect(sweepsOf(fetchMock)).toHaveLength(100);
    confirm.mockRestore();
  });

  // A 422 is part of the answer: its job was put back and the cursor is past it.
  it('carries on past a refused job and ends with what was done and what was not', async () => {
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(true);
    const fetchMock = await startSweep(() => ({}));
    const refusal = { ok: false, count: 999, matched: 1000, done: false, cursor: 1, failed: [{ key: '1|a', error: 'ArgumentError: no class' }] };
    const answer = fetchMock.getMockImplementation()!;
    fetchMock.mockImplementation(async (input, init) => {
      const url = new URL(String(input), 'http://x');
      if (!url.pathname.endsWith('/all/retry')) return answer(input, init);
      const first = url.searchParams.get('cursor') === '0';
      const body = first ? refusal : { ok: true, count: 501, matched: 501, done: true, cursor: 1 };
      return { ok: !first, status: first ? 422 : 200, json: async () => body } as Response;
    });
    await matchingButton(t('actions.retry'));
    for (const toast of toasts()) dismissToast(toast.id);
    fireEvent.click(await matchingButton(t('actions.retry')));

    const toast = await screen.findByText(new RegExp('^1,500 matching job'));
    expect(toast).toHaveTextContent(t('toast.refused', { n: 1, reason: 'ArgumentError: no class' }));
    expect(sweepsOf(fetchMock).slice(-2).map(({ url }) => url.searchParams.get('cursor'))).toEqual(['0', '1']);
    confirm.mockRestore();
  });

  it('refreshes the list when a later sweep page fails after earlier ones applied', async () => {
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(true);
    const fetchMock = await startSweep((url) => {
      if (url.searchParams.get('cursor') === '0') return { ok: true, count: 1000, matched: 1000, done: false, cursor: 19000 };
      throw new TypeError('network down');
    });

    await waitFor(() => expect(sweepsOf(fetchMock)).toHaveLength(2));
    const readsAtFailure = listReadsOf(fetchMock).length;
    await waitFor(() => expect(listReadsOf(fetchMock).length).toBeGreaterThan(readsAtFailure));
    expect(screen.getByText(t('toast.swept_partial', { n: '1,000' }))).toBeInTheDocument();
    confirm.mockRestore();
  });
});

// jsdom has no <dialog> modality; Modal only needs the calls to exist.
function stubDialog() {
  const dialog = Object.fromEntries(['showModal', 'close'].map((name) => [name, Object.getOwnPropertyDescriptor(HTMLDialogElement.prototype, name)]));
  beforeEach(() => {
    HTMLDialogElement.prototype.showModal = vi.fn();
    HTMLDialogElement.prototype.close = vi.fn();
  });
  afterEach(() => {
    for (const [name, descriptor] of Object.entries(dialog)) {
      if (descriptor) Object.defineProperty(HTMLDialogElement.prototype, name, descriptor);
      else delete (HTMLDialogElement.prototype as unknown as Record<string, unknown>)[name];
    }
  });
}

describe('job detail backtrace (07-A16)', () => {
  stubDialog();

  it('reads the backtrace from the entry endpoint, since listing rows leave it out', async () => {
    const row = entry(1);
    const key = `${row.score}|${row.jid}`;
    const fetchMock = stub((url) =>
      url.pathname.endsWith('/api/retries')
        ? { total: 1, page: 0, count: 25, entries: [row] }
        : { ...row, error_backtrace: ['app/jobs/job1.rb:3:in perform'] },
    );
    renderRetries();

    fireEvent.click(await screen.findByText('Job1'));

    expect(await screen.findByText('app/jobs/job1.rb:3:in perform')).toBeInTheDocument();
    const detail = fetchMock.mock.calls.map((c) => new URL(String(c[0]), 'http://x')).find((u) => u.pathname.includes('/api/retries/'));
    expect(decodeURIComponent(detail!.pathname.split('/api/retries/')[1])).toBe(key);
  });
});

describe('job-set bulk selection', () => {
  it('acts only on selected rows that are still on screen', async () => {
    const fetchMock = stub((url) => {
      if (!url.pathname.endsWith('/api/retries')) return { ok: true, count: 1 };
      const page = Number(url.searchParams.get('page'));
      return { total: 50, page, count: 25, max_page: 1, entries: [entry(page + 1)] };
    });
    renderRetries();

    await screen.findByText('Job1');
    fireEvent.click(screen.getByRole('checkbox', { name: t('table.select_row') }));
    expect(screen.getByText(t('actions.selected', { n: 1 }))).toBeInTheDocument();

    fireEvent.click(screen.getByRole('button', { name: t('actions.next') }));
    await screen.findByText('Job2');

    // Job1 is a page away: nothing here is selected, so nothing can be bulk-retried.
    expect(screen.getByText(t('actions.select_hint'))).toBeInTheDocument();
    expect(screen.getAllByRole('button', { name: t('actions.retry') })[0]).toBeDisabled();
    expect(fetchMock.mock.calls.some((c) => (c as unknown as [unknown, RequestInit?])[1]?.method === 'POST')).toBe(false);
  });
});

describe('job detail', () => {
  stubDialog();

  it('shows when the job first failed and when it was last retried', async () => {
    // Only the clock: the labels are relative, and a slow run moved past a unit.
    vi.useFakeTimers({ toFake: ['Date'], now: NOW * 1000 });
    const row = { ...entry(1), failed_at: NOW - 7200, retried_at: NOW - 60 };
    stub((url) => (url.pathname.endsWith('/api/retries') ? { total: 1, page: 0, count: 25, entries: [row] } : row));
    renderRetries();

    fireEvent.click(await screen.findByText('Job1'));

    expect((await screen.findByText(t('job.first_failed'))).parentElement).toHaveTextContent('2 hours ago');
    expect(screen.getByText(t('job.last_retry')).parentElement).toHaveTextContent('1 minute ago');
    vi.useRealTimers();
  });

  it('opens from the keyboard: the row is focusable and Enter activates it', async () => {
    stub((url) => (url.pathname.endsWith('/api/retries') ? { total: 1, page: 0, count: 25, entries: [entry(1)] } : entry(1)));
    renderRetries();

    const row = (await screen.findByText('Job1')).closest('tr')!;
    expect(row).toHaveAttribute('tabindex', '0');
    fireEvent.keyDown(row, { key: 'Enter' });

    expect(await screen.findByText(t('job.jid'))).toBeInTheDocument();
  });

  it('does not open when Space toggles the row checkbox', async () => {
    stub((url) => (url.pathname.endsWith('/api/retries') ? { total: 1, page: 0, count: 25, entries: [entry(1)] } : entry(1)));
    renderRetries();

    await screen.findByText('Job1');
    fireEvent.keyDown(screen.getByRole('checkbox', { name: t('table.select_row') }), { key: ' ' });

    expect(screen.queryByText(t('job.jid'))).toBeNull();
  });

  it('drops the action buttons when read-only mode arrives after the page rendered', async () => {
    let resolveMeta: (v: unknown) => void = () => {};
    vi.stubGlobal(
      'fetch',
      vi.fn(async (input: RequestInfo | URL) => {
        const url = new URL(String(input), 'http://x');
        const body = url.pathname.endsWith('/api/meta')
          ? await new Promise((resolve) => (resolveMeta = resolve))
          : url.pathname.endsWith('/api/retries')
            ? { total: 1, page: 0, count: 25, entries: [entry(1)] }
            : entry(1);
        return { ok: true, status: 200, json: async () => body } as Response;
      }),
    );
    renderRetries();

    fireEvent.click(await screen.findByText('Job1'));
    const dialog = document.querySelector('dialog')!;
    await waitFor(() => expect(dialog.querySelector('.modal-footer')).not.toBeNull());

    resolveMeta({ read_only: true });
    await waitFor(() => expect(dialog.querySelector('.modal-footer')).toBeNull());
  });
});
