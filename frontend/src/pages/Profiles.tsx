import { useQuery } from '../query';
import { onSettled, For, Switch, Match, Show } from 'solid-js';
import { SkeletonTable } from '../components/Skeleton';
import { RefreshError } from '../components/RefreshError';
import { t } from '../i18n';
import { ActionsTh } from '../components/ActionsTh';
import { absoluteTime, formatNumber, hoverTime } from '../utils';
import { timeZone } from '../tz';
import { basePath } from '../basePath';
import { getJSON } from '../http';
import Icon from '../components/Icon';

// One row from GET <mount>/api/profiles (Wurk::Api::Serializers.profile_record).
interface Profile {
  key: string;
  jid: string;
  token: string;
  type: string;
  size: number;
  // Float seconds, as Sidekiq's ProfileRecord#elapsed.
  elapsed: number;
  started_at: number | null;
}

function fmtBytes(n: number): string {
  if (n < 1024) return `${n} B`;
  if (n < 1024 * 1024) return `${(n / 1024).toFixed(1)} KB`;
  return `${(n / (1024 * 1024)).toFixed(1)} MB`;
}

export default function Profiles() {
  onSettled(() => {
    document.title = `${t('nav.profiles')} — Wurk`;
  });

  const q = useQuery<Profile[]>(() => ({
    queryKey: ['profiles'],
    queryFn: () => getJSON<Profile[]>(`${basePath()}/api/profiles`),
    refetchInterval: 5000,
  }));

  return (
    <Switch>
      <Match when={q.isPending}>
        <div class="obs"><SkeletonTable rows={8} cols={6} /></div>
      </Match>
      {/* Only gate on shape, not isError — with refetchInterval polling, a transient
          background refetch failure flips isError true while the last good payload
          is still cached. Showing the error state then would blank the page on
          every blip; falling through keeps stale data visible, under RefreshError. */}
      <Match when={!Array.isArray(q.data)}>
        <div class="obs"><div class="empty-state" style={{ color: 'var(--danger)' }}>{t('common.error')}</div></div>
      </Match>
      <Match when={Array.isArray(q.data) && q.data}>
        {(data) => (
          <div class="obs">
            <div class="obs-pagehead">
              <div>
                <h1>{t('nav.profiles')}</h1>
                <p class="obs-panel__sub">{t('summaries.profiles')}</p>
              </div>
              <span class="obs-chip obs-chip--active">{formatNumber(data().length)}</span>
            </div>
            <RefreshError when={q.isError} />

            <Show
              when={data().length > 0}
              fallback={<div class="obs-card obs-empty">{t('common.empty')}</div>}
            >
              <div class="obs-card obs-table">
                <div class="obs-tablescroll">
                  <table>
                    <thead>
                      <tr>
                        <th>{t('table.type')}</th>
                        <th>{t('table.jid')}</th>
                        <th>{t('busy.started')}</th>
                        <th>{t('table.elapsed')}</th>
                        <th>{t('table.size')}</th>
                        <ActionsTh />
                      </tr>
                    </thead>
                    <tbody>
                      <For each={data()}>
                        {(p) => (
                          <tr>
                            <td style={{ 'font-weight': 500, color: 'var(--obs-text)' }}>{p.type}</td>
                            <td><span class="obs-mono-cell">{p.jid}</span></td>
                            <td>
                              <Show when={p.started_at} fallback="—">
                                {(startedAt) => <span title={hoverTime(startedAt(), timeZone)}>{absoluteTime(startedAt(), timeZone)}</span>}
                              </Show>
                            </td>
                            <td>{formatNumber(Math.round(p.elapsed * 1000))} {t('common.ms')}</td>
                            <td>{fmtBytes(p.size)}</td>
                            <td style={{ 'text-align': 'end' }}>
                              {/* A form POST, not a link: uploading job data to the public
                                  Firefox profiler is a side effect, so the server takes it only
                                  as a same-origin POST, then 302s out to profiler.firefox.com.
                                  `noopener` only: `noreferrer` would send `Origin: null`, which a
                                  plain-HTTP dashboard's guard refuses. */}
                              <form
                                method="post"
                                action={`${basePath()}/profiles/${encodeURIComponent(p.key)}`}
                                target="_blank"
                                rel="noopener"
                                style={{ display: 'inline' }}
                              >
                                <button type="submit" class="obs-btn obs-btn--ghost obs-btn--sm">
                                  <Icon name="up-right-from-square" /> {t('extension.open')}
                                </button>
                              </form>
                            </td>
                          </tr>
                        )}
                      </For>
                    </tbody>
                  </table>
                </div>
              </div>
            </Show>
          </div>
        )}
      </Match>
    </Switch>
  );
}
