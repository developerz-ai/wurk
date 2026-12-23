// Which way each queue's depth is going, from the per-minute gauges the leader
// already samples (GET /api/queue-history/1m).

export interface QueueSeries {
  name: string;
  // Oldest first, one point a minute.
  points: Array<{ at: number; size: number; latency: number }>;
}

export type QueueTrend =
  | { state: 'steady'; perMinute: 0 }
  | { state: 'growing'; perMinute: number }
  // `emptyIn` in seconds, if it keeps draining at this rate.
  | { state: 'draining'; perMinute: number; emptyIn: number };

export const TREND_MINUTES = 10;
const MIN_SAMPLES = 3;
// A drift that moves less than this share of the queue over the window is
// noise. It also bounds the estimate: a week at the slowest rate shown.
const STEADY_SHARE = 0.001;

// The API answers 0 both for an empty queue and for a minute nobody sampled
// (no leader, or the current minute before its sample). A minute where every
// queue reads 0 is taken as the latter: were it real, there would be no queue
// with jobs left to show a trend for.
function sampledTimes(history: QueueSeries[]): Set<number> {
  const times = new Set<number>();
  for (const { points } of history) for (const p of points) if (p.size > 0) times.add(p.at);
  return times;
}

// Least-squares slope in jobs per minute: a single burst or drained batch
// moves it less than the first and last sample alone would.
function slope(points: Array<{ at: number; size: number }>): number {
  const meanAt = points.reduce((sum, p) => sum + p.at, 0) / points.length;
  const meanSize = points.reduce((sum, p) => sum + p.size, 0) / points.length;
  let covariance = 0;
  let variance = 0;
  for (const p of points) {
    covariance += (p.at - meanAt) * (p.size - meanSize);
    variance += (p.at - meanAt) ** 2;
  }
  return variance === 0 ? 0 : (covariance / variance) * 60;
}

function trendOf(perMinute: number, size: number): QueueTrend {
  const change = Math.abs(perMinute) * TREND_MINUTES;
  const rate = Math.round(Math.abs(perMinute));
  if (rate === 0 || change < size * STEADY_SHARE) return { state: 'steady', perMinute: 0 };
  if (perMinute > 0) return { state: 'growing', perMinute: rate };

  return { state: 'draining', perMinute: rate, emptyIn: Math.round((size / -perMinute) * 60) };
}

/** A trend per queue in `sizes` (its live depth) that holds jobs and has enough samples. */
export function queueTrends(history: QueueSeries[], sizes: ReadonlyMap<string, number>): Map<string, QueueTrend> {
  const sampled = sampledTimes(history);
  const trends = new Map<string, QueueTrend>();
  for (const { name, points } of history) {
    const size = sizes.get(name) ?? 0;
    const usable = points.filter((p) => sampled.has(p.at)).slice(-TREND_MINUTES);
    if (size > 0 && usable.length >= MIN_SAMPLES) trends.set(name, trendOf(slope(usable), size));
  }
  return trends;
}
