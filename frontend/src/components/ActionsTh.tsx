import { t } from '../i18n';

// Header of the trailing buttons column. The buttons speak for themselves on
// screen; a screen reader still needs the column named.
export function ActionsTh() {
  return (
    <th class="row-action">
      <span class="sr-only">{t('table.actions')}</span>
    </th>
  );
}
