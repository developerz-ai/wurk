import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { screen, fireEvent, waitFor } from '@solidjs/testing-library';
import { Layout } from './App';
import { renderRouter } from './test-router-adapter';
import { stubFetch } from './test-page';
import { t } from './i18n';

// The phone drawer. jsdom has no media queries, so the test says which side of
// the 768px breakpoint it is on and can cross it.
function stubViewport(phone: boolean) {
  const listeners = new Set<() => void>();
  const query = (media: string) => ({
    media,
    get matches() {
      return media.includes('max-width') ? phone : media.includes('min-width') ? !phone : false;
    },
    addEventListener: (_: string, fn: () => void) => listeners.add(fn),
    removeEventListener: (_: string, fn: () => void) => listeners.delete(fn),
  });
  vi.stubGlobal('matchMedia', query);
  return (next: boolean) => {
    phone = next;
    listeners.forEach((fn) => fn());
  };
}

describe('phone nav drawer', () => {
  beforeEach(() => stubFetch(() => ({})));
  afterEach(() => vi.unstubAllGlobals());

  const mount = () => {
    const page = () => <a href="/retries">page link</a>;
    return renderRouter({ routes: [{ path: '*', component: page }], root: (props) => <Layout>{props.children}</Layout> });
  };
  const toggle = () => screen.getByRole('button', { name: t('nav.toggle') });
  const main = (view: ReturnType<typeof mount>) => view.container.querySelector('main')!;

  it('names what it controls and whether it is open', () => {
    stubViewport(true);
    const view = mount();

    expect(toggle()).toHaveAttribute('aria-expanded', 'false');
    expect(view.container.querySelector(`#${toggle().getAttribute('aria-controls')}`)?.tagName).toBe('NAV');

    fireEvent.click(toggle());
    expect(toggle()).toHaveAttribute('aria-expanded', 'true');
  });

  // The page behind the scrim is out of reach for a pointer, so it is for Tab.
  it('takes the page behind it out of the tab order while open', () => {
    stubViewport(true);
    const view = mount();
    expect(main(view)).not.toHaveAttribute('inert');

    fireEvent.click(toggle());
    expect(main(view)).toHaveAttribute('inert');

    fireEvent.click(toggle());
    expect(main(view)).not.toHaveAttribute('inert');
  });

  it('closes on Escape and gives focus back to the toggle', async () => {
    stubViewport(true);
    const view = mount();
    fireEvent.click(toggle());
    const link = screen.getByRole('link', { name: 'Queues' });
    link.focus();

    fireEvent.keyDown(link, { key: 'Escape' });

    await waitFor(() => expect(toggle()).toHaveAttribute('aria-expanded', 'false'));
    expect(document.activeElement).toBe(toggle());
    expect(main(view)).not.toHaveAttribute('inert');
  });

  // Rotating a tablet past the breakpoint pins the nav; a page left inert
  // there would have no way back.
  it('closes when the viewport grows past the breakpoint', async () => {
    const setPhone = stubViewport(true);
    const view = mount();
    fireEvent.click(toggle());

    setPhone(false);

    await waitFor(() => expect(main(view)).not.toHaveAttribute('inert'));
    expect(toggle()).toHaveAttribute('aria-expanded', 'false');
  });
});
