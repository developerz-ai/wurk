import { keepPreviousData } from '@tanstack/solid-query';
import { useSearchParams } from '@solidjs/router';
import { useQuery } from '../query';
import { createSignal } from 'solid-js';
import { JOB_SET_PAGE_SIZE, jobSetQuery } from '../routeQueries';
import { formatNumber } from '../utils';
import { maxPageOf } from '../components/Pagination';
import { usePageParam } from './usePageParam';
import { useResetPageOnEmpty } from './useResetPageOnEmpty';
import { useServedPage } from './useServedPage';
import type { JobSetName } from './useJobSetActions';

// GET /api/<set> (ApiController#render_sorted_set). `page` is the page the
// server actually served and `max_page` the deepest it will serve, both
// 0-indexed like the request's `?page=`. Under `?substr=` or for a group the
// server adds `filtered_total`, a lower bound when `filtered_total_exact` is
// false (the scan hit its budget); `cursor` and `scanned` say which stretch of
// the set it read, and `next_cursor` where to carry on, null at the end.
// `total` is always the whole set. Every optional field is read defensively so
// an older server degrades to the unfiltered total.
export interface JobSetResponse<E> {
  total: number;
  page: number;
  count: number;
  entries: E[];
  max_page?: number;
  filtered_total?: number;
  filtered_total_exact?: boolean;
  cursor?: number;
  scanned?: number;
  next_cursor?: number | null;
}

/** The stretch of the set a narrowed listing covers, 1-based and inclusive. */
export interface ScannedRange {
  from: number;
  to: number;
  total: number;
  /** Offset the next stretch starts at; null once the end was reached. */
  next: number | null;
}

export { JOB_SET_PAGE_SIZE };

const POLL_MS = 5000;

// Query + paging + filter state shared by the Retries / Scheduled / Dead
// tables. The filter and the error group live in the URL (`?substr=`, as in
// Sidekiq Web, and `?group=`), so a narrowed list can be shared and survives a
// reload.
export function useJobSetList<E>(set: JobSetName, initialFilter = '') {
  const [page, setPage] = usePageParam();
  const [params, setParams] = useSearchParams<{ substr?: string; group?: string; view?: string }>();
  // A `/retries/:key` link starts filtered with no `?substr=`. The URL cannot
  // hold an empty one, so emptying the box there is remembered here.
  const [cleared, setCleared] = createSignal(false);
  const [from, setFrom] = createSignal(0);
  const filter = () => params.substr ?? (cleared() ? '' : initialFilter);
  const group = () => params.group ?? '';

  // Whatever narrows the list changed: the page and the scan position belong
  // to the old one.
  const narrow = (next: { substr?: string; group?: string }, replace: boolean) => {
    setCleared(!next.substr);
    setFrom(0);
    setParams({ substr: next.substr || undefined, group: next.group || undefined, view: undefined, page: undefined }, { replace });
  };
  // Typed a letter at a time, so not a history entry each.
  const onFilterChange = (substr: string) => narrow({ substr, group: group() }, true);
  // Entries of their own: Back returns to the errors.
  const showGroup = (id: string) => narrow({ group: id }, false);
  const leaveGroup = () => narrow({}, false);

  // `?view=errors`: the set grouped by error instead of job by job.
  const byError = () => params.view === 'errors';
  const setByError = (on: boolean) => {
    setFrom(0);
    setParams(on ? { view: 'errors', substr: undefined, group: undefined, page: undefined } : { view: undefined });
  };

  const filtered = () => filter() !== '' || group() !== '';

  // keepPreviousData: a new page/filter key would otherwise drop the query
  // back to pending and blank the table on every keystroke.
  const query = useQuery<JobSetResponse<E>>(() => ({
    ...(jobSetQuery(set, page(), { substr: filter(), group: group(), from: from() }) as {
      queryKey: unknown[];
      queryFn: () => Promise<JobSetResponse<E>>;
    }),
    placeholderData: keepPreviousData,
    // An unfiltered page is one round trip. A narrowed one walks up to 20,000
    // entries, too much to repeat every few seconds per open tab.
    refetchInterval: filtered() ? false : POLL_MS,
  }));

  useResetPageOnEmpty(page, setPage, () => !!query.data && !query.isPlaceholderData, () => (query.data?.entries.length ?? 0) === 0);

  useServedPage(page, setPage, () => query.data, () => query.isPlaceholderData);

  // The rows and counts on screen are the last filter's or page's until this
  // one's arrive: nothing may be acted on by them.
  const stale = () => query.isPlaceholderData;

  const inexact = () => query.data?.filtered_total_exact === false;

  // Display label for the rows matching the active filter ("1,204" or, past
  // the server's scan budget, "20,000+"); undefined when unfiltered or the
  // server doesn't report it.
  const matching = (): string | undefined => {
    const n = query.data?.filtered_total;
    if (!filtered() || stale() || typeof n !== 'number') return undefined;
    return `${formatNumber(n)}${inexact() ? '+' : ''}`;
  };

  // The part of the set a narrowed list was read from, when that is not all of
  // it. Undefined otherwise, and against a server that does not say.
  const scanned = (): ScannedRange | undefined => {
    const data = query.data;
    if (!filtered() || typeof data?.scanned !== 'number') return undefined;
    const start = data.cursor ?? 0;
    const next = data.next_cursor ?? null;
    return start === 0 && next === null ? undefined : { from: start + 1, to: start + data.scanned, total: data.total, next };
  };
  const scanFrom = (offset: number) => {
    setFrom(offset);
    setPage(1);
  };

  // Total the pager divides into pages. Under a filter without
  // `filtered_total`, a short page proves it is the last one; otherwise the
  // unfiltered total is the only (upper) bound available.
  const pagerTotal = (): number => {
    const data = query.data;
    if (!data) return 0;
    if (!filtered()) return data.total;
    // The count is complete for the stretch that was read, and the pages are
    // pages of that stretch.
    if (typeof data.scanned === 'number' && typeof data.filtered_total === 'number') return data.filtered_total;
    const full = data.entries.length >= JOB_SET_PAGE_SIZE;
    if (typeof data.filtered_total === 'number') {
      // A lower bound must still leave "Next" open while pages come back full.
      return inexact() && full ? Math.max(data.filtered_total, page() * JOB_SET_PAGE_SIZE + 1) : data.filtered_total;
    }
    if (!full) return (page() - 1) * JOB_SET_PAGE_SIZE + data.entries.length;
    return data.total;
  };

  const maxPage = () => maxPageOf(query.data);

  return { page, setPage, filter, onFilterChange, group, showGroup, leaveGroup, stale, query, byError, setByError, filtered, matching, scanned, scanFrom, pagerTotal, maxPage };
}

// `/retries/:key` style deep links (Sidekiq's "<score>-<jid>", or Wurk's own
// "<score>|<jid>") open the list filtered to that jid.
export function jidFromKey(key: string | undefined): string {
  if (!key) return '';
  return decodeURIComponent(key).split(/[|-]/).pop() ?? '';
}
