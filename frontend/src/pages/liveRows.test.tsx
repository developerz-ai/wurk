import { describe, it, expect, vi, afterEach } from 'vitest';
import { screen, fireEvent, waitFor } from '@solidjs/testing-library';
import type { Component } from 'solid-js';
import { renderPage, stubFetch } from '../test-page';
import { t } from '../i18n';
import Batches from './Batches';
import Cron from './Cron';
import Flows from './Flows';
import Limiters from './Limiters';
import Retries from './Retries';
import Scheduled from './Scheduled';
import Dead from './Dead';

// A poll brings new objects. Rebuilding a row for it drops the focus of whoever
// is on that row's button, and an Enter meant for it goes nowhere.
const NOW = Math.floor(Date.now() / 1000);
const listing = (key: string, rows: unknown[]) => ({ total: rows.length, page: 0, count: 25, [key]: rows });
const limiter = (used: number) => ({ name: 'stripe', type: 'window', fingerprint: 'f', options: {}, status: { used, limit: 60, reset_at: null, 'available?': true } });
const loop = (last: number) => ({ lid: 'l1', schedule: '* * * * *', klass: 'stripe', queue: 'q', tz: null, paused: false, args: [], last_fire_at: NOW - last, next_fire_at: null });
const flow = (pending: number) => ({ fid: 'stripe', state: 'running', total: 60, pending, succeeded: 1, depth: 1, width: 1, created_at: null, finished_at: null, failed_at: null, abandoned_at: null });
const batch = (pending: number) => ({ bid: 'stripe', description: null, total: 60, pending, failures: 0, complete: false, created_at: null, complete_at: null });
const entry = (jid: string) => ({ jid, klass: jid, args: [], error_class: 'E', error_message: 'm', at: NOW, retry_count: 1, score: NOW });

interface Case {
  name: string;
  page: Component;
  before: unknown;
  after: unknown;
  // Text only the second answer puts in the row, or only the first on the page.
  arrives?: string;
  leaves?: string;
}

const CASES: Case[] = [
  { name: 'limiters', page: Limiters, before: listing('limiters', [limiter(7)]), after: listing('limiters', [limiter(42)]), arrives: '42' },
  { name: 'cron', page: Cron, before: [loop(120)], after: [loop(7200)], arrives: '2 hours ago' },
  { name: 'flows', page: Flows, before: listing('flows', [flow(7)]), after: listing('flows', [flow(42)]), arrives: '42' },
  { name: 'batches', page: Batches, before: listing('batches', [batch(7)]), after: listing('batches', [batch(42)]), arrives: '42' },
  // The first job ran, so every row below it moved up one.
  ...([['retries', Retries], ['scheduled', Scheduled], ['dead', Dead]] as const).map(([name, page]) => ({
    name,
    page,
    before: listing('entries', [entry('first'), entry('stripe')]),
    after: listing('entries', [entry('stripe')]),
    leaves: 'first',
  })),
];

describe('a poll with news', () => {
  afterEach(() => vi.unstubAllGlobals());

  it.each(CASES)('/$name keeps the row and the focus inside it', async ({ name, page, before, after, arrives, leaves }) => {
    let answer = before;
    stubFetch(() => answer);
    const { client } = renderPage(`/${name}`, `/${name}`, page);
    const row = (await screen.findAllByText('stripe'))[0].closest('tr')!;
    const control = (row.querySelector('button, a, input') ?? row) as HTMLElement;
    control.focus();

    answer = after;
    await client.invalidateQueries({ queryKey: [name] });

    if (leaves) await waitFor(() => expect(screen.queryByText(leaves)).toBeNull());
    else await waitFor(() => expect(screen.getAllByText('stripe')[0].closest('tr')).toHaveTextContent(arrives!));
    expect(document.activeElement).toBe(control);
  });
});

describe('the next page of a list', () => {
  afterEach(() => vi.unstubAllGlobals());

  it.each([
    ['limiters', Limiters, limiter(1)],
    ['flows', Flows, flow(1)],
  ] as const)('/%s keeps the pager, and the focus on it, while the page loads', async (name, page, row) => {
    let resolveSecond: (v: unknown) => void = () => {};
    const served = (n: number) => ({ total: 75, page: n, max_page: 2, count: 25, [name]: [row] });
    stubFetch((url) => (url.searchParams.get('page') === '1' ? new Promise((resolve) => (resolveSecond = resolve)) : served(0)));
    const { history } = renderPage(`/${name}`, `/${name}`, page);

    const next = await screen.findByRole('button', { name: t('actions.next') });
    next.focus();
    fireEvent.click(next);
    await waitFor(() => expect(history.get()).toContain('page=2'));
    expect(document.activeElement).toBe(next);

    resolveSecond(served(1));
    await waitFor(() => expect(screen.getByText(/Page 2 of 3/)).toBeInTheDocument());
    expect(document.activeElement).toBe(next);
    expect(history.get()).toContain('page=2');
  });
});
