import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { cleanup, fireEvent, render, screen, waitFor } from '@solidjs/testing-library';
import App from './App';
import { appHref } from './basePath';
import { t } from './i18n';
import { NAV_PANES } from './navPanes';

const MOUNT = '/admin/jobs';

// The whole app on the browser's own history, mounted where a host app put it.
function openAt(path: string) {
  window.__WURK_BASE__ = MOUNT;
  window.history.replaceState(null, '', MOUNT + path);
  return render(() => <App />);
}

const navLink = (name: string) =>
  [...document.querySelectorAll<HTMLAnchorElement>('nav a.wurk-navlink')].find((a) => a.textContent?.trim() === name)!;

describe('links under a mount path', () => {
  beforeEach(() => {
    vi.stubGlobal('fetch', vi.fn((input: RequestInfo | URL) => {
      const url = String(input);
      const body = url.includes('/api/meta')
        ? { read_only: false, custom_tabs: [{ path: 'locks/', name: 'Locks', ext_name: 'locks' }] }
        : url.includes('/api/processes') || url.includes('/api/queues') ? [] : {};
      return Promise.resolve({ ok: true, status: 200, json: () => Promise.resolve(body), text: () => Promise.resolve('') } as Response);
    }));
  });
  afterEach(() => {
    cleanup();
    delete window.__WURK_BASE__;
    window.history.replaceState(null, '', '/');
    vi.unstubAllGlobals();
  });

  it('points every link of the shell below the mount', async () => {
    openAt('/busy');
    await waitFor(() => expect(navLink('Locks')).toBeTruthy());

    const inApp = [...document.querySelectorAll<HTMLAnchorElement>('nav a[href]')].filter((a) => a.target !== '_blank');

    expect(inApp.map((a) => a.getAttribute('href'))).toEqual([
      MOUNT,
      ...NAV_PANES.map((pane) => (pane.to === '/' ? MOUNT : MOUNT + pane.to)),
      `${MOUNT}/ext/locks`,
    ]);
  });

  it('opens a page inside the app and marks it as the current one', async () => {
    openAt('/');
    const busy = navLink(t('nav.busy'));
    expect(navLink(t('nav.dashboard'))).toHaveAttribute('aria-current', 'page');

    // fireEvent answers false when a handler took the click over from the browser.
    expect(fireEvent.click(busy)).toBe(false);

    expect(await screen.findByRole('heading', { level: 1, name: t('nav.busy') }, { timeout: 5000 })).toBeInTheDocument();
    expect(window.location.pathname).toBe(`${MOUNT}/busy`);
    expect(busy).toHaveAttribute('aria-current', 'page');
    expect(navLink(t('nav.dashboard'))).not.toHaveAttribute('aria-current');
  });

  it('keeps plain paths for a root mount', () => {
    window.__WURK_BASE__ = '';
    expect(appHref('/')).toBe('/');
    expect(appHref('/busy')).toBe('/busy');
  });
});
