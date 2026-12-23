import { For } from 'solid-js';
import { t } from '../i18n';
import { formatMinutes } from '../utils';

// Minutes on offer for spreading a retry of many jobs, so a service that has
// only just recovered is not hit by all of them at once.
const SPREAD_MINUTES = [5, 15, 60];

interface SpreadSelectProps {
  /** 0 retries them all at once. */
  value: number;
  onChange: (minutes: number) => void;
  disabled: boolean;
}

export function SpreadSelect(props: SpreadSelectProps) {
  return (
    <label class="spread-select">
      <span>{t('actions.spread')}</span>
      <select class="select" disabled={props.disabled} onChange={(e) => props.onChange(Number(e.currentTarget.value))}>
        <option value="0" selected={props.value === 0}>{t('actions.spread_now')}</option>
        <For each={SPREAD_MINUTES}>
          {(minutes) => (
            <option value={minutes} selected={props.value === minutes}>
              {t('actions.spread_over', { time: formatMinutes(minutes) })}
            </option>
          )}
        </For>
      </select>
    </label>
  );
}
