import { locale, t } from './i18n';
import { liveTick } from './tick';
import { timeZone as chosenZone } from './tz';

// Intl constructors throw a RangeError on a tag they cannot parse, and the
// locale can arrive from an untrusted `?locale=` link — i18n only checks
// BCP-47 *shape*, which still admits tags Intl rejects (a repeated variant
// subtag, for one). Resolving once here keeps a bad link from throwing out of
// every formatted cell on the page.
function usableLocale(tag: string): string {
  try {
    Intl.getCanonicalLocales(tag);
    return tag;
  } catch {
    return 'en';
  }
}

const LOCALE = usableLocale(locale);

const relative = new Intl.RelativeTimeFormat(LOCALE, { numeric: 'auto' });
const counted = new Intl.RelativeTimeFormat(LOCALE, { numeric: 'always' });

// How many of each unit make the next one up. The week -> month rung is the
// usual 365.2425 / 12 / 7 approximation; these numbers only pick which noun
// Intl renders, no date math downstream depends on them.
const RELATIVE_LADDER: readonly (readonly [Intl.RelativeTimeFormatUnit, number])[] = [
  ['second', 60],
  ['minute', 60],
  ['hour', 24],
  ['day', 7],
  ['week', 4.34524],
  ['month', 12],
];

const dateParts = new Intl.DateTimeFormat('en-US', { timeZone: chosenZone, year: 'numeric', month: 'numeric', day: 'numeric' });

function calendarDate(epochSeconds: number): { year: number; month: number; day: number } {
  const parts = dateParts.formatToParts(epochSeconds * 1000).map(({ type, value }) => [type, Number(value)]);
  return Object.fromEntries(parts);
}

// How many dates (or months, or years) `epochSeconds` is from today. Undefined
// for a unit with no answer: which day starts a week depends on the country.
function calendarSteps(unit: Intl.RelativeTimeFormatUnit, epochSeconds: number): number | undefined {
  const then = calendarDate(epochSeconds);
  const today = calendarDate(nowSeconds());
  if (unit === 'day') return (Date.UTC(then.year, then.month - 1, then.day) - Date.UTC(today.year, today.month - 1, today.day)) / 86_400_000;
  if (unit === 'month') return (then.year - today.year) * 12 + then.month - today.month;
  return unit === 'year' ? then.year - today.year : undefined;
}

const CALENDAR_UNITS: readonly Intl.RelativeTimeFormatUnit[] = ['day', 'week', 'month', 'year'];

// "yesterday", "last month" and "last year" name a date, which the time elapsed
// does not settle: 34 hours ago can be the day before yesterday, and 51 weeks ago
// this same year. Where the calendar disagrees, the count is said instead. No
// locale has a word for more than two.
function phrase(count: number, unit: Intl.RelativeTimeFormatUnit, epochSeconds: number): string {
  const named = CALENDAR_UNITS.includes(unit) && Math.abs(count) <= 2;
  return (named && calendarSteps(unit, epochSeconds) !== count ? counted : relative).format(count, unit);
}

export function relativeTime(epochSeconds: number): string {
  // Sorted-set entries can arrive without a usable timestamp; guard so a bad
  // value renders a dash instead of "NaNs ago".
  if (!Number.isFinite(epochSeconds)) return '—';

  // Subscribes this cell to the app's shared tick (tick.ts), so "5 minutes ago"
  // becomes "6 minutes ago" on its own rather than standing still until the
  // query behind the table refetches. One interval drives every label on the
  // page; nothing is attached per cell.
  liveTick();

  // Intl's sign convention: the past is negative, the future positive.
  let value = epochSeconds - nowSeconds();
  for (const [unit, perNextUnit] of RELATIVE_LADDER) {
    // Round before comparing, not after: at 59.6s the rounded value is already
    // 60, and that has to read "1 minute ago", not "60 seconds ago".
    if (Math.round(Math.abs(value)) < perNextUnit) return phrase(Math.round(value), unit, epochSeconds);
    value /= perNextUnit;
  }
  return phrase(Math.round(value), 'year', epochSeconds);
}

const dateFormatters = new Map<string, Intl.DateTimeFormat>();

function dateFormat(timeZone: string): Intl.DateTimeFormat {
  let formatter = dateFormatters.get(timeZone);
  if (!formatter) {
    formatter = new Intl.DateTimeFormat(LOCALE, { timeZone, dateStyle: 'medium', timeStyle: 'medium' });
    dateFormatters.set(timeZone, formatter);
  }
  return formatter;
}

// The furthest a Date reaches from 1970, either way (ECMA-262).
const MAX_DATE_MS = 8.64e15;

// Both absolute renderings go through this. `new Date(NaN).toISOString()` and
// `Intl.DateTimeFormat#format(NaN)` each throw a RangeError that unmounts the
// whole table, so a missing, non-numeric or impossibly distant epoch (a job
// scheduled in microseconds) never reaches either.
function millis(epochSeconds: number): number | undefined {
  const ms = epochSeconds * 1000;
  return Math.abs(ms) <= MAX_DATE_MS ? ms : undefined;
}

/** Localized absolute timestamp, in the zone the visitor picked unless told another. */
export function absoluteTime(epochSeconds: number, timeZone = chosenZone): string {
  const ms = millis(epochSeconds);
  return ms === undefined ? '' : dateFormat(timeZone).format(ms);
}

/**
 * Hover-title timestamp: the localized rendering plus the UTC ISO one. Ops
 * correlate these cells against server logs, which are UTC, so trading the ISO
 * form for a localized one would be a regression — the title carries both.
 */
export function hoverTime(epochSeconds: number, timeZone = chosenZone): string {
  const ms = millis(epochSeconds);
  return ms === undefined ? '' : `${dateFormat(timeZone).format(ms)} · ${new Date(ms).toISOString()}`;
}

const clockFormatter = new Intl.DateTimeFormat(LOCALE, { timeZone: chosenZone, hour: '2-digit', minute: '2-digit', hour12: false });
const datedClockFormatter = new Intl.DateTimeFormat(LOCALE, {
  timeZone: chosenZone, month: 'numeric', day: 'numeric', hour: '2-digit', minute: '2-digit', hour12: false,
});

/**
 * Chart points, oldest first, each with its axis label: the time of day, and the
 * date too once the points span more than a day and a time alone names several.
 */
export function withLabels<T extends { at: number }>(points: T[]): ({ [K in keyof T]: T[K] } & { label: string })[] {
  const span = points.length === 0 ? 0 : points[points.length - 1].at - points[0].at;
  const formatter = span > 86_400 ? datedClockFormatter : clockFormatter;
  return points.map((p) => {
    const ms = millis(p.at);
    return { ...p, label: ms === undefined ? '' : formatter.format(ms) };
  });
}

const numberFormatter = new Intl.NumberFormat(LOCALE);

/** Locale-aware thousands grouping for a plain count. */
export function formatNumber(n: number): string {
  return numberFormatter.format(n);
}

const compactFormatter = new Intl.NumberFormat(LOCALE, { notation: 'compact', maximumSignificantDigits: 3 });

/** A number short enough for a chart axis: "2.5K", "1,5 Mio.", "5万". */
export function formatCompact(n: number): string {
  return compactFormatter.format(n);
}

interface ThroughputPoint {
  at: number;
  processed: number;
  failed: number;
}

const idle = (p: ThroughputPoint) => p.processed === 0 && p.failed === 0;

/**
 * A throughput series without the buckets at its end that are not complete: the
 * one under way, and a finished minute the leader has not totalled yet
 * (Metrics::Rollup, up to a minute later). A chart would draw either as the fleet
 * slowing down. Until one bucket is complete, what there is so far.
 */
export function rolledUp<T extends ThroughputPoint>(series: T[]): T[] {
  let end = series.length - 1;
  if (end > 1 && series[end].at - series[end - 1].at === 60 && idle(series[end - 1])) end -= 1;
  const complete = series.slice(0, Math.max(end, 0));
  return complete.every(idle) ? series : complete;
}

/**
 * Jobs in the last 60 complete minutes and in the 60 before them. Takes the
 * minute series: a coarser one ends in a part of an hour, which against a whole
 * hour reads as a collapse.
 */
export function lastTwoHours(minutes: ThroughputPoint[], key: 'processed' | 'failed'): { last: number; before: number } {
  const complete = rolledUp(minutes);
  const sum = (points: ThroughputPoint[]) => points.reduce((total, p) => total + p[key], 0);
  return { last: sum(complete.slice(-60)), before: sum(complete.slice(-120, -60)) };
}

/** Change against the hour before, in percent; null when that hour had none. */
export function hourlyChange({ last, before }: { last: number; before: number }): number | null {
  return before === 0 ? null : Math.round(((last - before) / before) * 100);
}

/** "24 of 60 threads": what the busy count is out of. */
export function threadsInUse(stats: { busy: number; processes: number; concurrency?: number }): string {
  if (stats.processes === 0) return t('metrics.no_workers');
  if (!stats.concurrency) return '';
  return t('dashboard.threads', { busy: formatNumber(stats.busy), total: formatNumber(stats.concurrency) });
}

/** Current time in epoch seconds — one call site for every `Date.now()/1000`. */
export function nowSeconds(): number {
  return Date.now() / 1000;
}

const unitFormatters = new Map<string, Intl.NumberFormat>();

function unit(name: string, value: number, unitDisplay: 'narrow' | 'short' | 'long', digits = 0): string {
  const key = `${name}|${unitDisplay}|${digits}`;
  let formatter = unitFormatters.get(key);
  if (!formatter) {
    formatter = new Intl.NumberFormat(LOCALE, {
      style: 'unit',
      unit: name,
      unitDisplay,
      minimumFractionDigits: digits,
      maximumFractionDigits: digits,
    });
    unitFormatters.set(key, formatter);
  }
  return formatter.format(value);
}

// Human-readable duration from float seconds: "850ms", "4.2s", "21m 49s",
// "2h 5m", "3d 4h". Used for queue latency, which the API reports in seconds.
// Narrow units keep the two-part forms short enough for a table cell; Intl has
// no composite duration, so each part is formatted on its own and joined —
// never spelled with raw letters, which would stay English in all 8 locales.
export function formatDuration(seconds: number): string {
  if (!Number.isFinite(seconds)) return '—';
  const s = Math.abs(seconds);
  if (s < 1) return unit('millisecond', Math.round(s * 1000), 'narrow');
  if (s < 10) return unit('second', s, 'narrow', 1);
  const total = Math.round(s);
  if (total < 60) return unit('second', total, 'narrow');
  if (total < 3600) {
    return `${unit('minute', Math.floor(total / 60), 'narrow')} ${unit('second', total % 60, 'narrow')}`;
  }
  if (total < 86400) {
    return `${unit('hour', Math.floor(total / 3600), 'narrow')} ${unit('minute', Math.floor((total % 3600) / 60), 'narrow')}`;
  }
  return `${unit('day', Math.floor(total / 86400), 'narrow')} ${unit('hour', Math.floor((total % 86400) / 3600), 'narrow')}`;
}

// A duration nobody should read to the second, such as an estimate: "12m",
// "3h", "2d". Never below a minute.
export function formatRough(seconds: number): string {
  if (!Number.isFinite(seconds)) return '—';
  const minutes = Math.max(1, Math.round(seconds / 60));
  if (minutes < 90) return unit('minute', minutes, 'narrow');
  const hours = Math.round(minutes / 60);
  if (hours < 48) return unit('hour', hours, 'narrow');
  return unit('day', Math.round(hours / 24), 'narrow');
}

/** "15 minutes", spelled out for a sentence or a menu. */
export function formatMinutes(minutes: number): string {
  return unit('minute', minutes, 'long');
}

// RSS and total memory arrive from the heartbeat as kilobytes. Short units
// here, not narrow: a size reads as "512 MB", and narrow drops the space.
export function formatKb(kb: number): string {
  if (!Number.isFinite(kb) || kb <= 0) return '—';
  if (kb < 1024) return unit('kilobyte', Math.round(kb), 'short');
  const mb = kb / 1024;
  if (mb < 1024) return unit('megabyte', Math.round(mb), 'short');
  return unit('gigabyte', mb / 1024, 'short', 1);
}

export function truncate(s: string | null | undefined, max = 80): string {
  if (s == null) return '';
  if (s.length <= max) return s;
  return s.slice(0, max) + '…';
}

export function formatArgs(args: unknown): string {
  try {
    return JSON.stringify(args);
  } catch {
    return String(args);
  }
}

export function usePageTitle(title: string) {
  document.title = `${title} — Wurk`;
}
