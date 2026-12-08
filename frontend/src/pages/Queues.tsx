import { useQueryClient } from '@tanstack/solid-query';
import { useQuery, useMutation } from '../query';
import { queuesQuery } from '../routeQueries';
import { optimistic, statsPatch, type OptimisticContext, type Patch } from '../optimistic';
import { createSignal, onSettled, For, Show, Switch, Match } from 'solid-js';
import { useNavigate, useParams, useSearchParams } from '@solidjs/router';
import { Pagination, maxPageOf } from '../components/Pagination';
import { useServedPage } from '../hooks/useServedPage';
import { ArgsValue } from '../components/ArgsValue';
import { activatable } from '../components/activatable';
import { SortableTh } from '../components/SortableTh';
import { useSort, type Accessors } from '../hooks/useSort';
import { usePageParam } from '../hooks/usePageParam';
import { useResetPageOnEmpty } from '../hooks/useResetPageOnEmpty';
import { RefreshError } from '../components/RefreshError';
import { t } from '../i18n';
import { PageHeader } from '../components/PageHeader';
import { formatArgs, formatDuration, formatNumber, relativeTime, truncate } from '../utils';
import JobDetailModal, { type JobEntry } from '../components/JobDetailModal';
import Modal from '../components/Modal';
import { Tooltip } from '../components/Tooltip';
import { useMeta } from '../hooks/useMeta';
import { SkeletonTable } from '../components/Skeleton';
import { basePath } from '../basePath';
import { getJSON, post } from '../http';
import { notifyError } from '../toast';
import Icon from '../components/Icon';
import { ariaBool } from '../aria';

interface QueueSummary {
  name: string;
  size: number;
  latency: number;
  paused: boolean;
  consumers?: number;
}

interface QueueJob {
  jid: string;
  class: string;
  args: unknown;
  created_at: number;
  enqueued_at: number;
  score: number;
}

interface QueueDetail {
  name: string;
  size: number;
  latency: number;
  paused: boolean;
  page: number;
  max_page?: number;
  count: number;
  jobs: QueueJob[];
}

const PAGE_SIZE = 25;

const JOB_SORT: Accessors<QueueJob> = {
  jid: (j) => j.jid,
  class: (j) => j.class,
  args: (j) => formatArgs(j.args),
  enqueued: (j) => j.enqueued_at,
};

// The queue list's size for `name`, moved by `f`. One-shot: a size cannot
// tell whether the server already applied the action (optimistic.ts).
function queueSize(name: string, f: (n: number) => number): Patch {
  return {
    queryKey: ['queues'],
    oneShot: true,
    update: (old: QueueSummary[]) => old.map((q) => (q.name === name ? { ...q, size: Math.max(0, f(q.size)) } : q)),
  };
}

function QueueJobs(props: { name: string }) {
  const [page, setPage] = usePageParam();
  const [selected, setSelected] = createSignal<JobEntry | null>(null);
  const meta = useMeta();
  const readOnly = () => meta.data?.read_only ?? false;
  const qc = useQueryClient();
  // Sidekiq Web's `?direction=asc` (free §25.4): oldest first, so the job the
  // next fetch takes is on top. Lives in the URL like `?page=`.
  const [search, setSearch] = useSearchParams<{ direction?: string }>();
  const asc = () => search.direction === 'asc';
  const toggleDirection = () => setSearch({ direction: asc() ? undefined : 'asc', page: undefined });

  const query = useQuery<QueueDetail>(() => ({
    queryKey: ['queue', props.name, page(), asc()],
    queryFn: () =>
      getJSON<QueueDetail>(
        `${basePath()}/api/queues/${encodeURIComponent(props.name)}?page=${page() - 1}&count=${PAGE_SIZE}${asc() ? '&direction=asc' : ''}`,
      ),
  }));

  useServedPage(page, setPage, () => query.data);

  // Delete one job from the queue by jid (server LREMs the exact payload).
  const deleteJob = useMutation(() => {
    const o = optimistic(
      qc,
      (jid: string) => [
        {
          queryKey: ['queue', props.name],
          update: (old: QueueDetail) => {
            const jobs = old.jobs.filter((j) => j.jid !== jid);
            return { ...old, jobs, size: Math.max(0, old.size - (old.jobs.length - jobs.length)) };
          },
        },
        queueSize(props.name, (n) => n - 1),
        statsPatch({ enqueued: -1 }),
      ],
      [['queue', props.name], ['queues'], ['stats']],
    );
    return {
      mutationFn: (jid: string) => post(`${basePath()}/api/queues/${encodeURIComponent(props.name)}/delete`, { jid }),
      onMutate: o.onMutate,
      onError: (err: unknown, _jid: string, ctx: OptimisticContext | undefined) => {
        o.rollback(ctx);
        notifyError(err);
      },
      onSettled: o.onSettled,
    };
  });

  useResetPageOnEmpty(page, setPage, () => !query.isPending && !!query.data, () => (query.data?.jobs.length ?? 0) === 0);

  const { sorted, sort, toggle } = useSort(() => query.data?.jobs ?? [], JOB_SORT);

  return (
    <Switch>
      <Match when={query.isPending}>
        <SkeletonTable rows={6} cols={5} />
      </Match>
      {/* Gate on the payload, not isError: a failed background poll flips isError
          while the last good payload is still cached. RefreshError says so inline. */}
      <Match when={!query.data}>
        <div class="empty-state" style={{ color: 'var(--danger)' }}>{t('common.error')}</div>
      </Match>
      <Match when={query.data}>
        {(data) => (
          <div class="qjobs">
            <RefreshError when={query.isError} />
            <div style={{ display: 'flex', 'align-items': 'center', gap: '0.75rem', 'margin-bottom': '1rem' }}>
              <span style={{ color: 'var(--text-muted)', 'font-size': '13px' }}>
                {t('queues.job_count', { n: formatNumber(data().size) })} ·{' '}
                <span title={`${data().latency.toFixed(3)}s`}>{t('queues.latency_label')} {formatDuration(data().latency)}</span>
              </span>
              <Show when={data().paused}>
                <span class="badge badge-warning">{t('dashboard.paused')}</span>
              </Show>
              <button
                type="button"
                class="btn btn-sm btn-ghost"
                style={{ 'margin-inline-start': 'auto' }}
                aria-pressed={ariaBool(asc())}
                onClick={toggleDirection}
              >
                <Icon name={asc() ? 'arrow-up-short-wide' : 'arrow-down-wide-short'} />{' '}
                {asc() ? t('queues.oldest_first') : t('queues.newest_first')}
              </button>
            </div>

            <Show when={sorted().length > 0} fallback={<div class="empty-state">{t('common.empty')}</div>}>
              <>
                <div class="table-wrapper">
                  <table>
                    <thead>
                      <tr>
                        <SortableTh label={t('table.jid')} sortKey="jid" sort={sort()} onSort={toggle} />
                        <SortableTh label={t('table.class')} sortKey="class" sort={sort()} onSort={toggle} />
                        <SortableTh label={t('table.args')} sortKey="args" sort={sort()} onSort={toggle} />
                        <SortableTh label={t('table.enqueued_at')} sortKey="enqueued" sort={sort()} onSort={toggle} />
                        <Show when={!readOnly()}>
                          <th class="row-action" />
                        </Show>
                      </tr>
                    </thead>
                    <tbody>
                      <For each={sorted()}>
                        {(job) => {
                          const argsStr = formatArgs(job.args);
                          return (
                            <tr
                              class="row-clickable"
                              {...activatable(() => setSelected({ jid: job.jid, klass: job.class, args: job.args, queue: props.name, enqueued_at: job.enqueued_at }))}
                            >
                              <td title={job.jid} style={{ 'font-family': 'monospace', 'font-size': '12px', color: 'var(--text-muted)' }}>
                                {truncate(job.jid, 12)}
                              </td>
                              <td style={{ 'font-weight': 500 }}>{job.class}</td>
                              <td><ArgsValue str={argsStr} max={60} /></td>
                              <td>{relativeTime(job.enqueued_at)}</td>
                              <Show when={!readOnly()}>
                                <td class="row-action" onClick={(e) => e.stopPropagation()}>
                                  <button
                                    class="btn btn-sm btn-danger"
                                    disabled={deleteJob.isPending}
                                    onClick={() => {
                                      if (window.confirm(t('actions.confirm', { action: t('actions.delete'), scope: t('actions.scope_this_job') }))) {
                                        deleteJob.mutate(job.jid);
                                      }
                                    }}
                                  >
                                    {t('actions.delete')}
                                  </button>
                                </td>
                              </Show>
                            </tr>
                          );
                        }}
                      </For>
                    </tbody>
                  </table>
                </div>
                <Pagination page={page()} total={data().size} count={PAGE_SIZE} maxPage={maxPageOf(data())} onChange={setPage} />
              </>
            </Show>
            <JobDetailModal entry={selected()} onClose={() => setSelected(null)} />
          </div>
        )}
      </Match>
    </Switch>
  );
}

const QUEUE_SORT: Accessors<QueueSummary> = {
  name: (q) => q.name,
  size: (q) => q.size,
  latency: (q) => q.latency,
  status: (q) => (q.paused ? 'paused' : 'active'),
};

export default function Queues() {
  // `/queues/:name` (Sidekiq's queue page) deep-links straight into that
  // queue's job list; closing it drops back to the plain /queues URL.
  const params = useParams();
  const navigate = useNavigate();
  const [selectedQueue, setSelectedQueue] = createSignal<string | null>(params.name ?? null);
  const closeQueue = () => {
    setSelectedQueue(null);
    if (params.name) navigate('/queues', { replace: true });
  };
  const meta = useMeta();
  const readOnly = () => meta.data?.read_only ?? false;
  const qc = useQueryClient();

  onSettled(() => {
    document.title = `${t('nav.queues')} — Wurk`;
  });

  const query = useQuery<QueueSummary[]>(() => ({
    ...(queuesQuery() as { queryKey: unknown[]; queryFn: () => Promise<QueueSummary[]> }),
    refetchInterval: 5000,
  }));

  const clearQueue = useMutation(() => {
    const o = optimistic(
      qc,
      (name: string) => {
        const size = query.data?.find((q) => q.name === name)?.size ?? 0;
        return [
          { queryKey: ['queue', name], update: (old: QueueDetail) => ({ ...old, jobs: [], size: 0 }) },
          queueSize(name, () => 0),
          statsPatch({ enqueued: -size }),
        ];
      },
      [['queues'], ['queue'], ['stats']],
    );
    return {
      mutationFn: (name: string) => post(`${basePath()}/api/queues/${encodeURIComponent(name)}/clear`),
      onMutate: o.onMutate,
      onError: (err: unknown, _name: string, ctx: OptimisticContext | undefined) => {
        o.rollback(ctx);
        notifyError(err);
      },
      onSettled: o.onSettled,
    };
  });

  // Toggle the queue's membership of the `paused` SET; fetchers stop pulling
  // from a paused queue. POST skips CSRF (ApiController#skip_forgery_protection).
  // /api/stats carries per-queue paused flags the Dashboard renders, so the
  // toggle patches and refreshes it too.
  const pauseQueue = useMutation(() => {
    const o = optimistic(
      qc,
      ({ name, paused }: { name: string; paused: boolean }) => [
        { queryKey: ['queues'], update: (old: QueueSummary[]) => old.map((q) => (q.name === name ? { ...q, paused: !paused } : q)) },
        { queryKey: ['queue', name], update: (old: QueueDetail) => ({ ...old, paused: !paused }) },
        {
          queryKey: ['stats'],
          update: (old: { queues?: QueueSummary[] }) =>
            Array.isArray(old.queues) ? { ...old, queues: old.queues.map((q) => (q.name === name ? { ...q, paused: !paused } : q)) } : old,
        },
      ],
      [['queues'], ['queue'], ['stats']],
    );
    return {
      mutationFn: ({ name, paused }: { name: string; paused: boolean }) =>
        post(`${basePath()}/api/queues/${encodeURIComponent(name)}/${paused ? 'unpause' : 'pause'}`),
      onMutate: o.onMutate,
      onError: (err: unknown, _v: { name: string; paused: boolean }, ctx: OptimisticContext | undefined) => {
        o.rollback(ctx);
        notifyError(err);
      },
      onSettled: o.onSettled,
    };
  });

  const { sorted, sort, toggle } = useSort(() => query.data ?? [], QUEUE_SORT);

  return (
    <Switch>
      <Match when={query.isPending}>
        <div>
          <PageHeader icon="layer-group" title={t('nav.queues')} summary={t('summaries.queues')} />
          <SkeletonTable rows={8} cols={5} />
        </div>
      </Match>
      {/* Gate on the payload, not isError: a failed background poll flips isError
          while the last good payload is still cached. RefreshError says so inline. */}
      <Match when={!query.data}>
        <div class="empty-state" style={{ color: 'var(--danger)' }}>{t('common.error')}</div>
      </Match>
      <Match when={query.data}>
        {(_data) => (
          <div>
            <PageHeader icon="layer-group" title={t('nav.queues')} summary={t('summaries.queues')} />
            <RefreshError when={query.isError} />

            <Show when={sorted().length > 0} fallback={<div class="empty-state">{t('common.empty')}</div>}>
              <div class="table-wrapper">
                <table>
                  <thead>
                    <tr>
                      <SortableTh label={t('table.name')} sortKey="name" sort={sort()} onSort={toggle} />
                      <SortableTh label={t('table.size')} sortKey="size" sort={sort()} onSort={toggle} />
                      <SortableTh label={t('table.latency')} sortKey="latency" sort={sort()} onSort={toggle} />
                      <SortableTh label={t('table.status')} sortKey="status" sort={sort()} onSort={toggle} />
                      <Show when={!readOnly()}>
                        <th class="row-action" />
                      </Show>
                    </tr>
                  </thead>
                  <tbody>
                    <For each={sorted()}>
                      {(q) => (
                        <tr class="row-clickable" {...activatable(() => setSelectedQueue(q.name))}>
                          <td style={{ 'font-weight': 500 }}>{q.name}</td>
                          <td>{formatNumber(q.size)}</td>
                          <td title={`${q.latency.toFixed(3)}s`}>{formatDuration(q.latency)}</td>
                          <td>
                            <Show when={q.paused} fallback={<span class="badge badge-success">{t('dashboard.active')}</span>}>
                              <span class="badge badge-warning">{t('dashboard.paused')}</span>
                            </Show>
                            <Show when={q.consumers === 0 && q.size > 0}>
                              <span class="badge badge-error ml-1" title={t('queues.no_consumer_hint')}>
                                {t('queues.no_consumer')}
                              </span>
                            </Show>
                          </td>
                          <Show when={!readOnly()}>
                            <td class="row-action" onClick={(e) => e.stopPropagation()}>
                              <div style={{ display: 'flex', gap: '0.4rem', 'justify-content': 'flex-end' }}>
                                <Tooltip tip={q.paused ? t('actions.unpause_hint') : t('actions.pause_hint')}>
                                  <button
                                    class="btn btn-sm"
                                    disabled={pauseQueue.isPending}
                                    onClick={() => pauseQueue.mutate({ name: q.name, paused: q.paused })}
                                  >
                                    {q.paused ? t('actions.unpause') : t('actions.pause')}
                                  </button>
                                </Tooltip>
                                <button
                                  class="btn btn-sm btn-danger"
                                  disabled={clearQueue.isPending}
                                  onClick={() => {
                                    if (window.confirm(t('actions.confirm_clear_queue', { name: q.name }))) clearQueue.mutate(q.name);
                                  }}
                                >
                                  {t('actions.clear')}
                                </button>
                              </div>
                            </td>
                          </Show>
                        </tr>
                      )}
                    </For>
                  </tbody>
                </table>
              </div>
            </Show>

            <Modal
              open={selectedQueue() !== null}
              onClose={closeQueue}
              title={selectedQueue() ?? ''}
              width={780}
            >
              <Show when={selectedQueue()}>{(name) => <QueueJobs name={name()} />}</Show>
            </Modal>
          </div>
        )}
      </Match>
    </Switch>
  );
}
