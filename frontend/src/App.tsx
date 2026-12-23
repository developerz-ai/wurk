import { createRouter, type RouteDefinition, type RouterHistory } from '@solidjs/router';
import { preloadPages, registerPages } from './pageChunks';
import RouteProgress from './components/RouteProgress';
import { QueryClient, QueryClientProvider } from '@tanstack/solid-query';
import { Loading, lazy, createEffect, createSignal, onSettled, type ParentProps } from 'solid-js';
import { Show } from 'solid-js';
import { useMeta } from './hooks/useMeta';
import { basePath } from './basePath';
import { t } from './i18n';
import { useLiveTick } from './tick';
import Nav from './components/Nav';
import { PageSkeleton } from './components/Skeleton';
import ErrorBoundary from './components/ErrorBoundary';
import { Toasts } from './toast';
import Icon from './components/Icon';
import { ariaBool } from './aria';

// Each page is a lazy chunk: the initial load ships only the shell + landing
// page, and every other tab streams in on navigation behind the Suspense
// skeleton in the layout. Keeps first paint small and fast. Solid's `lazy`
// pairs with the layout's <Loading> the same way React.lazy did.
const Dashboard = lazy(() => import('./pages/Dashboard'));
const Queues = lazy(() => import('./pages/Queues'));
const Retries = lazy(() => import('./pages/Retries'));
const Scheduled = lazy(() => import('./pages/Scheduled'));
const Dead = lazy(() => import('./pages/Dead'));
const Busy = lazy(() => import('./pages/Busy'));
const Batches = lazy(() => import('./pages/Batches'));
const BatchDetail = lazy(() => import('./pages/BatchDetail'));
const Flows = lazy(() => import('./pages/Flows'));
const FlowDetail = lazy(() => import('./pages/FlowDetail'));
const Limiters = lazy(() => import('./pages/Limiters'));
const Cron = lazy(() => import('./pages/Cron'));
const Metrics = lazy(() => import('./pages/Metrics'));
const Profiles = lazy(() => import('./pages/Profiles'));
const Search = lazy(() => import('./pages/Search'));
const Extension = lazy(() => import('./pages/Extension'));
const NotFound = lazy(() => import('./pages/NotFound'));

// The nav preloads a page's chunk on hover through this table (pageChunks.ts),
// and every chunk loads once the browser is idle.
registerPages(
  {
    '/': Dashboard, '/queues': Queues, '/retries': Retries, '/scheduled': Scheduled, '/dead': Dead,
    '/busy': Busy, '/batches': Batches, '/flows': Flows, '/limiters': Limiters, '/cron': Cron,
    '/metrics': Metrics, '/profiles': Profiles, '/search': Search, '/ext/': Extension,
  },
  [BatchDetail, FlowDetail, NotFound],
);

const qc = new QueryClient({
  defaultOptions: {
    queries: {
      staleTime: 5000,
      retry: 1,
    },
  },
});

export function ReadOnlyBanner() {
  const meta = useMeta();
  return (
    <Show when={meta.data?.read_only}>
      <div
        role="status"
        style={{
          background: 'var(--warning)',
          color: 'var(--color-warning-content)',
          'text-align': 'center',
          padding: '0.5rem 1rem',
          'font-weight': 600,
          'font-size': '13px',
          'letter-spacing': '0.01em',
          'border-radius': '8px',
          'margin-bottom': '1.75rem',
        }}
      >
        {meta.data?.read_only_message || t('readonly.banner')}
      </div>
    </Show>
  );
}

const NAV_COLLAPSED_KEY = 'wurk-nav-collapsed';

// Root layout: the persistent shell (hamburger, main content, nav) that wraps
// every route. The router renders the matched route into `props.children`,
// which lives inside the <Loading> so lazy chunks fall back to the skeleton.
export function Layout(props: ParentProps) {
  // The shell outlives every route, so owning the tick here gives the relative
  // labels on whichever page is mounted one interval between them — rather than
  // one per page, or one per cell in a table of hundreds.
  useLiveTick();
  onSettled(preloadPages);

  const [navOpen, setNavOpen] = createSignal(false);
  // The phone drawer. While it is open the page behind the scrim is inert, so
  // Tab goes from the toggle straight into the nav, which follows it in the DOM
  // once <main> is skipped.
  let toggle!: HTMLButtonElement;
  let main!: HTMLElement;
  // Where focus lands once the drawer has closed: <main> has to stop being
  // inert before it can take it.
  let focusNext: HTMLElement | null = null;
  const closeNav = (next: HTMLElement) => {
    if (!navOpen()) return;
    focusNext = next;
    setNavOpen(false);
  };
  createEffect(navOpen, (open) => {
    if (!open) {
      focusNext?.focus();
      focusNext = null;
      return;
    }
    const onKeyDown = (e: KeyboardEvent) => {
      // A menu open inside the nav took this Escape for itself.
      if (e.key === 'Escape' && !e.defaultPrevented) closeNav(toggle);
    };
    document.addEventListener('keydown', onKeyDown);
    return () => document.removeEventListener('keydown', onKeyDown);
  });
  onSettled(() => {
    // Past the breakpoint the nav is pinned and its toggle is gone, so a drawer
    // left open would strand the page inert.
    const wide = window.matchMedia?.('(min-width: 768px)');
    if (!wide) return;
    const onChange = () => wide.matches && setNavOpen(false);
    wide.addEventListener('change', onChange);
    return () => wide.removeEventListener('change', onChange);
  });
  // Desktop-only: pin the rail collapsed (icons) or expanded (full), persisted
  // so the choice survives reloads.
  const [collapsed, setCollapsed] = createSignal(
    (() => {
      // localStorage can throw SecurityError / QuotaExceededError in private mode
      // or cross-origin iframes — same guard the write path uses.
      try {
        return typeof localStorage !== 'undefined' && localStorage.getItem(NAV_COLLAPSED_KEY) === '1';
      } catch {
        return false;
      }
    })(),
  );

  // Track prefers-reduced-motion reactively; subscribe to changes and clean up
  // on unmount to avoid a dangling listener.
  const [prefersReducedMotion, setPrefersReducedMotion] = createSignal(
    typeof window !== 'undefined' &&
      window.matchMedia?.('(prefers-reduced-motion: reduce)').matches === true,
  );

  onSettled(() => {
    if (typeof window === 'undefined') return;
    const mq = window.matchMedia?.('(prefers-reduced-motion: reduce)');
    if (!mq) return;
    const handler = () => setPrefersReducedMotion(mq.matches);
    mq.addEventListener('change', handler);
    return () => mq.removeEventListener('change', handler);
  });
  const toggleCollapsed = () =>
    setCollapsed((c) => {
      const next = !c;
      try {
        localStorage.setItem(NAV_COLLAPSED_KEY, next ? '1' : '0');
      } catch {
        /* storage disabled (private mode) — keep the in-memory state */
      }
      return next;
    });

  return (
    <QueryClientProvider client={qc}>
      <div style={{ display: 'flex', 'min-height': '100vh' }}>
        <button
          ref={toggle}
          type="button"
          class="hamburger"
          style={{ position: 'fixed', top: '12px', 'inset-inline-start': '12px', 'z-index': 200 }}
          onClick={() => setNavOpen((o) => !o)}
          aria-label={t('nav.toggle')}
          aria-expanded={ariaBool(navOpen())}
          aria-controls="wurk-nav"
        >
          <Icon name="bars" />
        </button>

        <main
          ref={main}
          tabindex={-1}
          inert={navOpen()}
          class="main-content"
          style={{
            flex: 1,
            padding: '1.5rem',
            // Reserve the rail or full nav width depending on the pinned state;
            // the mobile media query overrides this to 0 (drawer overlay).
            'margin-inline-start': collapsed() ? 'var(--nav-rail)' : 'var(--nav-width)',
            // Match the nav rail exactly (same --dur-page / --ease-emphasized)
            // so the content glides in lockstep with the width change; drop it
            // for users who asked for less motion.
            transition: prefersReducedMotion() ? 'none' : 'margin var(--dur-page) var(--ease-emphasized)',
          }}
        >
          <RouteProgress />
          <ReadOnlyBanner />
          <ErrorBoundary>
            <Loading fallback={<PageSkeleton />}>{props.children}</Loading>
          </ErrorBoundary>
        </main>

        <Nav
          open={navOpen()}
          onClose={() => closeNav(main)}
          collapsed={collapsed()}
          onToggleCollapse={toggleCollapsed}
        />

        <Toasts />
      </div>
    </QueryClientProvider>
  );
}

// The route table, separate from the router so tests can mount it on a memory
// history. Besides Wurk's own paths it answers Sidekiq::Web's (/morgue,
// /queues/:name, /retries/:key, /scheduled/:key, /morgue/:key,
// /metrics/:klass) so bookmarks and links from a Sidekiq install keep landing
// on the matching page.
export const routes: RouteDefinition[] = [
  { path: '/', component: Dashboard },
  { path: '/queues', component: Queues },
  { path: '/queues/:name', component: Queues },
  { path: '/retries', component: Retries },
  { path: '/retries/:key', component: Retries },
  { path: '/scheduled', component: Scheduled },
  { path: '/scheduled/:key', component: Scheduled },
  { path: '/dead', component: Dead },
  { path: '/dead/:key', component: Dead },
  { path: '/morgue', component: Dead },
  { path: '/morgue/:key', component: Dead },
  { path: '/busy', component: Busy },
  { path: '/batches', component: Batches },
  { path: '/batches/:bid', component: BatchDetail },
  { path: '/flows', component: Flows },
  { path: '/flows/:fid', component: FlowDetail },
  { path: '/limiters', component: Limiters },
  { path: '/cron', component: Cron },
  { path: '/metrics', component: Metrics },
  { path: '/metrics/:klass', component: Metrics },
  { path: '/profiles', component: Profiles },
  { path: '/search', component: Search },
  { path: '/ext/:tab', component: Extension },
  { path: '*', component: NotFound },
];

export default function App(props: { history?: RouterHistory }) {
  const Router = createRouter({ routes, base: basePath(), history: props.history });
  return <Router>{(route) => <Layout>{route.children}</Layout>}</Router>;
}
