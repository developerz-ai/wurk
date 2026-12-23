import { Show } from 'solid-js';
import { t } from '../i18n';
import { formatNumber } from '../utils';
import type { ScannedRange } from '../hooks/useJobSetList';
import Icon from './Icon';

interface ScanNoticeProps {
  range: ScannedRange;
  // Nothing matched in this stretch. That is not the same as nothing matching.
  empty: boolean;
  onScan: (from: number) => void;
}

// Shown when a filter read only part of a large set: which part, and a way to
// read the rest. Without it an error past the scan budget looks like no error.
export function ScanNotice(props: ScanNoticeProps) {
  return (
    <div class="health-notice health-notice--warning scan-notice" role="status">
      <Icon name="circle-info" />
      <span>
        <Show when={props.empty}>{t('common.none_scanned')} </Show>
        {t('common.scanned', {
          from: formatNumber(props.range.from),
          to: formatNumber(props.range.to),
          total: formatNumber(props.range.total),
        })}
      </span>
      <span class="scan-notice__actions">
        <Show when={props.range.next !== null}>
          <button type="button" class="btn btn-sm" onClick={() => props.onScan(props.range.next!)}>
            {t('common.scan_next')}
          </button>
        </Show>
        <Show when={props.range.from > 1}>
          <button type="button" class="btn btn-sm btn-ghost" onClick={() => props.onScan(0)}>
            {t('common.scan_restart')}
          </button>
        </Show>
      </span>
    </div>
  );
}
