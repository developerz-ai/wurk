import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { screen } from '@solidjs/testing-library';
import type { Component } from 'solid-js';
import { requests, renderPage, stubFetch } from '../test-page';
import Retries from './Retries';
import Scheduled from './Scheduled';
import Dead from './Dead';
import Batches from './Batches';

// Sidekiq Web polls these pages (its Live Poll link); an operator watching a
// set drain must not have to reload.
const NOW = Math.floor(Date.now() / 1000);
const row = { jid: 'j1', klass: 'WatchedJob', args: [], error_class: 'E', error_message: 'm', at: NOW, retry_count: 1, score: NOW };
const batch = { bid: 'b1', description: 'WatchedJob', total: 1, pending: 1, failures: 0, complete: false, created_at: NOW, complete_at: null };

const PAGES: Array<[string, Component]> = [
  ['retries', Retries],
  ['scheduled', Scheduled],
  ['dead', Dead],
  ['batches', Batches],
];

describe('live lists', () => {
  beforeEach(() => vi.useFakeTimers({ shouldAdvanceTime: true }));
  afterEach(() => {
    vi.useRealTimers();
    vi.unstubAllGlobals();
  });

  const open = async (path: string, name: string, page: Component) => {
    const fetchMock = stubFetch(() => ({ total: 1, page: 0, count: 25, entries: [row], batches: [batch] }));
    const view = renderPage(path, `/${name}`, page);
    await screen.findByText('WatchedJob');
    return { reads: () => requests(fetchMock).filter(({ url }) => url.pathname === `/wurk/api/${name}`).length, ...view };
  };

  it.each(PAGES)('/%s re-reads itself every 5 seconds', async (name, page) => {
    const { reads } = await open(`/${name}`, name, page);
    const before = reads();

    await vi.advanceTimersByTimeAsync(5_000);

    expect(reads()).toBe(before + 1);
  });

  // A filtered read walks up to 20,000 entries; repeating that every 5s for
  // each open tab is not worth it.
  it('does not poll a filtered list', async () => {
    const { reads } = await open('/retries?substr=Watched', 'retries', Retries);
    const before = reads();

    await vi.advanceTimersByTimeAsync(15_000);

    expect(reads()).toBe(before);
  });
});
