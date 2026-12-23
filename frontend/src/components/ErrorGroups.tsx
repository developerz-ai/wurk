import { createMemo, createSignal, For, onSettled, Show } from 'solid-js';
import { t } from '../i18n';
import { formatMinutes, formatNumber, hoverTime, relativeTime } from '../utils';
import { useErrorGroups, type ErrorGroup } from '../hooks/useErrorGroups';
import type { JobSetName } from '../hooks/useJobSetActions';
import type { ActionDef } from './JobSetActionBar';
import { activatable } from './activatable';
import { ActionsTh } from './ActionsTh';
import { ErrorCell } from './ErrorCell';
import { SkeletonTable } from './Skeleton';
import { SpreadSelect } from './SpreadSelect';
import Icon from './Icon';

// Past this the table is noise: the rest is a long tail of one-off messages.
const MAX_ROWS = 100;

interface ErrorGroupsProps {
  set: JobSetName;
  /** Per-group actions; none in read-only mode. */
  actions: ActionDef[];
  pending: boolean;
  /** Entries a running group action has covered so far. */
  progress: number | null;
  /** Set where a group's retries can be spread over time. */
  spreadable?: boolean;
  onAction: (cmd: string, group: string, minutes: number, onDone: () => void) => void;
  onShow: (group: string) => void;
}

// A retry or dead set as one row per error, most frequent first: what is
// failing, since when, in which jobs, and an action on all of it at once.
export function ErrorGroups(props: ErrorGroupsProps) {
  const { state, loading, failed, reload, more } = useErrorGroups(props.set);
  const [minutes, setMinutes] = createSignal(0);
  onSettled(reload);

  // More entries may belong to a group than the walk has reached.
  const partial = () => state()?.next != null;
  const count = (n: number) => `${formatNumber(n)}${partial() ? '+' : ''}`;
  const shown = createMemo(() => (state()?.groups ?? []).slice(0, MAX_ROWS));
  const byId = createMemo(() => new Map(shown().map((g) => [g.id, g])));
  const hidden = () => (state()?.folded ?? 0) + (state()?.groups ?? []).slice(MAX_ROWS).reduce((sum, g) => sum + g.count, 0);
  // Keyed by id, so rows keep their buttons (and focus) while counts grow.
  const latest = (read: () => ErrorGroup | undefined) => createMemo<ErrorGroup>((prev) => (read() ?? prev) as ErrorGroup);

  const act = (a: ActionDef, g: ErrorGroup) => {
    const scope = t('actions.scope_group', { n: count(g.count) });
    const spread = a.cmd === 'retry' ? minutes() : 0;
    const question =
      spread > 0
        ? t('actions.confirm_spread', { scope, time: formatMinutes(spread) })
        : t('actions.confirm', { action: a.label, scope });
    if (window.confirm(question)) props.onAction(a.cmd, g.id, spread, reload);
  };

  return (
    <div>
      <Show when={props.actions.length > 0 && (props.spreadable || props.progress !== null)}>
        <div class="action-bar">
          <span class="action-bar-count" role="status">
            {props.progress !== null ? t('actions.sweeping', { n: formatNumber(props.progress) }) : ''}
          </span>
          <Show when={props.spreadable}>
            <SpreadSelect value={minutes()} onChange={setMinutes} disabled={props.pending} />
          </Show>
        </div>
      </Show>

      <Show when={partial() && !loading()}>
        <div class="health-notice health-notice--warning scan-notice" role="status">
          <Icon name="circle-info" />
          <span>{t('groups.partial', { n: formatNumber(state()!.scanned), total: formatNumber(state()!.total) })}</span>
          <span class="scan-notice__actions">
            <button type="button" class="btn btn-sm" onClick={more}>{t('groups.continue')}</button>
          </span>
        </div>
      </Show>
      <Show when={failed()}>
        <div class="empty-state" style={{ color: 'var(--danger)' }}>{t('common.error')}</div>
      </Show>

      <Show when={state()} fallback={<Show when={!failed()}><SkeletonTable rows={6} cols={5} /></Show>}>
        <Show when={shown().length > 0} fallback={<Show when={!loading()}><div class="empty-state">{t('common.empty')}</div></Show>}>
          <div class="table-wrapper" aria-busy={loading() ? 'true' : 'false'}>
            <table>
              <thead>
                <tr>
                  <th>{t('table.error')}</th>
                  <th>{t('groups.jobs')}</th>
                  <th>{t('groups.last_seen')}</th>
                  <th>{t('groups.job_classes')}</th>
                  <ActionsTh />
                </tr>
              </thead>
              <tbody>
                <For each={shown().map((g) => g.id)}>
                  {(id) => {
                    const g = latest(() => byId().get(id));
                    return (
                      <tr class="row-clickable" title={t('groups.show_jobs')} {...activatable(() => props.onShow(id))}>
                        <ErrorCell errorClass={g().error_class} message={g().message} />
                        <td class="cell-count">{count(g().count)}</td>
                        <td>
                          <span title={g().last_at === null ? undefined : hoverTime(g().last_at!)}>{relativeTime(g().last_at ?? NaN)}</span>
                          <span class="cell-sub" title={g().first_at === null ? undefined : hoverTime(g().first_at!)}>
                            {t('groups.first_seen')}: {relativeTime(g().first_at ?? NaN)}
                          </span>
                        </td>
                        <td class="cell-job" title={g().classes.map((c) => `${c.klass}: ${formatNumber(c.count)}`).join('\n')}>
                          {g().classes[0]?.klass ?? '—'}
                          <Show when={g().classes.length > 1}>{` +${g().classes.length - 1}`}</Show>
                        </td>
                        <td class="row-action" onClick={(e) => e.stopPropagation()}>
                          <div class="cell-actions">
                            <For each={props.actions}>
                              {(a) => (
                                <button
                                  type="button"
                                  class={`btn btn-sm${a.danger ? ' btn-danger' : ''}`}
                                  disabled={props.pending}
                                  onClick={() => act(a, g())}
                                >
                                  {a.label}
                                </button>
                              )}
                            </For>
                          </div>
                        </td>
                      </tr>
                    );
                  }}
                </For>
              </tbody>
            </table>
          </div>
          <Show when={hidden() > 0}>
            <p class="groups-folded">{t('groups.folded', { n: formatNumber(hidden()) })}</p>
          </Show>
        </Show>
      </Show>
    </div>
  );
}
