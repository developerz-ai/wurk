import { createSignal, onSettled, For, Show, Switch, Match } from 'solid-js';
import { Pagination } from '../components/Pagination';
import { activatable } from '../components/activatable';
import { ArgsValue } from '../components/ArgsValue';
import { SortableTh } from '../components/SortableTh';
import { useSort, type Accessors } from '../hooks/useSort';
import { useParams } from '@solidjs/router';
import { t } from '../i18n';
import { basePath } from '../basePath';
import { PageHeader } from '../components/PageHeader';
import { formatArgs, formatNumber, hoverTime, relativeTime, truncate } from '../utils';
import JobDetailModal, { type JobEntry } from '../components/JobDetailModal';
import JobSetActionBar, { type ActionDef } from '../components/JobSetActionBar';
import { useMeta } from '../hooks/useMeta';
import { useSelection } from '../hooks/useSelection';
import { useJobSetActions, entryKey } from '../hooks/useJobSetActions';
import { useJobSetList, jidFromKey, JOB_SET_PAGE_SIZE } from '../hooks/useJobSetList';
import { SkeletonTable } from '../components/Skeleton';
import { FilterBox } from '../components/FilterBox';
import { ScanNotice } from '../components/ScanNotice';
import { RefreshError } from '../components/RefreshError';

interface ScheduledEntry {
  jid: string;
  klass: string;
  args: unknown;
  score: number;
  at: number;
  queue?: string;
  enqueued_at?: number | null;
}

const SORT: Accessors<ScheduledEntry> = {
  jid: (e) => e.jid,
  klass: (e) => e.klass,
  args: (e) => formatArgs(e.args),
  at: (e) => e.at,
};

const ACTIONS: ActionDef[] = [
  { cmd: 'add_to_queue', label: t('actions.add_to_queue') },
  { cmd: 'delete', label: t('actions.delete'), danger: true },
];

export default function Scheduled() {
  const params = useParams();
  const list = useJobSetList<ScheduledEntry>('scheduled', jidFromKey(params.key));
  const query = list.query;
  const [selected, setSelected] = createSignal<JobEntry | null>(null);
  const [selectedKey, setSelectedKey] = createSignal<string | null>(null);
  const meta = useMeta();
  const readOnly = () => meta.data?.read_only ?? false;
  const sel = useSelection();
  const { single, bulk, all, sweep, swept, runAll } = useJobSetActions('scheduled');
  const pending = () => single.isPending || bulk.isPending || all.isPending || sweep.isPending;

  onSettled(() => {
    document.title = `${t('nav.scheduled')} — Wurk`;
  });

  const { sorted, sort, toggle } = useSort(() => query.data?.entries ?? [], SORT);
  const pageKeys = () => sorted().map(entryKey);
  const allChecked = () => pageKeys().length > 0 && pageKeys().every((k) => sel.selected().has(k));
  // A selected row can leave the screen — another page, a new filter, a retry
  // that fired meanwhile. Bulk actions reach only the ones still shown.
  const chosen = () => pageKeys().filter((k) => sel.selected().has(k));

  return (
    <div>
      <PageHeader icon="clock" title={t('nav.scheduled')} summary={t('summaries.scheduled')}>
        <Show when={query.data}>{(data) => <span class="badge badge-accent">{formatNumber(data().total)}</span>}</Show>
        <Show when={list.filtered() && list.matching() !== undefined}>
          <span class="badge">{t('common.matching', { n: list.matching()! })}</span>
        </Show>
      </PageHeader>

      <FilterBox value={list.filter()} onChange={list.onFilterChange} placeholder={t('common.filter_placeholder')} />

      <RefreshError when={query.isError && !!query.data} />

      <Switch>
        <Match when={query.isPending}>
          <SkeletonTable rows={8} cols={5} />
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
                      bulk={ACTIONS}
                      all={ACTIONS}
                      selectedCount={chosen().length}
                      total={data().total}
                      filtered={list.filtered()}
                      matching={list.matching()}
                      pending={pending() || list.stale()}
                      onBulk={(cmd) => { bulk.mutate({ keys: chosen(), cmd }); sel.clear(); }}
                      progress={swept()}
                      onAll={(cmd) => runAll(cmd, { substr: list.filter(), group: list.group() }, 0, sel.clear)}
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
                            <SortableTh label={t('table.jid')} sortKey="jid" sort={sort()} onSort={toggle} />
                            <SortableTh label={t('table.class')} sortKey="klass" sort={sort()} onSort={toggle} />
                            <SortableTh label={t('table.args')} sortKey="args" sort={sort()} onSort={toggle} />
                            <SortableTh label={t('table.scheduled_at')} sortKey="at" sort={sort()} onSort={toggle} />
                          </tr>
                        </thead>
                        <tbody>
                          <For each={sorted()}>
                            {(entry) => {
                              const argsStr = formatArgs(entry.args);
                              const key = entryKey(entry);
                              return (
                                <tr class="row-clickable" {...activatable(() => { setSelected(entry); setSelectedKey(key); })}>
                                  <Show when={!readOnly()}>
                                    <td class="row-action" onClick={(e) => e.stopPropagation()}>
                                      <input type="checkbox" checked={sel.selected().has(key)} onChange={() => sel.toggle(key)} aria-label={t('table.select_row')} />
                                    </td>
                                  </Show>
                                  <td
                                    title={entry.jid}
                                    style={{ 'font-family': 'monospace', 'font-size': '12px', color: 'var(--text-muted)' }}
                                  >
                                    {truncate(entry.jid, 12)}
                                  </td>
                                  <td style={{ 'font-weight': 500 }}>{entry.klass}</td>
                                  <td><ArgsValue str={argsStr} max={60} /></td>
                                  <td title={hoverTime(entry.at)}>
                                    {relativeTime(entry.at)}
                                  </td>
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
                detailUrl={selectedKey() ? `${basePath()}/api/scheduled/${encodeURIComponent(selectedKey()!)}` : null}
                atLabel={t('table.scheduled_at')}
                actions={readOnly() ? undefined : ACTIONS}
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
