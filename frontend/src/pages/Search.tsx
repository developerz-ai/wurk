import { useQueryClient } from '@tanstack/solid-query';
import { useMutation, useQuery } from '../query';
import { createEffect, createSignal, onSettled, untrack, For, Show } from 'solid-js';
import { useSearchParams } from '@solidjs/router';
import { t } from '../i18n';
import { PageHeader } from '../components/PageHeader';
import { ArgsValue } from '../components/ArgsValue';
import { SkeletonTable } from '../components/Skeleton';
import { relativeTime, truncate, hoverTime, formatArgs } from '../utils';
import { basePath } from '../basePath';
import { getJSON, post } from '../http';
import { notifyError } from '../toast';
import Icon from '../components/Icon';
import { activatable } from '../components/activatable';
import JobDetailModal, { usePrefetchJobDetail } from '../components/JobDetailModal';
import type { ActionDef } from '../components/JobSetActionBar';
import { useMeta } from '../hooks/useMeta';
import { entryKey, type JobSetName } from '../hooks/useJobSetActions';

type HitKind = 'queue' | 'retry' | 'scheduled' | 'dead';

// One row from GET /api/search — the backend ZSCAN/LRANGE substring scan across
// queues + retries + scheduled + dead (Wurk::Web::Search). Sorted-set kinds
// carry `at` (retry/scheduled/dead time) + error metadata; queue hits don't.
interface SearchHit {
  kind: HitKind;
  name: string;
  jid: string;
  klass: string;
  args: unknown;
  queue: string;
  enqueued_at: number | null;
  created_at: number | null;
  score?: number;
  at?: number;
  error_class?: string | null;
  error_message?: string | null;
  retry_count?: number | null;
}

// Where a sorted-set hit lives in the API. A queue hit has no entry endpoint:
// it is addressed by queue and jid, and can only be deleted.
const SET_OF: Record<Exclude<HitKind, 'queue'>, JobSetName> = { retry: 'retries', scheduled: 'scheduled', dead: 'dead' };

const RETRY: ActionDef = { cmd: 'retry', label: t('actions.retry') };
const DELETE: ActionDef = { cmd: 'delete', label: t('actions.delete'), danger: true };
const ACTIONS: Record<HitKind, ActionDef[]> = {
  queue: [DELETE],
  retry: [RETRY, DELETE, { cmd: 'kill', label: t('actions.kill'), danger: true }],
  scheduled: [{ cmd: 'add_to_queue', label: t('actions.add_to_queue') }, DELETE],
  dead: [RETRY, DELETE],
};
const AT_LABEL: Record<HitKind, string> = {
  queue: t('job.at'),
  retry: t('table.retry_at'),
  scheduled: t('table.scheduled_at'),
  dead: t('table.failed_at'),
};

function entryUrl(hit: SearchHit): string | null {
  if (hit.kind === 'queue' || hit.score == null) return null;
  return `${basePath()}/api/${SET_OF[hit.kind]}/${encodeURIComponent(entryKey({ score: hit.score, jid: hit.jid }))}`;
}

// None for a set entry without its score: there is nothing to address it by.
const actionsFor = (hit: SearchHit) => (hit.kind === 'queue' || entryUrl(hit) ? ACTIONS[hit.kind] : undefined);

interface SearchResponse {
  substr: string;
  total: number;
  hits: SearchHit[];
  truncated: boolean;
}

const MIN_CHARS = 2;
const DEBOUNCE_MS = 300;

// One badge tone per source set; queues ride along (Wurk extends Pro's search
// to the live queue LIST) so they get their own tone.
const KIND_BADGE: Record<HitKind, string> = {
  queue: 'badge-accent',
  retry: 'badge-warning',
  scheduled: 'badge-muted',
  dead: 'badge-danger',
};

// The pre-query landing: prompt + real-data sample chips (fetched only while
// this state is on screen — see the gated `sample` query below).
function EmptyState(props: { suggestions: () => string[]; onPick: (v: string) => void }) {
  return (
    <div class="search-empty">
      <div class="search-empty__icon">
        <Icon name="magnifying-glass" />
      </div>
      <p class="search-empty__title">{t('search.emptyTitle')}</p>
      <p class="search-empty__hint">{t('search.emptyHint')}</p>
      <Show when={props.suggestions().length > 0}>
        <div class="search-empty__chips">
          <span class="search-empty__chips-label">{t('search.try')}</span>
          <For each={props.suggestions()}>
            {(s) => (
              <button type="button" class="chip" onClick={() => props.onPick(s)}>
                {s}
              </button>
            )}
          </For>
        </div>
      </Show>
    </div>
  );
}

export default function Search() {
  const [sp, setSp] = useSearchParams();
  const [input, setInput] = createSignal((sp.q as string) ?? '');
  const [term, setTerm] = createSignal(input().trim());

  onSettled(() => {
    document.title = `${t('nav.search')} — Wurk`;
  });

  // Debounce the raw input into the term that drives the query + URL, so a burst
  // of keystrokes issues one request against the final value, not one each.
  createEffect(
    () => input().trim(),
    (next) => {
      const id = setTimeout(() => {
        setTerm(next);
        setSp({ q: next || undefined });
      }, DEBOUNCE_MS);
      return () => clearTimeout(id);
    },
  );

  // Resync the field + results when the URL query changes on its own — back/
  // forward navigation or an external link drops a new ?q= that must drive the
  // page without waiting for the user to type. The debounce above keeps sp.q ===
  // input().trim() for our own writes, so compare (input untracked, so this only
  // reacts to sp.q) and adopt the URL value only when it actually diverges —
  // otherwise we'd clobber mid-typing text with its own trimmed form.
  createEffect(
    () => (sp.q as string) ?? '',
    (q) => {
      if (q !== untrack(() => input().trim())) {
        setInput(q);
        setTerm(q.trim());
      }
    },
  );

  const active = () => term().length >= MIN_CHARS;

  const qc = useQueryClient();
  const meta = useMeta();
  const readOnly = () => meta.data?.read_only ?? false;
  const [selected, setSelected] = createSignal<SearchHit | null>(null);
  const prefetchDetail = usePrefetchJobDetail();
  const warm = (hit: SearchHit) => {
    const url = entryUrl(hit);
    if (url) prefetchDetail(hit, url);
  };
  const act = useMutation(() => ({
    mutationFn: ({ hit, cmd }: { hit: SearchHit; cmd: string }) => {
      const url = entryUrl(hit);
      return url ? post(url, { cmd }) : post(`${basePath()}/api/queues/${encodeURIComponent(hit.queue)}/delete`, { jid: hit.jid });
    },
    onSuccess: () => setSelected(null),
    onError: notifyError,
    // On failure too: a 404 means the job has already moved on.
    onSettled: () => {
      for (const key of ['search', 'retries', 'scheduled', 'dead', 'queue', 'queues', 'stats']) void qc.invalidateQueries({ queryKey: [key] });
    },
  }));

  // Server-side substring scan (budget-bounded). The term is in the query key so
  // each search caches independently and returning to a prior term is instant.
  const results = useQuery<SearchResponse>(() => ({
    queryKey: ['search', term()],
    queryFn: () => getJSON<SearchResponse>(`${basePath()}/api/search?substr=${encodeURIComponent(term())}`),
    enabled: active(),
    staleTime: 10_000,
  }));

  // Empty-state suggestion chips: real job classes sampled from retries/dead so
  // the hint fits any app, not the demo. Gated to the empty state (no active term).
  const sample = useQuery<Array<{ entries?: Array<{ klass?: string }> }>>(() => ({
    queryKey: ['search-suggest'],
    queryFn: () =>
      Promise.all(
        [`${basePath()}/api/retries?page=0&count=10`, `${basePath()}/api/dead?page=0&count=10`].map((u) =>
          getJSON<{ entries?: Array<{ klass?: string }> }>(u),
        ),
      ),
    enabled: !active(),
    staleTime: 30_000,
  }));
  const suggestions = () =>
    Array.from(
      new Set(
        (sample.data ?? []).flatMap((s) => (s.entries ?? []).map((e) => e.klass)).filter(Boolean) as string[],
      ),
    ).slice(0, 5);

  // Sorted-set hits carry `at`; queue hits fall back to enqueue time. NaN when
  // neither is present — relativeTime renders that as a dash, hoverTime as an
  // empty title.
  const whenOf = (h: SearchHit) => (typeof h.at === 'number' ? h.at : (h.enqueued_at ?? NaN));
  const count = () => results.data?.hits.length ?? 0;

  return (
    <div>
      <PageHeader icon="magnifying-glass" title={t('nav.search')} summary={t('summaries.search')} />

      <form
        onSubmit={(e) => {
          e.preventDefault();
          setTerm(input().trim());
        }}
        style={{ display: 'flex', gap: '0.75rem', 'margin-bottom': '2rem' }}
      >
        <input
          class="input"
          type="search"
          aria-label={t('search.placeholder')}
          placeholder={t('search.placeholder')}
          value={input()}
          onInput={(e) => setInput(e.currentTarget.value)}
          style={{ flex: 1, 'max-width': '480px' }}
        />
        <button type="submit" class="btn btn-accent">
          {t('actions.search')}
        </button>
      </form>

      <Show when={active()} fallback={<EmptyState suggestions={suggestions} onPick={setInput} />}>
        <Show when={!results.isLoading} fallback={<SkeletonTable rows={8} cols={6} />}>
          <Show
            when={!results.isError && results.data}
            fallback={<div class="empty-state" style={{ color: 'var(--danger)' }}>{t('common.error')}</div>}
          >
            {(data) => (
              <>
                <Show when={data().truncated}>
                  <div class="search-truncated" role="status">
                    <Icon name="triangle-exclamation" />
                    <span>{t('search.truncated')}</span>
                  </div>
                </Show>

                <div class="search-count">
                  {count() === 1
                    ? t('search.result', { n: count(), term: term() })
                    : t('search.results', { n: count(), term: term() })}
                </div>

                <Show when={count() > 0} fallback={<div class="empty-state">{t('common.empty')}</div>}>
                  <div class="table-wrapper">
                    <table>
                      <thead>
                        <tr>
                          <th>{t('search.source')}</th>
                          <th>{t('table.jid')}</th>
                          <th>{t('table.class')}</th>
                          <th>{t('table.args')}</th>
                          <th>{t('table.error')}</th>
                          <th>{t('search.when')}</th>
                        </tr>
                      </thead>
                      <tbody>
                        <For each={data().hits}>
                          {(hit) => (
                            <tr class="row-clickable" {...activatable(() => setSelected(hit))} onPointerEnter={() => warm(hit)} onFocus={() => warm(hit)}>
                              <td>
                                <span class={`badge ${KIND_BADGE[hit.kind]}`}>{t(`search.kind.${hit.kind}`)}</span>
                              </td>
                              <td
                                title={hit.jid}
                                style={{ 'font-family': 'monospace', 'font-size': '12px', color: 'var(--text-muted)' }}
                              >
                                {truncate(hit.jid, 12)}
                              </td>
                              <td style={{ 'font-weight': 500 }}>{hit.klass}</td>
                              <td>
                                <ArgsValue str={formatArgs(hit.args)} max={40} />
                              </td>
                              <td style={{ color: 'var(--danger)' }}>
                                <Show
                                  when={hit.error_class}
                                  fallback={<span style={{ color: 'var(--text-muted)' }}>—</span>}
                                >
                                  <span title={hit.error_message ?? ''}>{truncate(hit.error_class, 28)}</span>
                                </Show>
                              </td>
                              <td title={hoverTime(whenOf(hit))}>{relativeTime(whenOf(hit))}</td>
                            </tr>
                          )}
                        </For>
                      </tbody>
                    </table>
                  </div>
                </Show>
                <JobDetailModal
                  entry={selected()}
                  detailUrl={selected() ? entryUrl(selected()!) : null}
                  atLabel={selected() ? AT_LABEL[selected()!.kind] : undefined}
                  actions={selected() && !readOnly() ? actionsFor(selected()!) : undefined}
                  pending={act.isPending}
                  onAction={(cmd) => act.mutate({ hit: selected()!, cmd })}
                  onClose={() => setSelected(null)}
                />
              </>
            )}
          </Show>
        </Show>
      </Show>
    </div>
  );
}
