// Vitest global setup (see vitest.config.ts `setupFiles`).
//
// - jest-dom matchers (toBeInTheDocument, toHaveTextContent, …) for the
//   component + integration suites.
// - @solidjs/testing-library auto-cleanup: each test's rendered tree is
//   disposed and removed from the document after it finishes, so parallel
//   isolated files never inherit a dirty DOM or leaked reactive root.
import '@testing-library/jest-dom/vitest';
import '@solidjs/testing-library';
import { configure } from '@testing-library/dom';
import { flush } from 'solid-js';
import { afterEach } from 'vitest';
import { resetOptimistic } from './optimistic';

// Solid 2 batches writes until the next microtask, so a test that asserts right
// after dispatching an event would read the DOM from before the handler's
// updates. Flushing after every dispatched event restores that
// "fireEvent, then assert" shape.
configure({
  eventWrapper: (dispatch) => {
    const result = dispatch();
    flush();
    return result;
  },
});

// jsdom has no EventSource. Nav (mounted for the whole app lifetime, see
// components/Nav.tsx) opens one via useSSE for the live-status chip, so every
// component/integration test that renders the app shell needs this stubbed —
// not just SSE-specific tests. It never "connects" (no onopen/onerror fires),
// which is fine: tests assert on rendered markup, not live connection state.
if (typeof globalThis.EventSource === 'undefined') {
  class StubEventSource {
    onopen: (() => void) | null = null;
    onerror: (() => void) | null = null;

    constructor(_url: string) {}

    addEventListener(): void {}
    removeEventListener(): void {}
    close(): void {}
  }

  // @ts-expect-error test stub — not a full EventSource implementation.
  globalThis.EventSource = StubEventSource;
}

// In-flight optimistic edits are module state; one test's must not hide rows in the next.
afterEach(() => resetOptimistic());
