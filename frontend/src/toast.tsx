import { createSignal, For } from 'solid-js';
import { RequestError } from './http';
import { t } from './i18n';
import Icon from './components/Icon';
import type { IconName } from './icons';

export type ToastKind = 'error' | 'success';

export interface Toast {
  id: number;
  kind: ToastKind;
  message: string;
  timer?: number;
}

// Module-level signal: a toast can be raised by any mutation on any page, so
// the list is app-global rather than scoped to a component/context. createSignal
// needs no reactive owner (only effects/memos do), so a module-scope store is
// safe and dependency-free.
const [toasts, setToasts] = createSignal<Toast[]>([]);
export { toasts };

const TTL_MS = 6000;
const MAX_TOASTS = 5;
let seq = 0;

export function pushToast(message: string, kind: ToastKind = 'error'): number {
  const id = (seq += 1);
  // Auto-dismiss after the TTL; guarded for the non-DOM (unit) path with no timer.
  const timer = typeof window !== 'undefined' ? window.setTimeout(() => dismissToast(id), TTL_MS) : undefined;
  setToasts((list) => {
    const next = [...list, { id, kind, message, timer }];
    // Cap the visible/pending list so a burst of failures can't grow it unbounded;
    // dropped toasts' timers are cleared since dismissToast will never see them.
    if (next.length <= MAX_TOASTS) return next;
    const overflow = next.slice(0, next.length - MAX_TOASTS);
    for (const toast of overflow) {
      if (toast.timer !== undefined) window.clearTimeout(toast.timer);
    }
    return next.slice(next.length - MAX_TOASTS);
  });
  return id;
}

export function dismissToast(id: number): void {
  setToasts((list) => {
    const toast = list.find((item) => item.id === id);
    if (toast?.timer !== undefined) window.clearTimeout(toast.timer);
    return list.filter((item) => item.id !== id);
  });
}

// Maps a failed mutation to a status-aware toast: a 403 whose body names
// `cross_origin` is the same-origin guard (Wurk::SameOriginGuard), any other
// 403 is read-only mode, 404 = the target was already acted on, 503 = Redis
// unavailable (plan 05's structured 503s); anything else — including a non-HTTP
// network error — is a generic failure.
export function notifyError(err: unknown): void {
  const status = err instanceof RequestError ? err.status : 0;
  const body = err instanceof RequestError ? (err.body as { error?: unknown } | null | undefined) : undefined;
  const crossOrigin = status === 403 && body?.error === 'cross_origin';
  const key = crossOrigin
    ? 'toast.crossOrigin'
    : status === 403
      ? 'toast.readonly'
      : status === 404
        ? 'toast.gone'
        : status === 503
          ? 'toast.unavailable'
          : 'toast.failed';
  // A 400 says what is wrong with the request, which trying again will not fix.
  const why = status === 400 && typeof body?.error === 'string' ? `\n${body.error}` : '';
  pushToast(t(key) + why, 'error');
}

const ICON: Record<ToastKind, IconName> = {
  error: 'circle-exclamation',
  success: 'circle-check',
};

// Fixed, bottom-anchored stack rendered once in the App shell. Each toast is a
// live-region alert so assistive tech announces a failed action as it appears.
export function Toasts() {
  return (
    <div class="toasts" role="region" aria-live="polite" aria-label={t('toast.region')}>
      <For each={toasts()}>
        {(toast) => (
          <div class={`toast toast--${toast.kind}`} role="alert">
            <Icon name={ICON[toast.kind]} class="toast__icon" />
            <span class="toast__msg">{toast.message}</span>
            <button
              type="button"
              class="toast__close"
              aria-label={t('toast.dismiss')}
              onClick={() => dismissToast(toast.id)}
            >
              <Icon name="xmark" />
            </button>
          </div>
        )}
      </For>
    </div>
  );
}
