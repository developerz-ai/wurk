import { ariaBool } from '../aria';
import { t } from '../i18n';

// Retries and Dead read as a list of jobs or as one row per error.
export function ViewSwitch(props: { byError: boolean; onChange: (byError: boolean) => void }) {
  return (
    <div class="obs-seg" role="group" aria-label={t('groups.view')}>
      <button type="button" aria-pressed={ariaBool(!props.byError)} class={props.byError ? '' : 'is-active'} onClick={() => props.onChange(false)}>
        {t('groups.jobs')}
      </button>
      <button type="button" aria-pressed={ariaBool(props.byError)} class={props.byError ? 'is-active' : ''} onClick={() => props.onChange(true)}>
        {t('groups.errors')}
      </button>
    </div>
  );
}
