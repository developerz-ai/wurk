import { describe, it, expect, vi, afterEach } from 'vitest';
import { screen } from '@solidjs/testing-library';
import type { Component } from 'solid-js';
import { renderPage, stubFetch } from './test-page';
import { t } from './i18n';
import Queues from './pages/Queues';
import Limiters from './pages/Limiters';
import Cron from './pages/Cron';
import Profiles from './pages/Profiles';
import FlowDetail from './pages/FlowDetail';

const NOW = Math.floor(Date.now() / 1000);

const FIXTURES: Record<string, unknown> = {
  queues: [{ name: 'default', size: 1, latency: 1, paused: false, consumers: 1 }],
  limiters: {
    total: 1, page: 0, count: 25,
    limiters: [{ name: 'mailgun', type: 'window', fingerprint: 'f', options: {}, status: { used: 0, limit: 5, reset_at: null, available: true } }],
  },
  cron: [{ lid: 'l1', schedule: '* * * * *', klass: 'TickJob', queue: 'default', tz: null, paused: false, args: [], last_fire_at: null, next_fire_at: NOW }],
  profiles: [{ key: 'k', jid: 'j', token: 't', type: 'cpu', size: 1, elapsed: 1, started_at: NOW }],
};

afterEach(() => vi.unstubAllGlobals());

describe('table headers', () => {
  it.each<[string, Component]>([
    ['queues', Queues],
    ['limiters', Limiters],
    ['cron', Cron],
    ['profiles', Profiles],
  ])('/%s names every column, the actions one included', async (name, page) => {
    stubFetch((url) => FIXTURES[url.pathname.split('/').pop()!] ?? {});
    renderPage(`/${name}`, `/${name}`, page);

    const headers = await screen.findAllByRole('columnheader');
    expect(headers.map((th) => th.textContent?.trim())).not.toContain('');
    expect(headers.at(-1)).toHaveTextContent(t('table.actions'));
  });
});

describe('scroll areas', () => {
  // No row or cell in these takes focus, so without a tab stop of its own a
  // keyboard cannot scroll one.
  it('are reachable by keyboard on the flow page', async () => {
    const node = {
      index: 0, name: null, klass: 'StepJob', queue: 'default', jid: 'j', bid: 'b', state: 'waiting',
      depends_on: [], dependents: [], remaining: 0, piped: false, error: null,
    };
    stubFetch(() => ({
      fid: 'f1', state: 'running', total: 1, pending: 1, succeeded: 0, depth: 1, width: 1, created_at: NOW,
      finished_at: null, failed_at: null, abandoned_at: null, dead_nodes: [], nodes: [node],
    }));
    renderPage('/flows/f1', '/flows/:fid', FlowDetail);

    for (const name of [t('flows.graph'), t('flows.nodes')]) {
      expect(await screen.findByRole('region', { name })).toHaveAttribute('tabindex', '0');
    }
  });
});
