import { keepPreviousData } from '@tanstack/solid-query';
import { useQuery } from '../query';
import { onSettled, For, Switch, Match, Show } from 'solid-js';
import { useSearchParams } from '@solidjs/router';
import { Pagination, maxPageOf } from '../components/Pagination';
import { useServedPage } from '../hooks/useServedPage';
import { SortableTh } from '../components/SortableTh';
import { useSort, type Accessors } from '../hooks/useSort';
import { usePageParam } from '../hooks/usePageParam';
import { useResetPageOnEmpty } from '../hooks/useResetPageOnEmpty';
import { t } from '../i18n';
import { RefreshError } from '../components/RefreshError';
import { PageHeader } from '../components/PageHeader';
import { formatNumber, relativeTime, truncate } from '../utils';
import { SkeletonTable } from '../components/Skeleton';
import { appHref, basePath } from '../basePath';
import { getJSON } from '../http';
import { FilterBox } from '../components/FilterBox';
import { ariaBool } from '../aria';

interface Batch {
  bid: string;
  description: string | null;
  total: number;
  pending: number;
  failures: number;
  complete: boolean;
  created_at: number | null;
  complete_at: number | null;
}

interface BatchesResponse {
  total: number;
  page: number;
  max_page?: number;
  count: number;
  batches: Batch[];
}

const PAGE_SIZE = 25;

const SORT: Accessors<Batch> = {
  bid: (b) => b.bid,
  description: (b) => b.description ?? '',
  total: (b) => b.total,
  pending: (b) => b.pending,
  failures: (b) => b.failures,
  progress: (b) => (b.total > 0 ? (b.total - b.pending) / b.total : 0),
  created: (b) => b.created_at ?? null,
};

// Pro Web's Batches tabs: the live set, and `dead-batches` (a batch with a
// job that died). Both narrow by tag (Pro 8.1 `tags`, BatchSet#scan_tags).
// Tab and tag live in the URL (`?dead=1`, `?tag=`) like `?page=`.
export default function Batches() {
  const [page, setPage] = usePageParam();
  const [search, setSearch] = useSearchParams<{ dead?: string; tag?: string }>();
  const dead = () => search.dead === '1';
  const tag = () => search.tag ?? '';
  const setDead = (on: boolean) => setSearch({ dead: on ? '1' : undefined, page: undefined });
  // Typed a letter at a time, so not a history entry each.
  const setTag = (v: string) => setSearch({ tag: v || undefined, page: undefined }, { replace: true });

  onSettled(() => {
    document.title = `${t('nav.batches')} — Wurk`;
  });

  const q = useQuery<BatchesResponse>(() => ({
    queryKey: ['batches', page(), dead(), tag()],
    placeholderData: keepPreviousData,
    queryFn: () =>
      getJSON<BatchesResponse>(
        `${basePath()}/api/batches?page=${page() - 1}&count=${PAGE_SIZE}${dead() ? '&dead=1' : ''}${
          tag() ? `&tag=${encodeURIComponent(tag())}` : ''
        }`,
      ),
    // One round trip a page; a tag walks its index, which is not worth repeating.
    refetchInterval: tag() ? false : 5000,
  }));

  const controls = (
    <div style={{ display: 'flex', 'flex-wrap': 'wrap', gap: '0.75rem', 'align-items': 'flex-start' }}>
      <div class="obs-seg" role="tablist" aria-label={t('nav.batches')}>
        <button role="tab" aria-selected={ariaBool(!dead())} class={dead() ? '' : 'is-active'} onClick={() => setDead(false)}>
          {t('batches.active')}
        </button>
        <button role="tab" aria-selected={ariaBool(dead())} class={dead() ? 'is-active' : ''} onClick={() => setDead(true)}>
          {t('batches.dead')}
        </button>
      </div>
      <FilterBox value={tag()} onChange={setTag} placeholder={t('batches.tag_placeholder')} />
    </div>
  );

  // keepPreviousData hands the previous page's rows (and its `page`) to the new
  // key while that loads; neither hook may act on those.
  useServedPage(page, setPage, () => q.data, () => q.isPlaceholderData);

  useResetPageOnEmpty(page, setPage, () => !!q.data && !q.isPlaceholderData, () => (q.data?.batches.length ?? 0) === 0);

  const { sorted, sort, toggle } = useSort(() => q.data?.batches ?? [], SORT);

  // Header and controls stay mounted across loads, so the tag input keeps
  // focus while a new filter fetches.
  return (
    <div>
      <PageHeader icon="table-cells-large" title={t('nav.batches')} summary={t('summaries.batches')}>
        <Show when={q.data}>{(data) => <span class="badge badge-accent">{formatNumber(data().total)}</span>}</Show>
      </PageHeader>
      {controls}
      <Switch>
        <Match when={q.isPending}>
          <SkeletonTable rows={8} cols={7} />
        </Match>
        <Match when={!q.data}>
          <div class="empty-state" style={{ color: 'var(--danger)' }}>{t('common.error')}</div>
        </Match>
        <Match when={q.data}>
          {(data) => (
            <div>
              <RefreshError when={q.isError} />
              <Show when={sorted().length > 0} fallback={<div class="empty-state">{t('common.empty')}</div>}>
                <div class="table-wrapper">
                  <table>
                    <thead>
                      <tr>
                        <SortableTh label={t('table.bid')} sortKey="bid" sort={sort()} onSort={toggle} />
                        <SortableTh label={t('table.description')} sortKey="description" sort={sort()} onSort={toggle} />
                        <SortableTh label={t('table.total')} sortKey="total" sort={sort()} onSort={toggle} />
                        <SortableTh label={t('table.pending')} sortKey="pending" sort={sort()} onSort={toggle} />
                        <SortableTh label={t('table.failures')} sortKey="failures" sort={sort()} onSort={toggle} />
                        <SortableTh label={t('table.progress')} sortKey="progress" sort={sort()} onSort={toggle} />
                        <SortableTh label={t('table.created')} sortKey="created" sort={sort()} onSort={toggle} />
                      </tr>
                    </thead>
                    <tbody>
                      <For each={sorted()} keyed={(b) => b.bid}>
                        {(batch) => {
                          const pct = () => (batch().total > 0 ? ((batch().total - batch().pending) / batch().total) * 100 : 0);
                          return (
                            <tr>
                              <td style={{ 'font-family': 'monospace', 'font-size': '12px' }}>
                                <a href={appHref(`/batches/${batch().bid}`)} title={batch().bid}>
                                  {truncate(batch().bid, 14)}
                                </a>
                              </td>
                              <td title={batch().description ?? ''}>{truncate(batch().description ?? '—', 40)}</td>
                              <td>{formatNumber(batch().total)}</td>
                              <td style={{ color: batch().pending > 0 ? 'var(--warning)' : 'var(--success)' }}>
                                {formatNumber(batch().pending)}
                              </td>
                              <td style={{ color: batch().failures > 0 ? 'var(--danger)' : undefined }}>
                                {formatNumber(batch().failures)}
                              </td>
                              <td style={{ width: '100px' }}>
                                <div style={{ display: 'flex', 'align-items': 'center', gap: '0.5rem' }}>
                                  <div class="progress-bar-track" style={{ flex: 1 }}>
                                    <div
                                      class="progress-bar-fill"
                                      style={{
                                        width: `${pct()}%`,
                                        background: batch().failures > 0 ? 'var(--danger)' : 'var(--success)',
                                      }}
                                    />
                                  </div>
                                  <span style={{ 'font-size': '11px', color: 'var(--text-muted)', 'min-width': '32px' }}>
                                    {Math.round(pct())}%
                                  </span>
                                </div>
                              </td>
                              <td>{batch().created_at ? relativeTime(batch().created_at!) : '—'}</td>
                            </tr>
                          );
                        }}
                      </For>
                    </tbody>
                  </table>
                </div>
                <Pagination page={page()} total={data().total} count={PAGE_SIZE} maxPage={maxPageOf(data())} onChange={setPage} />
              </Show>
            </div>
          )}
        </Match>
      </Switch>
    </div>
  );
}
