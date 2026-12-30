// Compact per-minute heart rate for chat and MCP: one workout, or any
// clock range sliced across the per-day health_metric_samples rows.
import {
  addDays,
  computeTimeInZones,
  instantToDay,
  isValidTimeZone,
  localDateTimeToUtc,
  type HealthMetricSamples,
  type HrSample,
} from '@workspace/shared';
import { getHealthMetricSamples } from '../models/genericHealthRepository.js';
import activitySamplesService, {
  type ActivitySamples,
} from './activitySamplesService.js';
import heartRateZoneService from './heartRateZoneService.js';

/** Used when the caller omits timezone and the profile zone is missing. */
export const DEFAULT_HEART_RATE_TIMEZONE = 'America/Toronto';

/** Longest range one call will read, so a multi-week request cannot load every day. */
export const MAX_HEART_RATE_RANGE_MS = 7 * 24 * 60 * 60_000;

/** Matches the chat/MCP tool response budget (`CHARACTER_LIMIT`). */
const MAX_SERIES_CHARS = 8_000;

const WIDER_INTERVALS = [1, 2, 5, 10, 15, 30, 60] as const;

export interface HeartRatePoint {
  timestampMs: number;
  bpm: number;
  t: string;
}

export interface HeartRateStats {
  sample_count: number;
  min_hr: number | null;
  avg_hr: number | null;
  max_hr: number | null;
}

export interface HeartRateZoneMinutes {
  zone: number;
  minutes: number;
}

export interface CompactHeartRateSeries {
  timezone: string;
  start: string;
  end: string;
  interval_minutes: number;
  requested_interval_minutes: number;
  downsampled: boolean;
  source_provider: string | null;
  samples: [number, number][];
  stats: HeartRateStats;
  zones: HeartRateZoneMinutes[];
}

export interface WorkoutHeartRateSeries extends CompactHeartRateSeries {
  exercise_entry_id: string;
  exercise_name: string | null;
  entry_date: string | null;
  heart_rate_source: ActivitySamples['heart_rate_source'];
}

export class HeartRateSeriesError extends Error {
  readonly code: 'VALIDATION' | 'NOT_FOUND';
  constructor(code: 'VALIDATION' | 'NOT_FOUND', message: string) {
    super(message);
    this.code = code;
  }
}

export function resolveHeartRateTimezone(
  requested: string | undefined,
  profileTimezone: string
): string {
  if (requested !== undefined && requested.trim() !== '') {
    const tz = requested.trim();
    if (!isValidTimeZone(tz)) {
      throw new HeartRateSeriesError(
        'VALIDATION',
        `'${tz}' is not a valid IANA timezone.`
      );
    }
    return tz;
  }
  if (isValidTimeZone(profileTimezone)) return profileTimezone;
  return DEFAULT_HEART_RATE_TIMEZONE;
}

const OFFSET_INSTANT =
  /^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(?::\d{2}(?:\.\d+)?)?(?:Z|[+-]\d{2}:?\d{2})$/i;
const NAIVE_LOCAL =
  /^(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2})(?::(\d{2})(?:\.\d+)?)?$/;

/** Parse an ISO timestamp. Offset/Z values are instants; naive values use `tz`. */
export function parseHeartRateInstant(
  value: string,
  tz: string
): number | null {
  const text = value.trim();
  if (OFFSET_INSTANT.test(text)) {
    const ms = Date.parse(text.replace(' ', 'T'));
    return Number.isFinite(ms) ? ms : null;
  }
  const naive = NAIVE_LOCAL.exec(text);
  if (!naive) return null;
  const seconds = Number(naive[3] ?? '0');
  const utc = localDateTimeToUtc(`${naive[1]}T${naive[2]}`, tz);
  const ms = utc.getTime() + seconds * 1000;
  return Number.isFinite(ms) ? ms : null;
}

function usableBpm(value: unknown): number | null {
  return typeof value === 'number' && Number.isFinite(value) && value > 0
    ? value
    : null;
}

/**
 * Readings in `[startMs, endMs]` from the provider with the most samples in
 * that window. Workout-tagged samples stay in: a coach reviewing a session
 * needs them. `checkin_only` readings stay out, as elsewhere in the diary.
 */
export function collectRangeHeartRate(
  buckets: readonly HealthMetricSamples[],
  startMs: number,
  endMs: number
): { provider: string | null; samples: HeartRatePoint[] } {
  const byProvider = new Map<string, HeartRatePoint[]>();
  for (const bucket of buckets) {
    if (bucket.metric !== 'heart_rate') continue;
    const list = byProvider.get(bucket.source_provider) ?? [];
    for (const sample of bucket.samples) {
      if (sample.checkin_only) continue;
      const bpm = usableBpm(sample.bpm);
      if (bpm === null) continue;
      const timestampMs = Date.parse(sample.t);
      if (!Number.isFinite(timestampMs)) continue;
      if (timestampMs < startMs || timestampMs > endMs) continue;
      list.push({ timestampMs, bpm, t: sample.t });
    }
    byProvider.set(bucket.source_provider, list);
  }

  let provider: string | null = null;
  let samples: HeartRatePoint[] = [];
  for (const [name, list] of byProvider) {
    if (
      list.length > samples.length ||
      (list.length === samples.length &&
        list.length > 0 &&
        (provider === null || name < provider))
    ) {
      provider = name;
      samples = list;
    }
  }
  samples.sort((a, b) => a.timestampMs - b.timestampMs);
  return { provider: samples.length > 0 ? provider : null, samples };
}

export function summarizeHeartRate(
  samples: readonly HeartRatePoint[]
): HeartRateStats {
  if (samples.length === 0) {
    return { sample_count: 0, min_hr: null, avg_hr: null, max_hr: null };
  }
  let min = samples[0]!.bpm;
  let max = samples[0]!.bpm;
  let sum = 0;
  for (const sample of samples) {
    if (sample.bpm < min) min = sample.bpm;
    if (sample.bpm > max) max = sample.bpm;
    sum += sample.bpm;
  }
  return {
    sample_count: samples.length,
    min_hr: Math.round(min),
    avg_hr: Math.round(sum / samples.length),
    max_hr: Math.round(max),
  };
}

/** Average bpm in each `intervalMinutes` bucket, as `[minuteFromStart, bpm]`. */
export function bucketMinuteHeartRate(
  samples: readonly HeartRatePoint[],
  startMs: number,
  intervalMinutes: number
): [number, number][] {
  const widthMs = intervalMinutes * 60_000;
  const groups = new Map<number, number[]>();
  for (const sample of samples) {
    const index = Math.floor((sample.timestampMs - startMs) / widthMs);
    if (index < 0) continue;
    const group = groups.get(index);
    if (group) group.push(sample.bpm);
    else groups.set(index, [sample.bpm]);
  }
  return [...groups.entries()]
    .sort((a, b) => a[0] - b[0])
    .map(([index, bpms]) => [
      index * intervalMinutes,
      Math.round(bpms.reduce((sum, bpm) => sum + bpm, 0) / bpms.length),
    ]);
}

export function zoneMinutes(
  samples: readonly HeartRatePoint[],
  floors: readonly number[]
): HeartRateZoneMinutes[] {
  const series: HrSample[] = samples.map((s) => ({ t: s.t, bpm: s.bpm }));
  return computeTimeInZones(series, floors).map((bucket) => ({
    zone: bucket.zone_index,
    minutes: Math.round((bucket.seconds_in_zone / 60) * 10) / 10,
  }));
}

function daysCovering(
  startMs: number,
  endMs: number,
  tz: string
): { from: string; to: string } {
  // Buckets are dated in the profile timezone, which may differ from the
  // request timezone, so read one extra day on each side and filter by instant.
  return {
    from: addDays(instantToDay(startMs, tz), -1),
    to: addDays(instantToDay(endMs, tz), 1),
  };
}

async function loadRangeBuckets(
  userId: string,
  startMs: number,
  endMs: number,
  tz: string
): Promise<HealthMetricSamples[]> {
  const { from, to } = daysCovering(startMs, endMs, tz);
  return getHealthMetricSamples(userId, userId, 'heart_rate', from, to);
}

async function zoneFloorsFor(
  userId: string,
  samples: readonly HeartRatePoint[]
): Promise<number[]> {
  const observed =
    samples.length > 0 ? Math.max(...samples.map((s) => s.bpm)) : null;
  const resolved = await heartRateZoneService.resolveZonesForUser(
    userId,
    observed
  );
  return resolved.floors;
}

function iso(ms: number): string {
  return new Date(ms).toISOString();
}

export function buildCompactSeries(options: {
  timezone: string;
  startMs: number;
  endMs: number;
  samples: readonly HeartRatePoint[];
  floors: readonly number[];
  sourceProvider: string | null;
  requestedInterval: number;
  intervalMinutes: number;
}): CompactHeartRateSeries {
  const {
    timezone,
    startMs,
    endMs,
    samples,
    floors,
    sourceProvider,
    requestedInterval,
    intervalMinutes,
  } = options;
  return {
    timezone,
    start: iso(startMs),
    end: iso(endMs),
    interval_minutes: intervalMinutes,
    requested_interval_minutes: requestedInterval,
    downsampled: intervalMinutes > requestedInterval,
    source_provider: sourceProvider,
    samples: bucketMinuteHeartRate(samples, startMs, intervalMinutes),
    stats: summarizeHeartRate(samples),
    zones: zoneMinutes(samples, floors),
  };
}

export function nextWiderInterval(current: number): number | null {
  for (const wider of WIDER_INTERVALS) {
    if (wider > current) return wider;
  }
  return null;
}

export async function getHeartRateRange(
  userId: string,
  query: {
    start: string;
    end: string;
    timezone?: string;
    interval_minutes?: number;
  },
  profileTimezone: string
): Promise<CompactHeartRateSeries> {
  const timezone = resolveHeartRateTimezone(query.timezone, profileTimezone);
  const startMs = parseHeartRateInstant(query.start, timezone);
  const endMs = parseHeartRateInstant(query.end, timezone);
  if (startMs === null) {
    throw new HeartRateSeriesError(
      'VALIDATION',
      `'${query.start}' is not a valid start timestamp.`
    );
  }
  if (endMs === null) {
    throw new HeartRateSeriesError(
      'VALIDATION',
      `'${query.end}' is not a valid end timestamp.`
    );
  }
  if (endMs <= startMs) {
    throw new HeartRateSeriesError('VALIDATION', 'end must be after start.');
  }
  if (endMs - startMs > MAX_HEART_RATE_RANGE_MS) {
    throw new HeartRateSeriesError(
      'VALIDATION',
      'The range is longer than 7 days. Ask for a shorter window.'
    );
  }

  const requested = query.interval_minutes ?? 1;
  const buckets = await loadRangeBuckets(userId, startMs, endMs, timezone);
  const { provider, samples } = collectRangeHeartRate(buckets, startMs, endMs);
  const floors = await zoneFloorsFor(userId, samples);
  return fitCompactSeries({
    timezone,
    startMs,
    endMs,
    samples,
    floors,
    sourceProvider: provider,
    requestedInterval: requested,
  });
}

/** Widen buckets until the compact JSON fits the tool response budget. */
export function fitCompactSeries(options: {
  timezone: string;
  startMs: number;
  endMs: number;
  samples: readonly HeartRatePoint[];
  floors: readonly number[];
  sourceProvider: string | null;
  requestedInterval: number;
}): CompactHeartRateSeries {
  let interval = options.requestedInterval;
  let series = buildCompactSeries({ ...options, intervalMinutes: interval });
  while (JSON.stringify(series).length > MAX_SERIES_CHARS) {
    const wider = nextWiderInterval(interval);
    if (wider === null) break;
    interval = wider;
    series = buildCompactSeries({ ...options, intervalMinutes: interval });
  }
  return series;
}

export async function getWorkoutHeartRate(
  userId: string,
  query: { exercise_entry_id: string; interval_minutes?: number },
  profileTimezone: string
): Promise<WorkoutHeartRateSeries> {
  const timezone = resolveHeartRateTimezone(undefined, profileTimezone);
  const lookup = await activitySamplesService.getActivitySamples(
    userId,
    { exercise_entry_id: query.exercise_entry_id },
    timezone
  );
  if (lookup.kind !== 'found') {
    throw new HeartRateSeriesError(
      'NOT_FOUND',
      `Exercise entry with ID '${query.exercise_entry_id}' not found.`
    );
  }

  const { activity } = lookup;
  const samples: HeartRatePoint[] = activity.samples
    .filter((s) => s.heartRate !== null)
    .map((s) => ({
      timestampMs: s.timestampMs,
      bpm: s.heartRate as number,
      t: new Date(s.timestampMs).toISOString(),
    }));
  const startMs = samples[0]?.timestampMs ?? 0;
  const endMs = samples[samples.length - 1]?.timestampMs ?? startMs;
  const requested = query.interval_minutes ?? 1;
  const floors = await zoneFloorsFor(userId, samples);
  const compact = fitCompactSeries({
    timezone,
    startMs,
    endMs,
    samples,
    floors,
    sourceProvider: activity.heart_rate_source,
    requestedInterval: requested,
  });
  return {
    ...compact,
    exercise_entry_id: activity.entry.id,
    exercise_name: activity.entry.exercise_name,
    entry_date: activity.entry.entry_date
      ? String(activity.entry.entry_date).slice(0, 10)
      : null,
    heart_rate_source: activity.heart_rate_source,
  };
}

export default {
  getHeartRateRange,
  getWorkoutHeartRate,
};
