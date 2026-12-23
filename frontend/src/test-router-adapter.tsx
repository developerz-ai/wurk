// Mounts routes on a memory history (or, with `native`, the jsdom location) so
// a test never builds a router by hand. The router gets the app's own base: without
// one, a link that leaves the mount looks fine here and is a 404 in a host app.
import { onCleanup, type ParentProps } from 'solid-js';
import type { JSX } from '@solidjs/web';
import { render } from '@solidjs/testing-library';
import { createRouter, memoryHistory, type RouteDefinition } from '@solidjs/router';
import { appHref, basePath } from './basePath';

type Root = (props: ParentProps) => JSX.Element;

interface Options {
  routes: readonly RouteDefinition[];
  path?: string;
  root?: Root;
  native?: boolean;
  render?: typeof render;
}

function MatchedRouter(props: Required<Pick<Options, 'routes' | 'path'>> & Pick<Options, 'root' | 'native'>) {
  if (props.native) {
    const url = window.location.href;
    const state = window.history.state;
    window.history.replaceState(null, '', appHref(props.path));
    onCleanup(() => window.history.replaceState(state, '', url));
  }
  const Router = createRouter({
    routes: props.routes,
    base: basePath(),
    ...(props.native ? {} : { history: memoryHistory(appHref(props.path)) }),
  });
  return <Router>{(route) => (props.root ? props.root(route) : route.children)}</Router>;
}

/** Render `routes` at `path`; `root` is the layout that wraps the matched route. */
export function renderRouter(options: Options) {
  const mount = options.render ?? render;
  return mount(() => (
    <MatchedRouter routes={options.routes} path={options.path ?? '/'} root={options.root} native={options.native} />
  ));
}

export function routerWrapper(path: string) {
  return (props: { children: JSX.Element }): JSX.Element => (
    <MatchedRouter routes={[{ path: '*', component: () => props.children }]} path={path} />
  );
}
