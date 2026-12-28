import { describe, it, expect, beforeAll, afterAll } from 'vitest';
import { render, screen } from '@solidjs/testing-library';
import { AreaChart, LineChart, BarChart } from './index';
import { pickXTicks, smoothPath } from './util';

// jsdom has no layout engine and (in v29) no ResizeObserver, so the charts —
// which only draw once their container reports a non-zero size — would render an
// empty <svg>. Give every element a fixed box and a no-op ResizeObserver so the
// structural output (paths, bars, axis ticks) is exercised.
const origRO = globalThis.ResizeObserver;
let cw: PropertyDescriptor | undefined;
let ch: PropertyDescriptor | undefined;

beforeAll(() => {
  cw = Object.getOwnPropertyDescriptor(HTMLElement.prototype, 'clientWidth');
  ch = Object.getOwnPropertyDescriptor(HTMLElement.prototype, 'clientHeight');
  Object.defineProperty(HTMLElement.prototype, 'clientWidth', { configurable: true, get: () => 600 });
  Object.defineProperty(HTMLElement.prototype, 'clientHeight', { configurable: true, get: () => 300 });
  globalThis.ResizeObserver = class {
    observe() {}
    unobserve() {}
    disconnect() {}
  } as unknown as typeof ResizeObserver;
});

afterAll(() => {
  if (cw) Object.defineProperty(HTMLElement.prototype, 'clientWidth', cw);
  if (ch) Object.defineProperty(HTMLElement.prototype, 'clientHeight', ch);
  globalThis.ResizeObserver = origRO;
});

const DATA = [
  { label: 'A', processed: 5, failed: 1 },
  { label: 'B', processed: 8, failed: 2 },
  { label: 'C', processed: 3, failed: 0 },
];

describe('LineChart', () => {
  it('emits one stroked path per series plus a legend and axis ticks', () => {
    const { container } = render(() => (
      <LineChart
        data={DATA}
        height={300}
        legend
        series={[
          { key: 'processed', name: 'Proc', stroke: 'var(--mono-1)' },
          { key: 'failed', stroke: 'var(--mono-3)' },
        ]}
      />
    ));

    const svg = container.querySelector('svg');
    expect(svg).not.toBeNull();
    // One smooth line per series.
    expect(svg!.querySelectorAll('path[stroke]')).toHaveLength(2);
    // Legend uses name ?? key.
    expect(screen.getByText('Proc')).toBeInTheDocument();
    expect(screen.getByText('failed')).toBeInTheDocument();
    // X category ticks + a Y axis tick (max rounds to 8).
    expect(screen.getAllByText('B').length).toBeGreaterThan(0);
    expect(screen.getByText('8')).toBeInTheDocument();
  });
});

describe('AreaChart', () => {
  it('renders an svg with a stroked path per series', () => {
    const { container } = render(() => (
      <AreaChart
        data={DATA}
        height={300}
        series={[
          { key: 'processed', stroke: 'var(--mono-1)', fill: 'gradient' },
          { key: 'failed', stroke: 'var(--mono-3)', fill: 'none' },
        ]}
      />
    ));

    const svg = container.querySelector('svg');
    expect(svg).not.toBeNull();
    // gradient series → area + line path; line-only series → line path.
    expect(svg!.querySelectorAll('path').length).toBeGreaterThanOrEqual(3);
    expect(svg!.querySelector('linearGradient')).not.toBeNull();
    expect(screen.getAllByText('A').length).toBeGreaterThan(0);
  });
});

describe('BarChart', () => {
  it('renders one rect per datum with axis ticks', () => {
    const { container } = render(() => (
      <BarChart
        data={[
          { label: 'A', value: 5, color: 'var(--mono-1)' },
          { label: 'B', value: 8, color: 'var(--mono-6)' },
          { label: 'C', value: 3, color: 'var(--mono-6)' },
        ]}
        height={240}
        name="Depth"
      />
    ));

    const svg = container.querySelector('svg');
    expect(svg).not.toBeNull();
    // No hover → the only rects are the three bars.
    expect(svg!.querySelectorAll('rect')).toHaveLength(3);
    expect(screen.getAllByText('C').length).toBeGreaterThan(0);
    expect(screen.getByText('8')).toBeInTheDocument();
  });
});

describe('the vertical axis', () => {
  const chart = (peak: number, unit?: string) =>
    render(() => (
      <AreaChart
        data={[{ label: 'A', processed: 0 }, { label: 'B', processed: peak }]}
        height={300}
        unit={unit}
        series={[{ key: 'processed', stroke: 'var(--mono-1)' }]}
      />
    )).container;
  const texts = (el: Element) => [...el.querySelectorAll('text')].map((node) => node.textContent);

  it('numbers the grid lines in short form and names the unit', () => {
    const labels = texts(chart(10_000, 'Jobs per minute'));
    expect(labels).toContain('Jobs per minute');
    expect(labels).toEqual(expect.arrayContaining(['0', '2K', '4K', '10K']));
  });

  // A refresh that takes the peak from hundreds to millions must not move the
  // plot sideways.
  it('takes the same room whatever the counts are', () => {
    const left = (el: Element) => el.querySelector('line')!.getAttribute('x1');
    expect(left(chart(3))).toBe(left(chart(4_500_000)));
  });

  it('leaves room for the longest label', () => {
    const el = chart(4_500_000);
    const room = Number(el.querySelector('line')!.getAttribute('x1'));
    for (const label of texts(el).filter((text) => text?.endsWith('M'))) expect(room).toBeGreaterThan(label!.length * 6.6);
  });
});

describe('pickXTicks', () => {
  const CHAR_PX = 6.6;
  const labels = (n: number, text: string) => Array.from({ length: n }, () => text);

  // The last label ends at the plot's edge and the others sit centred on their
  // point, so two of them need one and a half labels between their points.
  it.each([
    ['an hour of minutes', 60, '08:08', 64],
    ['16 bars', 16, '08:08', 40],
    ['a month of hours', 719, '12/28, 14:00', 56],
  ])('never prints the last label over the one before it: %s', (_name, n, text, gap) => {
    for (let plotW = 200; plotW <= 1600; plotW += 7) {
      const ticks = pickXTicks(labels(n, text), plotW, gap);
      const [before, last] = ticks.slice(-2);
      expect(ticks[0]).toBe(0);
      expect(last).toBe(n - 1);
      expect(((last - before) * plotW) / (n - 1)).toBeGreaterThanOrEqual(text.length * CHAR_PX * 1.5);
    }
  });
});

describe('smoothPath', () => {
  // Every y a segment can reach lies between its Bezier's control points, so
  // control points held between the two data points mean no overshoot.
  function expectNoOvershoot(pts: Array<[number, number]>) {
    const segments = [...smoothPath(pts).matchAll(/C([^C]+)/g)].map((m) => m[1].trim().split(/[ ,]+/).map(Number));
    expect(segments).toHaveLength(pts.length - 1);
    segments.forEach(([, c1y, , c2y, x, y], i) => {
      const [lo, hi] = [Math.min(pts[i][1], y), Math.max(pts[i][1], y)];
      for (const c of [c1y, c2y]) {
        expect(c).toBeGreaterThanOrEqual(lo - 1e-9);
        expect(c).toBeLessThanOrEqual(hi + 1e-9);
      }
      expect([x, y]).toEqual(pts[i + 1]);
    });
  }

  it('never dips past the baseline around a spike', () => {
    expectNoOvershoot([[0, 300], [10, 300], [20, 5], [30, 300], [40, 300]]);
  });

  it('stays inside the data on uneven, monotone and flat runs', () => {
    expectNoOvershoot([[0, 300], [10, 290], [20, 40], [30, 38], [40, 0]]);
    expectNoOvershoot([[0, 50], [10, 50], [20, 50]]);
    expectNoOvershoot([[0, 10], [10, 80]]);
  });
});
