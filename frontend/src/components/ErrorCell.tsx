import { t } from '../i18n';
import { truncate } from '../utils';

// A message can be a whole HTML page; the stylesheet cuts the line, this keeps
// the rest out of the DOM. The row's detail view shows it in full.
const MAX_MESSAGE = 160;

// Table cell: the error class with its message underneath, so both stay
// visible where a column of its own for the message would scroll out of sight.
export function ErrorCell(props: { errorClass: string | null | undefined; message: string | null | undefined }) {
  const name = () => props.errorClass || t('groups.no_error');
  return (
    <td class="cell-error" title={props.message ? `${name()}: ${truncate(props.message, 500)}` : name()}>
      <span class="cell-error__class">{name()}</span>
      <span class="cell-error__message">{truncate(props.message, MAX_MESSAGE)}</span>
    </td>
  );
}
