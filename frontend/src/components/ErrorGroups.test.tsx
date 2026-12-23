import { describe, it, expect, vi, afterEach } from 'vitest';
import { screen, fireEvent, waitFor, within } from '@solidjs/testing-library';
import Retries from '../pages/Retries';
import Dead from '../pages/Dead';
import { t } from '../i18n';
import { addPage, type ErrorGroup } from '../hooks/useErrorGroups';
import { dismissToast, toasts } from '../toast';
import { requests, renderPage, stubFetch } from '../test-page';

const NOW = Math.floor(Date.now() / 1000);
const TIMEOUT = 'aaaaaaaaaaaaaaaa';
const DECLINED = 'bbbbbbbbbbbbbbbb';

const group = (id: string, error_class: string, message: string, count: number, extra: Partial<ErrorGroup> = {}): ErrorGroup => ({
  id, error_class, message, count, first_at: NOW - 7200, last_at: NOW - 60, classes: [{ klass: 'SyncJob', count }], ...extra,
});
const page = (groups: ErrorGroup[], extra = {}) => ({
  total: 40_000, cursor: 0, scanned: 20_000, next_cursor: null, folded: 0, groups, ...extra,
});
const listing = { total: 40_000, page: 0, count: 25, entries: [] };

type Handler = (url: URL) => unknown;
const stub = (groups: Handler, sweep: Handler = () => ({ ok: true, count: 3, matched: 3, done: true, cursor: 0 })) =>
  stubFetch((url, init) => {
    if (init?.method === 'POST') return sweep(url);
    return url.pathname.endsWith('/groups') ? groups(url) : listing;
  });
const rowOf = (text: string) => screen.getByText(text).closest('tr')!;

afterEach(() => {
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
  for (const toast of toasts()) dismissToast(toast.id);
});

describe('error groups', () => {
  it('reads the set a stretch at a time and adds the counts up', async () => {
    const fetchMock = stub((url) =>
      url.searchParams.get('cursor') === '0'
        ? page([group(TIMEOUT, 'Net::ReadTimeout', 'timed out after Ns', 12_000), group(DECLINED, 'CardError', 'declined', 5)], { next_cursor: 20_000 })
        : page([group(TIMEOUT, 'Net::ReadTimeout', 'timed out after Ns', 8_000)], { cursor: 20_000 }),
    );
    renderPage('/retries?view=errors', '/retries', Retries);

    await waitFor(() => expect(rowOf('Net::ReadTimeout')).toHaveTextContent('20,000'));
    // The walk reached the end of the set, so the count carries no "+".
    expect(rowOf('Net::ReadTimeout')).not.toHaveTextContent('20,000+');
    expect(rowOf('CardError')).toHaveTextContent('declined');
    expect(requests(fetchMock).filter(({ url }) => url.pathname.endsWith('/groups')).map(({ url }) => url.searchParams.get('cursor'))).toEqual(['0', '20000']);
  });

  it('marks every count as a lower bound when it stops before the end, and can go on', async () => {
    stub((url) => {
      const cursor = Number(url.searchParams.get('cursor'));
      return page([group(TIMEOUT, 'Net::ReadTimeout', 'm', 10)], { total: 120_000, cursor, next_cursor: cursor < 100_000 ? cursor + 20_000 : null });
    });
    renderPage('/dead?view=errors', '/dead', Dead);

    // Five stretches, then it asks.
    expect(await screen.findByText(t('groups.partial', { n: '100,000', total: '120,000' }))).toBeInTheDocument();
    expect(rowOf('Net::ReadTimeout')).toHaveTextContent('50+');

    fireEvent.click(screen.getByRole('button', { name: t('groups.continue') }));

    await waitFor(() => expect(rowOf('Net::ReadTimeout')).toHaveTextContent('60'));
    expect(rowOf('Net::ReadTimeout')).not.toHaveTextContent('60+');
  });

  it('kills one group through its own path after a confirm that names the count', async () => {
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(true);
    const fetchMock = stub(() => page([group(TIMEOUT, 'Net::ReadTimeout', 'm', 12_033)]));
    renderPage('/retries?view=errors', '/retries', Retries);
    await screen.findByText('Net::ReadTimeout');

    fireEvent.click(within(rowOf('Net::ReadTimeout')).getByRole('button', { name: t('actions.kill') }));

    await waitFor(() => expect(requests(fetchMock).some(({ method }) => method === 'POST')).toBe(true));
    expect(confirm.mock.calls[0][0]).toContain('12,033');
    const sent = requests(fetchMock).find(({ method }) => method === 'POST')!;
    expect(sent.url.pathname).toBe(`/wurk/api/retries/groups/${TIMEOUT}/kill`);
    // What is left is read again once the action is through.
    await waitFor(() => expect(requests(fetchMock).filter(({ url }) => url.pathname.endsWith('/groups'))).toHaveLength(2));
  });

  it('spreads a group\'s retries over the chosen time, keeping one end for every request', async () => {
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(true);
    const fetchMock = stub(
      () => page([group(TIMEOUT, 'Net::ReadTimeout', 'm', 1500)]),
      (url) =>
        url.searchParams.get('cursor') === '0'
          ? { ok: true, count: 1000, matched: 1000, done: false, cursor: 40, until: 1_900_000_900.5 }
          : { ok: true, count: 500, matched: 500, done: true, cursor: 90, until: 1_900_000_900.5 },
    );
    renderPage('/retries?view=errors', '/retries', Retries);
    await screen.findByText('Net::ReadTimeout');

    fireEvent.change(screen.getByRole('combobox', { name: t('actions.spread') }), { target: { value: '15' } });
    fireEvent.click(within(rowOf('Net::ReadTimeout')).getByRole('button', { name: t('actions.retry') }));

    expect(await screen.findByText(t('toast.spread', { n: '1,500', time: '15 minutes' }))).toBeInTheDocument();
    expect(confirm.mock.calls[0][0]).toContain('15 minutes');
    const sent = requests(fetchMock).filter(({ method }) => method === 'POST').map(({ url }) => `${url.pathname}${url.search}`);
    expect(sent).toEqual([
      `/wurk/api/retries/groups/${TIMEOUT}/spread?minutes=15&cursor=0`,
      `/wurk/api/retries/groups/${TIMEOUT}/spread?minutes=15&cursor=40&until=1900000900.5`,
    ]);
  });

  it('opens the group\'s jobs as a list, which can be left again', async () => {
    const fetchMock = stub(() => page([group(TIMEOUT, 'Net::ReadTimeout', 'm', 2)]));
    const { history } = renderPage('/dead?view=errors', '/dead', Dead);
    await screen.findByText('Net::ReadTimeout');

    const row = rowOf('Net::ReadTimeout');
    expect(row).toHaveAttribute('tabindex', '0');
    fireEvent.keyDown(row, { key: 'Enter' });

    await waitFor(() => expect(history.get()).toBe(`/dead?group=${TIMEOUT}`));
    // A path, not a parameter: a server that predates groups lists the whole set
    // for one, under the group's name and with Delete beside it.
    await waitFor(() => expect(requests(fetchMock).some(({ url }) => url.pathname === `/wurk/api/dead/groups/${TIMEOUT}`)).toBe(true));
    fireEvent.input(await screen.findByRole('searchbox'), { target: { value: 'req_9' } });
    await waitFor(() => expect(history.get()).toBe(`/dead?group=${TIMEOUT}&substr=req_9`));
    fireEvent.click(screen.getByRole('button', { name: t('groups.show_all') }));
    await waitFor(() => expect(history.get()).toBe('/dead'));
  });

  it('goes back from a group to the errors it was opened from', async () => {
    stub(() => page([group(TIMEOUT, 'Net::ReadTimeout', 'm', 2)]));
    const { history } = renderPage('/dead', '/dead', Dead);
    fireEvent.click(await screen.findByRole('button', { name: t('groups.errors') }));
    fireEvent.keyDown((await screen.findByText('Net::ReadTimeout')).closest('tr')!, { key: 'Enter' });
    await waitFor(() => expect(history.get()).toBe(`/dead?group=${TIMEOUT}`));
    history.go(-1);
    await waitFor(() => expect(history.get()).toBe('/dead?view=errors'));
  });

  it('reads the groups again after an action that failed', async () => {
    vi.spyOn(window, 'confirm').mockReturnValue(true);
    const fetchMock = stub(() => page([group(TIMEOUT, 'Net::ReadTimeout', 'm', 2)]), () => { throw new TypeError('network down'); });
    renderPage('/retries?view=errors', '/retries', Retries);
    await screen.findByText('Net::ReadTimeout');
    const reads = () => requests(fetchMock).filter(({ url }) => url.pathname.endsWith('/groups')).length;
    const before = reads();
    fireEvent.click(screen.getByRole('button', { name: t('actions.kill') }));
    await waitFor(() => expect(reads()).toBe(before + 1));
  });

  it('lists the 100 largest and says how many jobs the rest hold', async () => {
    const groups = Array.from({ length: 103 }, (_, i) => group(i.toString(16).padStart(TIMEOUT.length, '0'), `Error${i}`, 'm', 200 - i));
    stub(() => page(groups, { folded: 5 }));
    renderPage('/dead?view=errors', '/dead', Dead);

    expect(await screen.findByText('Error99')).toBeInTheDocument();
    expect(screen.queryByText('Error100')).toBeNull();
    // 100 + 99 + 98, and the 5 the server left out.
    expect(screen.getByText(t('groups.folded', { n: '302' }))).toBeInTheDocument();
  });

  it('offers no action in read-only mode', async () => {
    stubFetch((url) => (url.pathname.endsWith('/groups') ? page([group(TIMEOUT, 'Net::ReadTimeout', 'm', 2)]) : listing), { readOnly: true });
    renderPage('/retries?view=errors', '/retries', Retries);
    await screen.findByText('Net::ReadTimeout');

    await waitFor(() => expect(screen.queryByRole('button', { name: t('actions.delete') })).toBeNull());
    expect(screen.queryByRole('combobox')).toBeNull();
    expect(rowOf('Net::ReadTimeout')).toHaveAttribute('title', t('groups.show_jobs'));
  });
});

describe('addPage', () => {
  it('widens first and last seen and merges the job classes', () => {
    const first = addPage(null, page([group(TIMEOUT, 'E', 'm', 3, { first_at: 100, last_at: 200, classes: [{ klass: 'A', count: 2 }, { klass: 'B', count: 1 }] })], { next_cursor: 5, folded: 1 }));
    const both = addPage(first, page([group(TIMEOUT, 'E', 'm', 4, { first_at: null, last_at: 300, classes: [{ klass: 'B', count: 4 }] })], { cursor: 5, scanned: 5, folded: 2 }));

    expect(both).toMatchObject({ scanned: 10, folded: 3, next: null });
    expect(both.groups).toEqual([
      { id: TIMEOUT, error_class: 'E', message: 'm', count: 7, first_at: 100, last_at: 300, classes: [{ klass: 'B', count: 5 }, { klass: 'A', count: 2 }] },
    ]);
  });
});
