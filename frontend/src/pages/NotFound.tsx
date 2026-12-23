import { onSettled } from 'solid-js';
import { PageHeader } from '../components/PageHeader';
import { t } from '../i18n';
import { appHref } from '../basePath';

// Catch-all route: an unknown dashboard path (a stale bookmark, a Sidekiq URL
// with no Wurk equivalent) gets a way home instead of a blank main pane.
export default function NotFound() {
  onSettled(() => {
    document.title = `${t('notfound.title')} — Wurk`;
  });

  return (
    <div>
      <PageHeader icon="compass" title={t('notfound.title')} summary={t('notfound.hint')} />
      <div class="empty-state">
        <a href={appHref('/')} class="btn btn-accent">
          {t('notfound.home')}
        </a>
      </div>
    </div>
  );
}
