import { createEffect, createSignal, untrack } from 'solid-js';
import { t } from '../i18n';

interface FilterBoxProps {
  value: string;
  onChange: (v: string) => void;
  placeholder?: string;
}

const DEBOUNCE_MS = 250;
// The server refuses a longer one (Wurk::Api::Pagination::MAX_SUBSTR).
const MAX_LENGTH = 500;

// Debounced text filter wired to the backend `?substr=` param shared by every
// job-set listing endpoint (Wurk::Api::Pagination#match?). Local `input` state
// tracks keystrokes immediately; `props.onChange` — and therefore the fetch —
// only fires after the user pauses, so a fast typer doesn't fire one request
// per keystroke.
export function FilterBox(props: FilterBoxProps) {
  const initial = untrack(() => props.value);
  const [input, setInput] = createSignal(initial);
  // The last value this box and its owner agreed on: what it emitted, or what
  // the owner last pushed in.
  let settled = initial;

  // Adopt a value changed from outside (browser Back on `?tag=`, a cleared
  // filter). The debounced emit below echoes back as props.value === settled
  // and is ignored, so in-progress typing is never overwritten by its own
  // earlier emit.
  createEffect(
    () => props.value,
    (value) => {
      if (value === settled) return;
      settled = value;
      setInput(value);
    },
  );

  createEffect(input, (next) => {
    const id = setTimeout(() => {
      if (next === settled) return;
      settled = next;
      props.onChange(next);
    }, DEBOUNCE_MS);
    return () => clearTimeout(id);
  });

  return (
    <div class="filter-box">
      <input
        class="input"
        type="search"
        maxlength={MAX_LENGTH}
        value={input()}
        onInput={(e) => setInput(e.currentTarget.value)}
        placeholder={props.placeholder ?? t('common.filter_placeholder')}
        aria-label={props.placeholder ?? t('common.filter_placeholder')}
      />
    </div>
  );
}
