import { createSignal, onSettled, For, Show, Switch, Match } from 'solid-js';
import { Pagination } from '../components/Pagination';
import { activatable } from '../components/activatable';
import { ArgsValue } from '../components/ArgsValue';
import { ErrorCell } from '../components/ErrorCell';
import { ErrorGroups } from '../components/ErrorGroups';
import { ViewSwitch } from '../components/ViewSwitch';
import { t } from '../i18n';
import { basePath } from '../basePath';
import { PageHeader } from '../components/PageHeader';
import { formatArgs, formatNumber, hoverTime, relativeTime } from '../utils';
import JobDetailModal, { type JobEntry, usePrefetchJobDetail } from '../components/JobDetailModal';
import JobSetActionBar, { type ActionDef } from '../components/JobSetActionBar';
import { SortableTh } from '../components/SortableTh';
import { useSort, type Accessors } from '../hooks/useSort';
import { useParams } from '@solidjs/router';
import { useMeta } from '../hooks/useMeta';
import { useSelection } from '../hooks/useSelection';
import { useJobSetActions, entryKey } from '../hooks/useJobSetActions';
import { useJobSetList, jidFromKey, JOB_SET_PAGE_SIZE } from '../hooks/useJobSetList';
import { SkeletonTable } from '../components/Skeleton';
import { FilterBox } from '../components/FilterBox';
import { ScanNotice } from '../components/ScanNotice';
import { RefreshError } from '../components/RefreshError';

interface RetryEntry {
  jid: string;
  klass: string;
  args: unknown;
  error_class: string | null;
  error_message: string | null;
  // `at` is the next-retry epoch (the sorted-set score); see api/serializers.rb#sorted_entry.
  at: number;
  retry_count: number;
  score: number;
  queue?: string;
  enqueued_at?: number | null;
}

const SORT: Accessors<RetryEntry> = {
  klass: (e) => e.klass,
  args: (e) => formatArgs(e.args),
  // One column holds both, so jobs failing the same way end up together.
  error: (e) => (e.error_class === null ? null : `${e.error_class}: ${e.error_message ?? ''}`),
  retry_count: (e) => e.retry_count,
  at: (e) => e.at,
};

const BULK: ActionDef[] = [
  { cmd: 'retry', label: t('actions.retry') },
  { cmd: 'delete', label: t('actions.delete'), danger: true },
  { cmd: 'kill', label: t('actions.kill'), danger: true },
];
const ALL: ActionDef[] = [
  { cmd: 'retry', label: t('actions.retry') },
  { cmd: 'kill', label: t('actions.kill'), danger: true },
  { cmd: 'delete', label: t('actions.delete'), danger: true },
];

export default function Retries() {
  const params = useParams();
  const list = useJobSetList<RetryEntry>('retries', jidFromKey(params.key));
  const query = list.query;
  const [selected, setSelected] = createSignal<JobEntry | null>(null);
  const [selectedKey, setSelectedKey] = createSignal<string | null>(null);
  const meta = useMeta();
  const readOnly = () => meta.data?.read_only ?? false;
  const sel = useSelection();
  // Minutes to spread "Retry all" over; 0 retries at once.
  const [spread, setSpread] = createSignal(0);
  const { single, bulk, all, sweep, swept, runAll } = useJobSetActions('retries');
  const pending = () => single.isPending || bulk.isPending || all.isPending || sweep.isPending;

  const prefetchDetail = usePrefetchJobDetail();
  const detailUrl = (key: string) => `${basePath()}/api/retries/${encodeURIComponent(key)}`;

  onSettled(() => {
    document.title = `${t('nav.retries')} — Wurk`;
  });

  const { sorted, sort, toggle } = useSort(() => query.data?.entries ?? [], SORT);
  const pageKeys = () => sorted().map(entryKey);
  const allChecked = () => pageKeys().length > 0 && pageKeys().every((k) => sel.selected().has(k));
  // A selected row can leave the screen — another page, a new filter, a retry
  // that fired meanwhile. Bulk actions reach only the ones still shown.
  const chosen = () => pageKeys().filter((k) => sel.selected().has(k));

  return (
    <div>
      <PageHeader icon="rotate-right" title={t('nav.retries')} summary={t('summaries.retries')}>
        <Show when={query.data}>{(data) => <span class="badge badge-warning">{formatNumber(data().total)}</span>}</Show>
        <Show when={list.filtered() && list.matching() !== undefined}>
          <span class="badge">{t('common.matching', { n: list.matching()! })}</span>
        </Show>
      </PageHeader>

      <div class="list-controls">
        <ViewSwitch byError={list.byError()} onChange={list.setByError} />
        <Show when={!list.byError()}>
          <FilterBox value={list.filter()} onChange={list.onFilterChange} placeholder={t('common.filter_placeholder_errors')} />
        </Show>
        <Show when={list.group() !== ''}>
          <span class="badge badge-accent">{t('groups.one')}</span>
          <button type="button" class="btn btn-sm btn-ghost" onClick={list.leaveGroup}>{t('groups.show_all')}</button>
        </Show>
      </div>

      <RefreshError when={query.isError && !!query.data} />

      <Switch>
        <Match when={list.byError()}>
          <ErrorGroups
            set="retries"
            actions={readOnly() ? [] : ALL}
            pending={pending()}
            progress={swept()}
            spreadable
            onAction={(cmd, group, minutes, onDone) => runAll(cmd, { group }, minutes, onDone)}
            onShow={list.showGroup}
          />
        </Match>
        <Match when={query.isPending}>
          <SkeletonTable rows={8} cols={6} />
        </Match>
        {/* Gate on the payload, not isError: a failed poll keeps the rows on screen
            and RefreshError says so (useQuery keeps the last good payload). */}
        <Match when={!query.data}>
          <div class="empty-state" style={{ color: 'var(--danger)' }}>{t('common.error')}</div>
        </Match>
        <Match when={query.data}>
          {(data) => (
            <div>
              <Show when={list.scanned()}>
                {(range) => <ScanNotice range={range()} empty={sorted().length === 0} onScan={list.scanFrom} />}
              </Show>
              {/* A stretch without a match still has the rest of the set to act on. */}
              <Show
                when={sorted().length > 0 || list.scanned()}
                fallback={<div class="empty-state">{t('common.empty')}</div>}
              >
                <>
                  <Show when={!readOnly()}>
                    <JobSetActionBar
                      bulk={BULK}
                      all={ALL}
                      selectedCount={chosen().length}
                      total={data().total}
                      filtered={list.filtered()}
                      matching={list.matching()}
                      pending={pending() || list.stale()}
                      onBulk={(cmd) => { bulk.mutate({ keys: chosen(), cmd }); sel.clear(); }}
                      progress={swept()}
                      grouped={list.group() !== ''}
                      spread={spread()}
                      onSpread={setSpread}
                      onAll={(cmd) => runAll(cmd, { substr: list.filter(), group: list.group() }, spread(), sel.clear)}
                    />
                  </Show>
                  <Show when={sorted().length > 0}>
                    <div class="table-wrapper">
                      <table>
                        <thead>
                          <tr>
                            <Show when={!readOnly()}>
                              <th class="row-action">
                                <input type="checkbox" checked={allChecked()} onChange={() => sel.toggleAll(pageKeys())} aria-label={t('table.select_all')} />
                              </th>
                            </Show>
                            <SortableTh label={t('table.class')} sortKey="klass" sort={sort()} onSort={toggle} />
                            <SortableTh label={t('table.error')} sortKey="error" sort={sort()} onSort={toggle} />
                            <SortableTh label={t('table.count')} sortKey="retry_count" sort={sort()} onSort={toggle} />
                            <SortableTh label={t('table.retry_at')} sortKey="at" sort={sort()} onSort={toggle} />
                            <SortableTh label={t('table.args')} sortKey="args" sort={sort()} onSort={toggle} />
                          </tr>
                        </thead>
                        <tbody>
                          <For each={sorted()}>
                            {(entry) => {
                              const argsStr = formatArgs(entry.args);
                              const key = entryKey(entry);
                              return (
                                <tr
                                  class="row-clickable"
                                  {...activatable(() => { setSelected(entry); setSelectedKey(key); })}
                                  onPointerEnter={() => prefetchDetail(entry, detailUrl(key))}
                                  onFocus={() => prefetchDetail(entry, detailUrl(key))}
                                >
                                  <Show when={!readOnly()}>
                                    <td class="row-action" onClick={(e) => e.stopPropagation()}>
                                      <input type="checkbox" checked={sel.selected().has(key)} onChange={() => sel.toggle(key)} aria-label={t('table.select_row')} />
                                    </td>
                                  </Show>
                                  <td class="cell-class" title={entry.klass}>{entry.klass}</td>
                                  <ErrorCell errorClass={entry.error_class} message={entry.error_message} />
                                  <td style={{ color: 'var(--warning)' }}>{entry.retry_count}</td>
                                  <td title={hoverTime(entry.at)}>
                                    {relativeTime(entry.at)}
                                  </td>
                                  <td><ArgsValue str={argsStr} max={40} /></td>
                                </tr>
                              );
                            }}
                          </For>
                        </tbody>
                      </table>
                    </div>
                    <Pagination page={list.page()} total={list.pagerTotal()} count={JOB_SET_PAGE_SIZE} maxPage={list.maxPage()} onChange={list.setPage} />
                  </Show>
                </>
              </Show>
              <JobDetailModal
                entry={selected()}
                detailUrl={selectedKey() ? detailUrl(selectedKey()!) : null}
                atLabel={t('table.retry_at')}
                actions={readOnly() ? undefined : BULK}
                pending={single.isPending}
                onAction={(cmd) => {
                  const k = selectedKey();
                  // Optimistic: the row is already gone, so the modal closes now;
                  // a failure puts the row back and raises a toast.
                  if (k) {
                    single.mutate({ key: k, cmd });
                    setSelected(null);
                    setSelectedKey(null);
                  }
                }}
                onClose={() => { setSelected(null); setSelectedKey(null); }}
              />
            </div>
          )}
        </Match>
      </Switch>
    </div>
  );
}
