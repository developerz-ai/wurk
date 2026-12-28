import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { hourlyChange, lastTwoHours, relativeTime, absoluteTime, hoverTime, formatCompact, formatDuration, formatKb, rolledUp, truncate, withLabels } from './utils';

// Fixed instant so every ladder rung lands on a deterministic value; jsdom
// resolves navigator.language to en-US, so unqualified expectations are English.
const NOW = new Date('2026-08-08T12:00:00Z');
const EPOCH = NOW.getTime() / 1000;

describe('relativeTime', () => {
  beforeEach(() => {
    vi.useFakeTimers();
    vi.setSystemTime(NOW);
  });
  afterEach(() => vi.useRealTimers());

  const ago = (seconds: number) => relativeTime(EPOCH - seconds);
  const ahead = (seconds: number) => relativeTime(EPOCH + seconds);

  it('guards a timestamp that never arrived', () => {
    expect(relativeTime(NaN)).toBe('—');
    expect(relativeTime(Infinity)).toBe('—');
  });

  it('walks the ladder from seconds to years', () => {
    expect(ago(0)).toBe('now');
    expect(ago(45)).toBe('45 seconds ago');
    expect(ago(170)).toBe('3 minutes ago');
    expect(ago(3 * 3600)).toBe('3 hours ago');
    expect(ago(2 * 86400)).toBe('2 days ago');
    expect(ago(21 * 86400)).toBe('3 weeks ago');
    expect(ago(100 * 86400)).toBe('3 months ago');
    expect(ago(800 * 86400)).toBe('2 years ago');
  });

  // The whole point of the ladder: the old formatter stopped at days, so a dead
  // job from last spring read "400d ago".
  it('never reports a year-old job in days', () => {
    expect(ago(400 * 86400)).toBe('last year');
  });

  it('reads the future forwards', () => {
    expect(ahead(150)).toBe('in 3 minutes');
    expect(ahead(86400)).toBe('tomorrow');
    expect(ahead(3 * 86400)).toBe('in 3 days');
  });

  // Rounding happens before the unit is chosen, so the top of a rung rolls into
  // the next one instead of rendering "60 seconds ago".
  it('rolls a rounded value up to the next unit', () => {
    expect(ago(59.4)).toBe('59 seconds ago');
    expect(ago(59.6)).toBe('1 minute ago');
    expect(ago(3599.6)).toBe('1 hour ago');
  });
});

/** A fresh `./utils`, for a visitor who picked `zone` in the timezone menu. */
async function utilsInZone(zone: string) {
  localStorage.setItem('wurk.tz', zone);
  vi.resetModules();
  return import('./utils');
}

// "yesterday" and "last year" name a date; the time elapsed does not settle it.
describe('relativeTime near a date boundary', () => {
  beforeEach(() => vi.useFakeTimers());
  afterEach(() => {
    vi.useRealTimers();
    localStorage.clear();
    vi.resetModules();
  });

  const read = async (now: string, at: string, zone = 'UTC') => {
    vi.setSystemTime(new Date(now));
    return (await utilsInZone(zone)).relativeTime(Date.parse(at) / 1000);
  };

  it('says yesterday and tomorrow only of the day before and the day after', async () => {
    expect(await read('2026-12-28T08:00:00Z', '2026-12-26T22:00:00Z')).toBe('1 day ago');
    expect(await read('2026-12-28T08:00:00Z', '2026-12-27T01:00:00Z')).toBe('yesterday');
    expect(await read('2026-12-28T15:00:00Z', '2026-12-30T02:00:00Z')).toBe('in 1 day');
    expect(await read('2026-12-28T15:00:00Z', '2026-12-29T18:00:00Z')).toBe('tomorrow');
  });

  it('goes by the date in the zone the visitor picked', async () => {
    // 05:00 on the 29th in Tokyo, so the 27th there is two days back.
    expect(await read('2026-12-28T20:00:00Z', '2026-12-27T14:00:00Z', 'Asia/Tokyo')).toBe('1 day ago');
    expect(await read('2026-12-28T20:00:00Z', '2026-12-27T14:00:00Z', 'UTC')).toBe('yesterday');
  });

  it('does not call January last year in December', async () => {
    expect(await read('2026-12-28T12:00:00Z', '2026-01-02T12:00:00Z')).toBe('1 year ago');
    expect(await read('2026-12-28T12:00:00Z', '2025-12-20T12:00:00Z')).toBe('last year');
    expect(await read('2026-01-04T12:00:00Z', '2026-12-30T12:00:00Z')).toBe('in 1 year');
  });
});

// The formatters resolve their locale once at module scope, the same way the
// bundle does, so a locale-specific expectation needs a fresh module registry.
async function utilsIn(loc: string) {
  const root = document.createElement('div');
  root.id = 'wurk-root';
  root.dataset.locale = loc;
  document.body.appendChild(root);
  vi.resetModules();
  return import('./utils');
}

describe('locale-aware formatting', () => {
  beforeEach(() => {
    vi.useFakeTimers();
    vi.setSystemTime(NOW);
  });
  afterEach(() => {
    vi.useRealTimers();
    document.getElementById('wurk-root')?.remove();
    vi.resetModules();
  });

  it('translates relative time instead of appending English " ago"', async () => {
    const de = await utilsIn('de');
    expect(de.relativeTime(EPOCH - 3 * 3600)).toBe('vor 3 Stunden');
    expect(de.relativeTime(EPOCH + 86400)).toBe('morgen');
  });

  it('renders a locale with different grammar entirely', async () => {
    const ja = await utilsIn('ja');
    expect(ja.relativeTime(EPOCH - 3 * 3600)).toBe('3 時間前');
    expect(ja.relativeTime(EPOCH - 86400)).toBe('昨日');
  });

  // Digit shape is engine-dependent for Arabic (JavaScriptCore renders
  // Arabic-Indic, V8 Latin), so this pins the words, not the numerals.
  it('renders RTL copy for an RTL locale', async () => {
    const ar = await utilsIn('ar');
    expect(ar.relativeTime(EPOCH - 3 * 3600)).toContain('ساعات');
    expect(ar.relativeTime(EPOCH - 86400)).toBe('أمس');
  });

  it('localizes duration and size units', async () => {
    const de = await utilsIn('de');
    expect(de.formatDuration(1309.324)).toBe('21 Min. 49 Sek.');
    // German separates value from unit with a no-break space, hence the \s.
    expect(de.formatKb(16777216)).toMatch(/^16,0\sGB$/);
  });

  it('formats dates in the locale, not just the zone', async () => {
    const ja = await utilsIn('ja');
    expect(ja.absoluteTime(Date.UTC(2026, 1, 2, 2, 40) / 1000, 'Asia/Tokyo')).toBe('2026/02/02 11:40:00');
  });

  // i18n only validates BCP-47 shape, and `?locale=` is untrusted: this tag is
  // shape-valid but Intl rejects it (repeated variant subtag). Falling back
  // beats throwing out of every formatted cell on the page.
  it('falls back to English for a tag Intl refuses', async () => {
    const bogus = await utilsIn('en-aaaaa-aaaaa');
    expect(bogus.relativeTime(EPOCH - 3 * 3600)).toBe('3 hours ago');
    expect(bogus.formatDuration(1309.324)).toBe('21m 49s');
  });
});

// Full ladder walk, past and future, for every shipped locale that isn't
// English — pins the exact CLDR strings (including the day/year "yesterday" /
// "next year" idioms numeric:'auto' substitutes at count 1) so a future CLDR
// update or a ladder-threshold regression fails loudly instead of silently
// changing copy in one locale.
describe('relativeTime across locales', () => {
  beforeEach(() => {
    vi.useFakeTimers();
    vi.setSystemTime(NOW);
  });
  afterEach(() => {
    vi.useRealTimers();
    for (const root of document.querySelectorAll('#wurk-root')) root.remove();
    vi.resetModules();
  });

  const BOUNDARIES: { [locale: string]: { ago: [number, string][]; ahead: [number, string][] } } = {
    en: {
      ago: [
        [0, 'now'],
        [45, '45 seconds ago'],
        [170, '3 minutes ago'],
        [3 * 3600, '3 hours ago'],
        [86400, 'yesterday'],
        [2 * 86400, '2 days ago'],
        [21 * 86400, '3 weeks ago'],
        [100 * 86400, '3 months ago'],
        [800 * 86400, '2 years ago'],
      ],
      ahead: [
        [150, 'in 3 minutes'],
        [86400, 'tomorrow'],
        [3 * 86400, 'in 3 days'],
      ],
    },
    de: {
      ago: [
        [0, 'jetzt'],
        [45, 'vor 45 Sekunden'],
        [170, 'vor 3 Minuten'],
        [3 * 3600, 'vor 3 Stunden'],
        [86400, 'gestern'],
        [2 * 86400, 'vorgestern'],
        [21 * 86400, 'vor 3 Wochen'],
        [100 * 86400, 'vor 3 Monaten'],
        [800 * 86400, 'vor 2 Jahren'],
      ],
      ahead: [
        [150, 'in 3 Minuten'],
        [86400, 'morgen'],
        [3 * 86400, 'in 3 Tagen'],
      ],
    },
    ja: {
      ago: [
        [0, '今'],
        [45, '45 秒前'],
        [170, '3 分前'],
        [3 * 3600, '3 時間前'],
        [86400, '昨日'],
        [2 * 86400, '一昨日'],
        [21 * 86400, '3 週間前'],
        [100 * 86400, '3 か月前'],
        [800 * 86400, '2 年前'],
      ],
      ahead: [
        [150, '3 分後'],
        [86400, '明日'],
        [3 * 86400, '3 日後'],
      ],
    },
    ar: {
      ago: [
        [0, 'الآن'],
        [45, 'قبل 45 ثانية'],
        [170, 'قبل 3 دقائق'],
        [3 * 3600, 'قبل 3 ساعات'],
        [86400, 'أمس'],
        [2 * 86400, 'أول أمس'],
        [21 * 86400, 'قبل 3 أسابيع'],
        [100 * 86400, 'قبل 3 أشهر'],
        [800 * 86400, 'قبل سنتين'],
      ],
      ahead: [
        [150, 'خلال 3 دقائق'],
        [86400, 'غدًا'],
        [3 * 86400, 'خلال 3 أيام'],
      ],
    },
  };

  for (const [loc, { ago, ahead }] of Object.entries(BOUNDARIES)) {
    it(`walks the past ladder in ${loc}`, async () => {
      const mod = await utilsIn(loc);
      for (const [seconds, expected] of ago) {
        expect(mod.relativeTime(EPOCH - seconds)).toBe(expected);
      }
    });

    it(`walks the future ladder in ${loc}`, async () => {
      const mod = await utilsIn(loc);
      for (const [seconds, expected] of ahead) {
        expect(mod.relativeTime(EPOCH + seconds)).toBe(expected);
      }
    });
  }

  it('guards a timestamp that never arrived, in every locale', async () => {
    for (const loc of Object.keys(BOUNDARIES)) {
      const mod = await utilsIn(loc);
      expect(mod.relativeTime(NaN)).toBe('—');
      expect(mod.relativeTime(Infinity)).toBe('—');
    }
  });
});

describe('absoluteTime', () => {
  // 2026-02-02T02:40:00Z — the same instant is the previous evening in New York
  // and the same morning in Tokyo.
  const AT = Date.UTC(2026, 1, 2, 2, 40) / 1000;

  it('guards a timestamp that never arrived', () => {
    expect(absoluteTime(NaN)).toBe('');
    expect(absoluteTime(Infinity)).toBe('');
  });

  // `perform_at` handed microseconds: past what a Date can hold, where Intl
  // throws, and one such job took the whole Scheduled page down.
  it('guards a timestamp no calendar reaches', () => {
    expect(absoluteTime(1.79e15)).toBe('');
    expect(hoverTime(1.79e15)).toBe('');
  });

  it('renders the requested zone', () => {
    expect(absoluteTime(AT, 'UTC')).toMatch(/^Feb 2, 2026, 2:40:00\sAM$/);
    expect(absoluteTime(AT, 'America/New_York')).toMatch(/^Feb 1, 2026, 9:40:00\sPM$/);
    expect(absoluteTime(AT, 'Asia/Tokyo')).toMatch(/^Feb 2, 2026, 11:40:00\sAM$/);
  });

  it('defaults to the runtime zone', () => {
    expect(absoluteTime(AT)).toBe(absoluteTime(AT, Intl.DateTimeFormat().resolvedOptions().timeZone));
  });

  it('defaults to the zone the visitor picked, once there is one', async () => {
    const tokyo = await utilsInZone('Asia/Tokyo');
    expect(tokyo.absoluteTime(AT)).toMatch(/^Feb 2, 2026, 11:40:00\sAM$/);
    expect(tokyo.hoverTime(AT)).toMatch(/^Feb 2, 2026, 11:40:00\sAM · 2026-02-02T02:40:00\.000Z$/);
    localStorage.clear();
    vi.resetModules();
  });

  // 05:30 UTC on 2026-11-01 is inside the hour New York repeats when DST ends.
  it('formats an ambiguous DST hour without throwing', () => {
    expect(absoluteTime(Date.UTC(2026, 10, 1, 5, 30) / 1000, 'America/New_York')).toMatch(
      /^Nov 1, 2026, 1:30:00\sAM$/,
    );
  });
});

describe('hoverTime', () => {
  const AT = Date.UTC(2026, 1, 2, 2, 40) / 1000;

  // `new Date(NaN).toISOString()` throws a RangeError, which unmounted the
  // whole table when a sorted-set entry arrived without a score.
  it('guards a timestamp that never arrived', () => {
    expect(hoverTime(NaN)).toBe('');
    expect(hoverTime(Infinity)).toBe('');
  });

  // Ops read these titles against UTC server logs, so the ISO form has to
  // survive alongside the localized one.
  it('carries the local rendering and the UTC ISO string', () => {
    const title = hoverTime(AT, 'America/New_York');
    expect(title).toMatch(/^Feb 1, 2026, 9:40:00\sPM · 2026-02-02T02:40:00\.000Z$/);
  });
});

describe('withLabels', () => {
  const labels = async (count: number, step: number) => {
    const { withLabels: label } = await utilsInZone('UTC');
    const from = Date.UTC(2026, 11, 28) / 1000;
    localStorage.clear();
    vi.resetModules();
    return label(Array.from({ length: count }, (_, i) => ({ at: from + i * step }))).map((p) => p.label);
  };

  it('gives the time alone while the points stay within a day', async () => {
    expect((await labels(1440, 60)).slice(0, 2)).toEqual(['00:00', '00:01']);
  });

  // "14:20" on a week of points says nothing about which day.
  it('adds the date once they span more', async () => {
    expect((await labels(2016, 300)).slice(0, 2)).toEqual(['12/28, 00:00', '12/28, 00:05']);
    expect((await labels(720, 3600)).at(-1)).toBe('1/26, 23:00');
  });

  it('keeps the rest of each point', () => {
    expect(withLabels([{ at: NaN, size: 3 }])).toEqual([{ at: NaN, size: 3, label: '' }]);
    expect(withLabels([])).toEqual([]);
  });
});

describe('formatDuration', () => {
  it('guards non-finite input', () => {
    expect(formatDuration(NaN)).toBe('—');
    expect(formatDuration(Infinity)).toBe('—');
  });

  it('renders sub-second latencies as milliseconds', () => {
    expect(formatDuration(0.024)).toBe('24ms');
    expect(formatDuration(0.5)).toBe('500ms');
  });

  it('keeps one decimal under ten seconds', () => {
    expect(formatDuration(4.25)).toBe('4.3s');
  });

  it('renders whole seconds under a minute', () => {
    expect(formatDuration(42.4)).toBe('42s');
  });

  it('renders minutes and seconds', () => {
    expect(formatDuration(1309.324)).toBe('21m 49s');
  });

  it('rolls 59.7s in a minute branch without showing 60s', () => {
    expect(formatDuration(1319.7)).toBe('22m 0s');
  });

  it('renders hours and minutes', () => {
    expect(formatDuration(7500)).toBe('2h 5m');
  });

  it('renders days and hours', () => {
    expect(formatDuration(200000)).toBe('2d 7h');
  });
});

describe('formatKb', () => {
  it('dashes missing or zero values', () => {
    expect(formatKb(0)).toBe('—');
    expect(formatKb(NaN)).toBe('—');
  });

  // "kB" is CLDR's English kilobyte symbol — the unit comes from Intl now, not
  // from a hand-written letter.
  it('scales KB → MB → GB', () => {
    expect(formatKb(500)).toBe('500 kB');
    expect(formatKb(524288)).toBe('512 MB');
    expect(formatKb(16777216)).toBe('16.0 GB');
  });
});

describe('rolledUp', () => {
  const every = (step: number) => (...processed: number[]) => processed.map((n, i) => ({ at: i * step, processed: n, failed: 0 }));
  const minutes = every(60);
  const hours = every(3600);

  // The bucket under way holds part of its jobs, or none: every live chart used
  // to end in a drop.
  it('leaves off the bucket still filling', () => {
    expect(rolledUp(minutes(5, 7, 0))).toEqual(minutes(5, 7));
    expect(rolledUp(hours(500, 700, 90))).toEqual(hours(500, 700));
  });

  // The leader totals a minute up to a minute after it is over.
  it('leaves off a finished minute that has no total yet', () => {
    expect(rolledUp(minutes(5, 7, 0, 0))).toEqual(minutes(5, 7));
    expect(rolledUp(minutes(5, 0, 7, 0))).toEqual(minutes(5, 0, 7));
  });

  it('still shows a fleet that has stopped', () => {
    expect(rolledUp(minutes(5, 0, 0, 0, 0))).toEqual(minutes(5, 0, 0));
    expect(rolledUp(hours(500, 0, 0))).toEqual(hours(500, 0));
    expect(rolledUp(minutes())).toEqual([]);
  });

  it('keeps the first bucket ever filled, whole or not', () => {
    expect(rolledUp(hours(0, 0, 90))).toEqual(hours(0, 0, 90));
    const failing = [{ at: 0, processed: 0, failed: 3 }];
    expect(rolledUp(failing)).toEqual(failing);
  });
});

describe('the change against the hour before', () => {
  const change = (minutes: number[]) =>
    hourlyChange(lastTwoHours(minutes.map((processed, i) => ({ at: i * 60, processed, failed: 0 })), 'processed'));
  const steady = (n: number, each: number) => Array<number>(n).fill(each);

  it('leaves the minute under way out of both hours', () => {
    expect(change([...steady(120, 100), 0])).toBe(0);
    expect(change([...steady(120, 100), 0, 0])).toBe(0);
    expect(change([...steady(60, 100), ...steady(60, 150), 30])).toBe(50);
  });

  it('has nothing to say when that hour had no job', () => {
    expect(change([...steady(60, 0), ...steady(60, 100), 0])).toBeNull();
    expect(change([])).toBeNull();
  });
});

describe('formatCompact', () => {
  it('shortens a count to a few characters', () => {
    expect([0, 950, 2500, 12_000, 1_500_000].map(formatCompact)).toEqual(['0', '950', '2.5K', '12K', '1.5M']);
  });

  it('keeps the decimals of a small value', () => {
    expect([0.002, 0.5, 1.5].map(formatCompact)).toEqual(['0.002', '0.5', '1.5']);
  });
});

describe('truncate', () => {
  // Killed/migrated dead jobs carry null error_class/error_message; the dead-row
  // map fed those straight in and null.length white-screened /dead (issue #272).
  it('renders null/undefined as empty string instead of throwing', () => {
    expect(truncate(null)).toBe('');
    expect(truncate(undefined)).toBe('');
  });

  it('passes short strings through and ellipsizes long ones', () => {
    expect(truncate('short', 25)).toBe('short');
    expect(truncate('x'.repeat(30), 25)).toBe(`${'x'.repeat(25)}…`);
  });
});
