// Router 1 takes a location integration and reads routes from JSX children;
// Router 2 takes `{ routes, history }`. Both export createRouterContext and
// createRoutes, so the version split stays in this helper and no test names a
// symbol absent from the installed version's type declarations.
import { onCleanup, type Component, type JSX, type ParentProps } from 'solid-js';
import { render } from '@solidjs/testing-library';
import * as router from '@solidjs/router';
import type { RouteDefinition } from '@solidjs/router';

// Both versions export RouterContext as a provider value, while the context
// *type* lives in an internal module that Router 1 does not expose via exports.
type RouterContextType = NonNullable<
  typeof router.RouterContext extends { Provider: infer Provider }
    ? Provider extends import('solid-js').ContextProviderComponent<infer T> ? T : never
    : never
>;

type RouterModule = typeof router;
type RouteList = readonly RouteDefinition[];
type Location = { value: string; state?: unknown };
type Setter = (next: Location | string | ((headed: Location) => string | undefined)) => void;
type History = {
  get: () => string | Location;
  set: Setter;
  listen?: (listener: (value?: string | Location) => void) => () => void;
};

function locationOf(value: string | Location): Location {
  return typeof value === 'string' ? { value } : value;
}

function memoryHistory(module: RouterModule, path: string): History {
  const memory = (module as { memoryHistory?: (initial?: string) => History }).memoryHistory;
  if (memory) return memory(path);
  const entries = [path];
  let index = 0;
  const listeners = new Set<(value?: string | Location) => void>();
  return {
    get: () => entries[index]!,
    set: (next) => {
      const value = typeof next === 'function' ? next({ value: entries[index]! }) : locationOf(next).value;
      if (!value) return;
      entries[index] = value;
      listeners.forEach((listener) => listener(value));
    },
    listen: (listener) => {
      listeners.add(listener);
      return () => {
        listeners.delete(listener);
      };
    },
  };
}

type RouterComponent = Component<{ root?: (props: ParentProps) => unknown; children?: JSX.Element }>;

function createRouterComponent(module: RouterModule, routes: RouteList, path: string, native = false): RouterComponent {
  if ('memoryHistory' in module) {
    const create = (module as unknown as {
      createRouter: (config: { routes: RouteList; history?: History }) => RouterComponent;
    }).createRouter;
    return create({ routes, ...(native ? {} : { history: memoryHistory(module, path) }) });
  }
  const history = memoryHistory(module, path);
  const create = module.createRouter as unknown as (config: {
    get: () => Location;
    set: Setter;
    init: (notify: (value?: string | Location) => void) => () => void;
    create: (context: RouterContextType) => void;
    utils: Record<string, unknown>;
  }) => RouterComponent;
  return create({
    get: () => locationOf(history.get()),
    set: history.set,
    init: history.listen ?? (() => () => {}),
    create: () => {},
    utils: {},
  });
}

function MatchedRouter(props: {
  module: RouterModule;
  routes: RouteList;
  path: string;
  root?: (props: ParentProps) => unknown;
  native?: boolean;
  useRouteChildren?: boolean;
  children: JSX.Element;
}) {
  const isRouter2 = 'memoryHistory' in props.module;
  const routes = props.useRouteChildren
    ? [...props.routes, ...([props.children] as unknown[]).flat(Infinity) as RouteDefinition[]]
    : props.routes;
  if (props.native) {
    const url = window.location.href;
    const state = window.history.state;
    window.history.replaceState(null, '', props.path);
    onCleanup(() => window.history.replaceState(state, '', url));
  }
  const Router = props.native && !isRouter2
    ? props.module.Router as RouterComponent
    : createRouterComponent(props.module, routes, props.path, props.native);
  if (isRouter2) {
    return (
      <Router>
        {((route: ParentProps) => props.root ? props.root(route) : route.children) as unknown as JSX.Element}
      </Router>
    );
  }
  return (
    <Router root={props.root}>
      {routes as unknown as JSX.Element}
    </Router>
  );
}

/** Render `ui` inside a matched route at `path` under either installed router. */
export function renderRouter(
  ui: () => JSX.Element,
  options: {
    routes: RouteList;
    path?: string;
    root?: (props: ParentProps) => unknown;
    native?: boolean;
    useRouteChildren?: boolean;
    render?: typeof render;
  },
) {
  const mount = options.render ?? render;
  return mount(() => (
    <MatchedRouter
      module={router}
      routes={options.routes}
      path={options.path ?? '/'}
      root={options.root}
      native={options.native}
      useRouteChildren={options.useRouteChildren}
    >
      {ui()}
    </MatchedRouter>
  ));
}

export function routerWrapper(path: string) {
  return (props: { children: JSX.Element }): JSX.Element => (
    <MatchedRouter module={router} routes={[{ path: '*', component: () => props.children }]} path={path}>
      {props.children}
    </MatchedRouter>
  );
}
