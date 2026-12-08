import { createEffect, createMemo, createSignal, onCleanup, untrack } from 'solid-js';
import { createStore } from 'solid-js';
import {
  MutationObserver,
  QueryObserver,
  useQueryClient,
  type DefaultError,
  type MutateOptions,
  type MutationObserverOptions,
  type QueryClient,
  type QueryKey,
  type QueryObserverResult,
  type UseQueryOptions,
  type UseQueryResult,
} from '@tanstack/solid-query';
import { applyPending, pendingVersion } from './optimistic';

// useQuery without Suspense. @tanstack/solid-query backs `data` with a
// createResource, so reading `data` before the first response suspends the
// nearest <Loading>: the route boundary in App.tsx. That swapped the whole
// page for its skeleton (and detached any open <dialog>, which came back
// non-modal) whenever a modal read a query that had not loaded yet, and it held
// navigation on the old page until the new page's data arrived. Every page
// already draws its own skeleton from `isPending`, so here `data` is a plain
// signal: undefined until the first response, never a suspension.
//
// Same observer, cache and options as solid-query's hook.
export function useQuery<TQueryFnData = unknown, TError = DefaultError, TData = TQueryFnData, TQueryKey extends QueryKey = QueryKey>(
  options: UseQueryOptions<TQueryFnData, TError, TData, TQueryKey>,
): UseQueryResult<TData, TError> {
  const client = useQueryClient();
  // In-flight optimistic edits (optimistic.ts) apply on top of the cached
  // data through `select`; the memo re-runs when an action starts or ends.
  const defaulted = createMemo(() => {
    pendingVersion();
    const o = client.defaultQueryOptions(options());
    o._optimisticResults = 'optimistic';
    const userSelect = o.select;
    const key = o.queryKey;
    o.select = (raw: TQueryFnData) => applyPending(key, (userSelect ? userSelect(raw) : raw) as TData);
    return o;
  });
  // The first options seed the observer; the effect below follows later changes.
  const observer = new QueryObserver<TQueryFnData, TError, TData, TQueryFnData, TQueryKey>(client, untrack(defaulted));
  const initial = observer.getOptimisticResult(untrack(defaulted));
  const [state, setState] = createStore<QueryObserverResult<TData, TError>>({ ...initial, data: undefined } as QueryObserverResult<TData, TError>);
  // `data` lives in a signal holding the query cache's own object, not in the
  // store: a store merges a new object into the one it holds, which would
  // write into the cache's previous data (the data a rollback snapshot in
  // optimistic.ts keeps). The cache never edits data in place and shares
  // structure, so a row that did not change is the same object on the next
  // poll and a <For> keeps its DOM.
  // Boxed: a TData that is itself a function would be read as a derived
  // signal's compute function.
  const [data, setData] = createSignal<{ value: TData | undefined }>(
    { value: initial.data },
    { equals: (a, b) => a.value === b.value },
  );

  const apply = (result: QueryObserverResult<TData, TError>) => {
    const { data: next, ...rest } = result;
    // Writes in one tick commit together: Solid 2 batches them itself.
    setState((draft) => Object.assign(draft, rest));
    setData({ value: next });
  };

  const unsubscribe = observer.subscribe(apply);
  onCleanup(unsubscribe);

  createEffect(defaulted, (o) => {
    observer.setOptions(o);
    apply(observer.getOptimisticResult(o));
  });

  return new Proxy(state, {
    get: (target, prop) => (prop === 'data' ? data().value : Reflect.get(target, prop)),
  }) as UseQueryResult<TData, TError>;
}

// useMutation without a transition. @tanstack/solid-query runs each mutation as
// a Solid 2 `action`, which holds every write made while the request is in
// flight until it settles — including the optimistic edits optimistic.ts makes
// to show the click at once. Here the mutation is plain query-core, so those
// edits paint immediately and `mutate` keeps taking per-call callbacks.
//
// Only `mutate` and `isPending` are exposed: the two the pages use.
export function useMutation<TData = unknown, TError = DefaultError, TVariables = void, TOnMutateResult = unknown>(
  options: () => MutationObserverOptions<TData, TError, TVariables, TOnMutateResult>,
) {
  const client = useQueryClient();
  const observer = new MutationObserver<TData, TError, TVariables, TOnMutateResult>(client, untrack(options));
  const [isPending, setPending] = createSignal(false);

  onCleanup(observer.subscribe((result) => setPending(result.status === 'pending')));
  createEffect(options, (o) => observer.setOptions(o));

  return {
    get isPending() {
      return isPending();
    },
    // The request's failure reaches the options' onError; the returned promise
    // is for callers that want to follow the outcome, so it never rejects.
    mutate: (variables: TVariables, mutateOptions?: MutateOptions<TData, TError, TVariables, TOnMutateResult>) =>
      observer.mutate(variables, mutateOptions).catch(() => undefined),
  };
}

// Warm the cache for a query a click is about to need (a row's detail on
// hover). A no-op while fresh data is cached.
export function prefetch(client: QueryClient, queryKey: QueryKey, queryFn: () => Promise<unknown>, staleTime = 30_000) {
  void client.prefetchQuery({ queryKey, queryFn, staleTime });
}
