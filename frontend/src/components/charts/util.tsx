import { createSignal, onSettled, For, Show } from 'solid-js';
import type { JSX } from '@solidjs/web';
import { formatCompact, formatNumber } from '../../utils';

// Shared primitives for the hand-rolled SVG charts that replace recharts. No
// deps beyond Solid + SVG. Every value below is a token reference, never a
// literal: SVG presentation attributes resolve `var()` the same way CSS
// declarations do, so charts re-paint on a theme flip with no JS involved.

const AXIS_TICK = 'var(--mono-4)';
const GRID = 'var(--chart-grid)';
export const MONO = 'var(--font-mono)';
export const CURSOR = 'var(--chart-cursor)';
export const BAR_CURSOR = 'var(--chart-band)';
const TOOLTIP_BG = 'var(--surface)';
const TOOLTIP_BORDER = 'var(--border)';
const TOOLTIP_FG = 'var(--text)';
const TOOLTIP_LABEL = 'var(--text-muted)';
export const DOT_STROKE = 'var(--bg)';
// Time runs to the right in every locale. Under `rtl` a text-anchor of "end" is
// the left edge, which put the labels inside the plot.
export const LTR = { direction: 'ltr' } as const;
// The text of a label still runs the way its own language does: laid out left to
// right, an Arabic "21/12, 08:55" comes out as "2108:55 ,12/".
const LABEL = { 'unicode-bidi': 'plaintext' } as const;

export interface Datum {
  label: string;
  [key: string]: string | number;
}

// Axis text is 11px mono, and a CJK character is a full em.
const CHAR_PX = 6.6;
const textWidth = (text: string) => [...text].reduce((w, c) => w + (c >= '\u2e80' ? 11 : CHAR_PX), 0);

// Room for the longest label the locale gives a y tick, whatever the data, so
// that a refresh with larger counts does not move the plot sideways.
const Y_AXIS_WIDTH = 8 + Math.ceil(Math.max(...[0.002, 500, 500_000, 1_500_000, 20_000_000].map((n) => textWidth(formatCompact(n)))));
const UNIT_HEIGHT = 18;

// Plot geometry in pixels. `left` holds the y labels, `top` the unit when the
// chart names one; the other margins mirror recharts' defaults.
export interface Geo {
  width: number;
  height: number;
  left: number;
  right: number;
  top: number;
  bottom: number;
  plotW: number;
  plotH: number;
}

export function geometry(width: number, height: number, unit?: string): Geo {
  const left = Y_AXIS_WIDTH;
  const right = 8;
  const top = unit ? 8 + UNIT_HEIGHT : 8;
  const bottom = 22;
  return {
    width,
    height,
    left,
    right,
    top,
    bottom,
    plotW: Math.max(0, width - left - right),
    plotH: Math.max(0, height - top - bottom),
  };
}

// Category x: evenly spaced points (line/area sit on them; bars centre bands on
// them). Single point centres in the plot so a lone bucket isn't glued to the
// left edge.
export function xAt(i: number, n: number, g: Geo): number {
  if (n <= 1) return g.left + g.plotW / 2;
  return g.left + (i * g.plotW) / (n - 1);
}

export function yAt(v: number, maxY: number, g: Geo): number {
  const bottom = g.height - g.bottom;
  if (maxY <= 0) return bottom;
  return bottom - (v / maxY) * g.plotH;
}

// Monotone cubic interpolation (Fritsch-Carlson, as in d3's curveMonotoneX):
// smooth, but between two points the curve never leaves their range. A plain
// Catmull-Rom spline overshoots around a spike and drew job counts below zero.
export function smoothPath(pts: Array<[number, number]>): string {
  if (pts.length === 0) return '';
  let d = `M${pts[0][0]},${pts[0][1]}`;
  const m = tangents(pts);
  for (let i = 0; i < pts.length - 1; i++) {
    const [x1, y1] = pts[i];
    const [x2, y2] = pts[i + 1];
    const third = (x2 - x1) / 3;
    d += ` C${x1 + third},${y1 + third * m[i]} ${x2 - third},${y2 - third * m[i + 1]} ${x2},${y2}`;
  }
  return d;
}

// The curve's slope at each point: 0 at a peak, a trough or a flat run, and
// elsewhere at most three times the gentler neighbouring segment, which is the
// bound that keeps each segment monotone.
function tangents(pts: Array<[number, number]>): number[] {
  const slopes = pts.slice(1).map(([x, y], i) => (x === pts[i][0] ? 0 : (y - pts[i][1]) / (x - pts[i][0])));
  return pts.map((_, i) => {
    const before = slopes[i - 1] ?? slopes[i] ?? 0;
    const after = slopes[i] ?? before;
    if (before * after <= 0) return 0;
    const limit = 3 * Math.min(Math.abs(before), Math.abs(after));
    return Math.sign(before) * Math.min(Math.abs((before + after) / 2), limit);
  });
}

function niceNum(range: number, round: boolean): number {
  const exp = Math.floor(Math.log10(range));
  const frac = range / Math.pow(10, exp);
  let nice: number;
  if (round) {
    if (frac < 1.5) nice = 1;
    else if (frac < 3) nice = 2;
    else if (frac < 7) nice = 5;
    else nice = 10;
  } else {
    if (frac <= 1) nice = 1;
    else if (frac <= 2) nice = 2;
    else if (frac <= 5) nice = 5;
    else nice = 10;
  }
  return nice * Math.pow(10, exp);
}

// "Nice" y ticks from 0 to a rounded max. `allowDecimals=false` snaps the step
// to whole numbers (job counts, queue depth) so the axis never shows "2.5 jobs".
export function yScale(maxVal: number, allowDecimals = true): { max: number; ticks: number[] } {
  if (!(maxVal > 0)) return { max: 1, ticks: [0, 1] };
  const count = 4;
  let step = niceNum(maxVal / count, true);
  if (!allowDecimals) step = Math.max(1, Math.round(step));
  const max = Math.ceil(maxVal / step) * step;
  const ticks: number[] = [];
  for (let v = 0; v <= max + step / 1000; v += step) ticks.push(Number(v.toFixed(6)));
  return { max, ticks };
}

// preserveStartEnd + minTickGap: keep both endpoints and thin the interior to
// whatever fits without overlapping, estimating label width from char count at
// 11px monospace. The last interior tick goes when the end is too close to it.
export function pickXTicks(labels: string[], plotW: number, minGap: number): number[] {
  const n = labels.length;
  if (n <= 1) return n === 1 ? [0] : [];
  const maxLabelPx = Math.max(...labels.map((l) => l.length)) * CHAR_PX;
  const slot = maxLabelPx + minGap;
  const maxTicks = Math.max(2, Math.floor(plotW / slot));
  if (maxTicks >= n) return labels.map((_, i) => i);
  const step = Math.ceil((n - 1) / (maxTicks - 1));
  const idx: number[] = [];
  for (let i = 0; i < n; i += step) idx.push(i);
  const last = idx[idx.length - 1];
  if (last !== 0 && ((n - 1 - last) * plotW) / (n - 1) < slot) idx.pop();
  idx.push(n - 1);
  return idx;
}

// Measures the plot box (width AND height) so charts fill their container and
// react to resizes — the responsive-container replacement. `flex:1` inside a
// fixed-height wrapper means legends shrink the plot without extra math.
export function useSize(): { setRef: (el: HTMLDivElement) => void; size: () => { w: number; h: number } } {
  const [size, setSize] = createSignal({ w: 0, h: 0 });
  let el: HTMLDivElement | undefined;
  const setRef = (e: HTMLDivElement) => {
    el = e;
  };
  onSettled(() => {
    const measure = () => {
      if (el) setSize({ w: el.clientWidth, h: el.clientHeight });
    };
    measure();
    const ro = new ResizeObserver(measure);
    if (el) ro.observe(el);
    return () => ro.disconnect();
  });
  return { setRef, size };
}

// Grid (faint dashed horizontals at each y tick) + axis ticks, and above them
// what the y axis counts. axisLine/tickLine
// are always off (design), matching every recharts axis on these pages.
export function Frame(props: {
  geo: Geo;
  yTicks: number[];
  yAt: (v: number) => number;
  unit?: string;
  xTicks: number[];
  xAt: (i: number) => number;
  labels: string[];
}): JSX.Element {
  const last = () => props.labels.length - 1;
  return (
    <>
      <For each={props.yTicks}>
        {(v) => (
          <line
            x1={props.geo.left}
            x2={props.geo.width - props.geo.right}
            y1={props.yAt(v)}
            y2={props.yAt(v)}
            stroke={GRID}
            stroke-dasharray="3 3"
          />
        )}
      </For>
      <Show when={props.unit}>
        <text style={LABEL} x={0} y={11} text-anchor="start" fill={AXIS_TICK} font-size="11" font-family={MONO}>
          {props.unit}
        </text>
      </Show>
      <For each={props.yTicks}>
        {(v) => (
          <text
            style={LABEL}
            x={props.geo.left - 6}
            y={props.yAt(v)}
            text-anchor="end"
            dominant-baseline="middle"
            fill={AXIS_TICK}
            font-size="11"
            font-family={MONO}
          >
            {formatCompact(v)}
          </text>
        )}
      </For>
      <For each={props.xTicks}>
        {(i) => (
          <text
            style={LABEL}
            x={props.xAt(i)}
            y={props.geo.height - props.geo.bottom + 14}
            text-anchor={i === 0 ? 'start' : i === last() ? 'end' : 'middle'}
            fill={AXIS_TICK}
            font-size="11"
            font-family={MONO}
          >
            {props.labels[i]}
          </text>
        )}
      </For>
    </>
  );
}

export interface TooltipRow {
  name: string;
  value: number;
  color: string;
}

const fmtVal = (v: number) => formatNumber(Math.round(v * 100) / 100);

// HTML overlay tooltip (crisp text, unlike SVG <text>). Flips to the other side
// of the cursor near the right edge so it never spills out of the plot.
export function ChartTooltip(props: { x: number; containerW: number; label: string; rows: TooltipRow[] }): JSX.Element {
  const flip = () => props.x > props.containerW / 2;
  return (
    <div
      style={{
        position: 'absolute',
        left: `${props.x}px`,
        top: '8px',
        transform: flip() ? 'translateX(calc(-100% - 12px))' : 'translateX(12px)',
        background: TOOLTIP_BG,
        border: `1px solid ${TOOLTIP_BORDER}`,
        color: TOOLTIP_FG,
        'border-radius': '6px',
        'font-size': '12px',
        'font-family': MONO,
        padding: '8px 10px',
        'pointer-events': 'none',
        'white-space': 'nowrap',
        'z-index': 10,
      }}
    >
      <div style={{ color: TOOLTIP_LABEL, 'margin-bottom': '4px' }}>{props.label}</div>
      <For each={props.rows}>
        {(row) => (
          <div style={{ display: 'flex', 'align-items': 'center', gap: '6px' }}>
            <span
              style={{
                width: '8px',
                height: '8px',
                'border-radius': '2px',
                background: row.color,
                display: 'inline-block',
                flex: 'none',
              }}
            />
            <span>{row.name}</span>
            <span style={{ 'margin-inline-start': 'auto', 'padding-inline-start': '10px' }}>{fmtVal(row.value)}</span>
          </div>
        )}
      </For>
    </div>
  );
}

// Nearest category index from a local x, for line/area (points) charts.
export function nearestPoint(localX: number, n: number, g: Geo): number {
  if (n <= 1) return 0;
  const stepX = g.plotW / (n - 1);
  const i = Math.round((localX - g.left) / stepX);
  return Math.max(0, Math.min(n - 1, i));
}

// Nearest band index from a local x, for bar charts.
export function nearestBand(localX: number, n: number, g: Geo): number {
  if (n <= 0) return -1;
  const band = g.plotW / n;
  const i = Math.floor((localX - g.left) / band);
  return Math.max(0, Math.min(n - 1, i));
}

// Local x/y from a pointer event relative to the SVG's top-left, robust to
// nested target elements (getBoundingClientRect, not offsetX).
export function localXY(e: MouseEvent, svg: SVGSVGElement): { x: number; y: number } {
  const r = svg.getBoundingClientRect();
  return { x: e.clientX - r.left, y: e.clientY - r.top };
}
