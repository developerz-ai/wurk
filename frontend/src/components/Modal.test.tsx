import { describe, it, expect, vi, afterEach } from 'vitest';
import { createSignal, flush, Show, onCleanup } from 'solid-js';
import { render, screen } from '@solidjs/testing-library';
import Modal from './Modal';

// jsdom has no <dialog> top-layer support; the modal's content visibility is
// signal-driven, so stubbing these is enough for showModal()/close().
HTMLDialogElement.prototype.showModal = vi.fn();
HTMLDialogElement.prototype.close = vi.fn();

afterEach(() => {
  vi.useRealTimers();
});

describe('Modal', () => {
  it('renders the title and children while open', () => {
    render(() => (
      <Modal open onClose={() => {}} title="Detail">
        <div>payload</div>
      </Modal>
    ));
    expect(screen.getByText('Detail')).toBeInTheDocument();
    expect(screen.getByText('payload')).toBeInTheDocument();
  });

  // A job's detail is text: with nothing to focus in it, a keyboard user could
  // not scroll down to the backtrace.
  it('lets the keyboard scroll its body', () => {
    render(() => (
      <Modal open onClose={() => {}} title="Detail">
        <div>payload</div>
      </Modal>
    ));
    const body = screen.getByText('payload').parentElement!;
    body.closest('dialog')!.setAttribute('open', '');
    body.focus();
    expect(document.activeElement).toBe(body);
    expect(body).toHaveAccessibleName('Detail');
  });

  it('resolves dynamic (e.g. <Show>-gated) children without losing them while open', () => {
    const [proc, setProc] = createSignal<{ pid: number } | null>({ pid: 1 });
    render(() => (
      <Modal open onClose={() => {}} title="Detail">
        <Show when={proc()}>{(p) => <div>pid {p().pid}</div>}</Show>
      </Modal>
    ));
    expect(screen.getByText('pid 1')).toBeInTheDocument();

    setProc({ pid: 2 });

    flush();
    expect(screen.getByText('pid 2')).toBeInTheDocument();
  });

  it('keeps the last content on screen immediately after close, for the exit transition to animate', () => {
    const [open, setOpen] = createSignal(true);
    render(() => (
      <Modal open={open()} onClose={() => {}} title="Detail">
        <div>payload</div>
      </Modal>
    ));

    setOpen(false);

    flush();
    expect(screen.getByText('payload')).toBeInTheDocument();
  });

  it('releases the held subtree 240ms after close (matches --dur-slow)', () => {
    vi.useFakeTimers();
    const [open, setOpen] = createSignal(true);
    render(() => (
      <Modal open={open()} onClose={() => {}} title="Detail">
        <div>payload</div>
      </Modal>
    ));

    setOpen(false);

    flush();
    expect(screen.queryByText('payload')).not.toBeNull();

    vi.advanceTimersByTime(239);

    flush();
    expect(screen.queryByText('payload')).not.toBeNull();

    vi.advanceTimersByTime(1);

    flush();
    expect(screen.queryByText('payload')).toBeNull();
  });

  it('disposes children owned by the consumer (e.g. a <Show>) the moment its own condition flips, independent of the release timer', () => {
    vi.useFakeTimers();
    const disposed = vi.fn();
    function Tracked(props: { pid: number }) {
      onCleanup(disposed);
      return <div>payload {props.pid}</div>;
    }
    const [open, setOpen] = createSignal(true);
    const [proc, setProc] = createSignal<{ pid: number } | null>({ pid: 1 });
    render(() => (
      <Modal open={open()} onClose={() => {}} title="Detail">
        <Show when={proc()}>{(p) => <Tracked pid={p().pid} />}</Show>
      </Modal>
    ));

    // Consumers typically clear their data the instant `open` flips false —
    // Modal's held/release timer only governs how long the already-resolved
    // DOM stays visible, not when the consumer's own reactive tree disposes.
    setOpen(false);
    flush();
    setProc(null);
    flush();
    expect(disposed).toHaveBeenCalledTimes(1);

    vi.advanceTimersByTime(240);

    flush();
    expect(screen.queryByText('payload')).toBeNull();
  });

  it('reopening before the release timer fires cancels the pending release', () => {
    vi.useFakeTimers();
    const [open, setOpen] = createSignal(true);
    render(() => (
      <Modal open={open()} onClose={() => {}} title="Detail">
        <div>payload</div>
      </Modal>
    ));

    setOpen(false);

    flush();
    vi.advanceTimersByTime(100);
    flush();
    setOpen(true);
    flush();
    vi.advanceTimersByTime(200);
    flush();

    expect(screen.queryByText('payload')).not.toBeNull();
  });

  it('clears the pending release timer on unmount instead of leaking it', () => {
    vi.useFakeTimers();
    const clearSpy = vi.spyOn(window, 'clearTimeout');
    const [open, setOpen] = createSignal(true);
    const { unmount } = render(() => (
      <Modal open={open()} onClose={() => {}} title="Detail">
        <div>payload</div>
      </Modal>
    ));

    setOpen(false);

    flush();
    unmount();

    expect(clearSpy).toHaveBeenCalled();
  });

  it('does not remount the children subtree on every reactive read of an unrelated signal', () => {
    const mounted: { el?: HTMLElement; count: number } = { count: 0 };
    function Tracked() {
      return <div ref={(el) => { mounted.el = el; mounted.count += 1; }}>payload</div>;
    }
    const [tick, setTick] = createSignal(0);
    render(() => {
      tick();
      return (
        <Modal open onClose={() => {}} title="Detail">
          <Tracked />
        </Modal>
      );
    });
    const firstNode = mounted.el;
    expect(firstNode).toBeDefined();
    expect(mounted.count).toBe(1);

    setTick((t) => t + 1);

    flush();
    setTick((t) => t + 1);
    flush();

    expect(mounted.el).toBe(firstNode);
    expect(mounted.count).toBe(1);
  });
});
