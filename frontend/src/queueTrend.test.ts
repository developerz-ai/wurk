import { describe, it, expect } from 'vitest';
import { queueTrends, type QueueSeries } from './queueTrend';

const T0 = 1_800_000_000;
const series = (name: string, sizes: number[]): QueueSeries => ({
  name,
  points: sizes.map((size, i) => ({ at: T0 + i * 60, size, latency: size > 0 ? 1 : 0 })),
});
const trend = (history: QueueSeries[], name: string, size: number) => queueTrends(history, new Map([[name, size]])).get(name);

describe('queueTrends', () => {
  it('reads a growing queue as jobs per minute, with no drain time', () => {
    expect(trend([series('q', [100, 140, 180, 220, 260])], 'q', 260)).toEqual({ state: 'growing', perMinute: 40 });
  });

  it('gives a draining queue the time until it is empty at that rate', () => {
    expect(trend([series('q', [1000, 900, 800, 700])], 'q', 600)).toEqual({ state: 'draining', perMinute: 100, emptyIn: 360 });
  });

  it('calls small wobble steady', () => {
    expect(trend([series('q', [1000, 1001, 999, 1000, 1001])], 'q', 1000)).toEqual({ state: 'steady', perMinute: 0 });
  });

  // The API fills a bucket nothing was written to with zeros, exactly what an
  // empty queue reads as. A bucket where every queue is zero is one of those.
  it('ignores buckets no sampler wrote, rather than reading them as an empty queue', () => {
    const history = [series('q', [0, 0, 500, 500, 500, 0]), series('other', [0, 0, 7, 7, 7, 0])];
    expect(trend(history, 'q', 500)).toEqual({ state: 'steady', perMinute: 0 });
  });

  it('counts a real zero while another queue has jobs', () => {
    // Steady without its zero.
    const history = [series('q', [30, 30, 30, 0]), series('other', [7, 7, 7, 7])];
    expect(trend(history, 'q', 5)).toEqual({ state: 'draining', perMinute: 9, emptyIn: 33 });
  });

  it('says nothing with fewer than three samples, for an empty queue, or for one with no history', () => {
    expect(trend([series('q', [10, 20])], 'q', 20)).toBeUndefined();
    expect(trend([series('q', [30, 20, 10])], 'q', 0)).toBeUndefined();
    expect(trend([series('q', [30, 20, 10])], 'absent', 9)).toBeUndefined();
  });

  it('calls a drift that would take more than a week to matter steady', () => {
    expect(trend([series('q', [1e6, 1e6 - 50, 1e6 - 100])], 'q', 1e6)).toEqual({ state: 'steady', perMinute: 0 });
  });
});
