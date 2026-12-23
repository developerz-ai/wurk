import { useQueryClient } from '@tanstack/solid-query';
import { useMutation } from '../query';
import { createSignal } from 'solid-js';
import { basePath } from '../basePath';
import { partialFailure, post, type PartialFailure } from '../http';
import { notifyError, pushToast } from '../toast';
import { t } from '../i18n';
import { formatMinutes, formatNumber } from '../utils';
import { optimistic, statsPatch, type OptimisticContext, type Patch } from '../optimistic';

// The three mutable sorted-set views. The string doubles as the API path
// segment (`<mount>/api/<set>`) and the query key the pages cache under.
export type JobSetName = 'retries' | 'scheduled' | 'dead';

// One page of a sweep: `<set>/all/:cmd?substr=` or `<set>/groups/:group/:cmd`
// (ApiController#sweep_matching).
interface SweepResponse {
  ok: boolean;
  count: number;
  matched: number;
  done: boolean;
  cursor: number;
  // `spread` only: the epoch its window ends at, to send back unchanged.
  until?: number;
}

interface SweepResult {
  applied: number;
  refused: number;
  // Why the first refused job was.
  reason: string;
  done: boolean;
}

export interface Sweep {
  cmd: string;
  substr?: string;
  group?: string;
  // `spread` only: how long to spread the retries over.
  minutes?: number;
}

// A sweep stops after this many requests (up to 1,000 entries each) and says
// so, rather than holding the page in a loop on a set that keeps growing.
const SWEEP_MAX_REQUESTS = 100;

// One request of a sweep. A 422 is an answer too: the jobs it lists were refused
// and put back, the rest is done, and its cursor is past both.
async function sweepStep(url: string): Promise<{ body: SweepResponse; failed: { error: string }[] }> {
  try {
    return { body: (await (await post(url)).json()) as SweepResponse, failed: [] };
  } catch (err) {
    const partial = partialFailure(err) as (PartialFailure & SweepResponse) | null;
    if (typeof partial?.cursor !== 'number') throw err;
    return { body: partial, failed: partial.failed };
  }
}

// Re-targets the exact (score, jid) pair server-side. Mirrors
// Wurk::SortedEntry#id ("<score>|<jid>"); the controller splits it back apart
// and resolves via JobSet#fetch, so float→string round-tripping never matters.
export function entryKey(e: { score: number; jid: string }): string {
  return `${e.score}|${e.jid}`;
}

// Single/bulk/all mutations for one job set. Each invalidates both the set's
// own query and `stats` (the nav badges + dashboard counts read from it) so
// the UI reflects the change without a manual refresh. `post` throws on a
// non-2xx (read-only 403, gone 404, Redis-down 503), so `notifyError` raises a
// status-aware toast for every call site without each page wiring its own.
// A 422 is a partial failure — some entries DID apply — so it gets its own
// count-bearing toast and still refreshes the list.
// solid-query's useMutation takes an options accessor; call `single.mutate(...)`.
// Where an entry goes when an action moves it out of `set`, for the stats
// badges: a retried/enqueued entry joins a queue, a killed one the dead set.
function movedTo(cmd: string): string | null {
  if (cmd === 'kill') return 'dead';
  if (cmd === 'retry' || cmd === 'add_to_queue') return 'enqueued';
  return null;
}

interface ListPage {
  total: number;
  count?: number;
  entries: Array<{ score: number; jid: string }>;
  filtered_total?: number;
}

export function useJobSetActions(set: JobSetName) {
  const qc = useQueryClient();
  const invalidate = () => {
    qc.invalidateQueries({ queryKey: [set] });
    qc.invalidateQueries({ queryKey: ['stats'] });
  };

  const onError = (err: unknown) => {
    const partial = partialFailure(err);
    if (!partial) return notifyError(err);
    const summary = t('toast.partial', { count: partial.count, failed: partial.failed.length });
    // The response guard validates the array, not the individual diagnostics.
    const diagnostics = partial.failed.flatMap((entry: unknown) => {
      if (!entry || typeof entry !== 'object' || Array.isArray(entry)) return [];
      const { key, error } = entry as Record<string, unknown>;
      const fields = [key, error].filter((field): field is string => typeof field === 'string');
      return fields.length ? [fields.join(': ')] : [];
    });
    pushToast([summary, ...diagnostics].join('\n'), 'error');
    invalidate();
  };

  // The rows leave every cached page of the set at once, and the counters
  // move with them, before the request returns.
  const removeKeys = (keys: Set<string> | 'all', cmd: string): Patch[] => {
    const list: Patch = {
      queryKey: [set],
      update: (old: ListPage) => {
        if (!old || !Array.isArray(old.entries)) return old;
        const entries = keys === 'all' ? [] : old.entries.filter((e) => !keys.has(entryKey(e)));
        const gone = old.entries.length - entries.length;
        const total = keys === 'all' ? 0 : Math.max(0, old.total - gone);
        const next: ListPage = { ...old, entries, total, count: entries.length };
        if (typeof old.filtered_total === 'number') next.filtered_total = keys === 'all' ? 0 : Math.max(0, old.filtered_total - gone);
        return next;
      },
    };
    const n = keys === 'all' ? Number.MAX_SAFE_INTEGER : keys.size;
    const counts: Record<string, number> = { [set === 'scheduled' ? 'scheduled' : set === 'dead' ? 'dead' : 'retries']: -n };
    const to = movedTo(cmd);
    if (to && keys !== 'all') counts[to] = n;
    return [list, statsPatch(counts)];
  };

  const single = useMutation(() => {
    const o = optimistic(qc, ({ key, cmd }: { key: string; cmd: string }) => removeKeys(new Set([key]), cmd), [[set], ['stats']]);
    return {
      mutationFn: ({ key, cmd }: { key: string; cmd: string }) =>
        post(`${basePath()}/api/${set}/${encodeURIComponent(key)}`, { cmd }),
      onMutate: o.onMutate,
      onError: (err: unknown, _v: { key: string; cmd: string }, ctx: OptimisticContext | undefined) => {
        o.rollback(ctx);
        onError(err);
      },
      onSettled: o.onSettled,
    };
  });

  const bulk = useMutation(() => {
    const o = optimistic(qc, ({ keys, cmd }: { keys: string[]; cmd: string }) => removeKeys(new Set(keys), cmd), [[set], ['stats']]);
    return {
      mutationFn: ({ keys, cmd }: { keys: string[]; cmd: string }) => post(`${basePath()}/api/${set}`, { keys, cmd }),
      onMutate: o.onMutate,
      onError: (err: unknown, _v: { keys: string[]; cmd: string }, ctx: OptimisticContext | undefined) => {
        o.rollback(ctx);
        onError(err);
      },
      onSettled: o.onSettled,
    };
  });

  const all = useMutation(() => {
    const o = optimistic(qc, (cmd: string) => removeKeys('all', cmd), [[set], ['stats']]);
    return {
      mutationFn: (cmd: string) => post(`${basePath()}/api/${set}/all/${cmd}`),
      onMutate: o.onMutate,
      onError: (err: unknown, _v: string, ctx: OptimisticContext | undefined) => {
        o.rollback(ctx);
        onError(err);
      },
      onSettled: o.onSettled,
    };
  });

  // `cmd` over every entry the filter or error group matches: each POST applies
  // at most 1,000 matches within the server's scan budget and hands back a
  // cursor, so the sweep follows it until the server reports the end of the
  // set. `swept` is the running count for the action bar while it goes.
  //
  // A group and a spread have paths of their own rather than a parameter on
  // `all/<cmd>`: a server that predates them ignores the parameter, and would
  // apply `cmd` to the whole set at once. It refuses the unknown path.
  const [swept, setSwept] = createSignal<number | null>(null);
  const sweep = useMutation(() => ({
    mutationFn: async ({ cmd, substr, group, minutes }: Sweep) => {
      const path = `${basePath()}/api/${set}/${group ? `groups/${encodeURIComponent(group)}` : 'all'}/${cmd}`;
      const query = new URLSearchParams({ ...(substr ? { substr } : {}), ...(minutes ? { minutes: String(minutes) } : {}) });
      const result: SweepResult = { applied: 0, refused: 0, reason: '', done: false };
      query.set('cursor', '0');
      setSwept(0);
      for (let i = 0; i < SWEEP_MAX_REQUESTS; i += 1) {
        const { body, failed } = await sweepStep(`${path}?${query}`);
        result.applied += body.count;
        result.refused += failed.length;
        result.reason ||= String(failed[0]?.error ?? '');
        setSwept(result.applied);
        if (body.done) return { ...result, done: true };
        query.set('cursor', String(body.cursor));
        // The end of a spread's window is fixed by its first request.
        if (body.until !== undefined) query.set('until', String(body.until));
      }
      return result;
    },
    onSuccess: ({ applied, refused, reason, done }: SweepResult, { minutes }: Sweep) => {
      const n = formatNumber(applied);
      const summary = !done
        ? t('toast.swept_partial', { n })
        : minutes
          ? t('toast.spread', { n, time: formatMinutes(minutes) })
          : t('toast.swept', { n });
      if (refused === 0) pushToast(summary, 'success');
      else pushToast(`${summary}\n${t('toast.refused', { n: formatNumber(refused), reason })}`, 'error');
      invalidate();
    },
    // Earlier pages may already have applied before a later one failed, so
    // the list is stale either way.
    onError: (err: unknown) => {
      onError(err);
      if (swept()) pushToast(t('toast.swept_partial', { n: formatNumber(swept()!) }), 'error');
      invalidate();
    },
    onSettled: () => setSwept(null),
  }));

  // What an "all" button does: the whole set in one request, or a sweep when a
  // filter or a group narrows it, or when the retries are to be spread out.
  const runAll = (cmd: string, narrow: { substr?: string; group?: string }, minutes: number, onDone: () => void) => {
    // Done or failed: a sweep that failed has changed the set up to there.
    if (cmd === 'retry' && minutes > 0) void sweep.mutate({ cmd: 'spread', ...narrow, minutes }, { onSettled: onDone });
    else if (narrow.substr || narrow.group) void sweep.mutate({ cmd, ...narrow }, { onSettled: onDone });
    else {
      void all.mutate(cmd);
      onDone();
    }
  };

  return { single, bulk, all, sweep, swept, runAll };
}
