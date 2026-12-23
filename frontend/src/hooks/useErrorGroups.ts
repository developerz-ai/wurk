import { createSignal, onCleanup } from 'solid-js';
import { basePath } from '../basePath';
import { getJSON } from '../http';
import type { JobSetName } from './useJobSetActions';

// One error in a job set (Wurk::Web::Dashboard::ErrorGroups): the class and
// the message with its ids and numbers masked, so 40,000 timeouts are one row.
export interface ErrorGroup {
  id: string;
  error_class: string;
  message: string;
  count: number;
  first_at: number | null;
  last_at: number | null;
  // Job classes that raised it, most frequent first.
  classes: Array<{ klass: string; count: number }>;
}

// GET /api/<set>/groups?cursor=: the groups of one stretch of the set. The
// server bounds the stretch, so a large set takes several requests.
interface GroupsPage {
  total: number;
  cursor: number;
  scanned: number;
  next_cursor: number | null;
  // Entries of the stretch whose group did not fit the server's cap.
  folded: number;
  groups: ErrorGroup[];
}

export interface GroupsState {
  groups: ErrorGroup[];
  total: number;
  scanned: number;
  folded: number;
  next: number | null;
}

// Stretches read before the page stops and asks. Five cover 100,000 entries.
const AUTO_PAGES = 5;

const earliest = (a: number | null, b: number | null) => (a === null ? b : b === null ? a : Math.min(a, b));
const latest = (a: number | null, b: number | null) => (a === null ? b : b === null ? a : Math.max(a, b));

function mergeClasses(a: ErrorGroup['classes'], b: ErrorGroup['classes']): ErrorGroup['classes'] {
  const counts = new Map(a.map((c) => [c.klass, c.count]));
  for (const { klass, count } of b) counts.set(klass, (counts.get(klass) ?? 0) + count);
  return [...counts].map(([klass, count]) => ({ klass, count })).sort((x, y) => y.count - x.count);
}

function merge(a: ErrorGroup, b: ErrorGroup): ErrorGroup {
  return {
    ...a,
    count: a.count + b.count,
    first_at: earliest(a.first_at, b.first_at),
    last_at: latest(a.last_at, b.last_at),
    classes: mergeClasses(a.classes, b.classes),
  };
}

/** `state` with the next stretch added: counts summed, first and last seen widened. */
export function addPage(state: GroupsState | null, page: GroupsPage): GroupsState {
  const byId = new Map((state?.groups ?? []).map((g) => [g.id, g]));
  for (const g of page.groups) {
    const known = byId.get(g.id);
    byId.set(g.id, known ? merge(known, g) : g);
  }
  return {
    groups: [...byId.values()].sort((a, b) => b.count - a.count),
    total: page.total,
    scanned: page.cursor + page.scanned,
    folded: (state?.folded ?? 0) + page.folded,
    next: page.next_cursor,
  };
}

// Reads the groups a stretch at a time and shows each as it lands, rather than
// one query that answers only once the whole set has been read.
export function useErrorGroups(set: JobSetName) {
  const [state, setState] = createSignal<GroupsState | null>(null);
  const [loading, setLoading] = createSignal(false);
  const [failed, setFailed] = createSignal(false);
  // Only the latest walk may write: reloading or leaving the page drops the rest.
  let walk = 0;

  const read = async (from: number, into: GroupsState | null) => {
    const mine = (walk += 1);
    setLoading(true);
    setFailed(false);
    let acc = into;
    let cursor: number | null = from;
    try {
      for (let i = 0; i < AUTO_PAGES && cursor !== null; i += 1) {
        const page: GroupsPage = await getJSON<GroupsPage>(`${basePath()}/api/${set}/groups?cursor=${cursor}`);
        if (mine !== walk) return;
        acc = addPage(acc, page);
        cursor = acc.next;
        setState(acc);
      }
    } catch {
      if (mine === walk) setFailed(true);
    } finally {
      if (mine === walk) setLoading(false);
    }
  };

  onCleanup(() => {
    walk += 1;
  });

  return {
    state,
    loading,
    failed,
    reload: () => void read(0, null),
    more: () => {
      const s = state();
      if (s && s.next !== null) void read(s.next, s);
    },
  };
}
