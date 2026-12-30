import { vi, beforeEach, describe, expect, it } from 'vitest';
import { MCP_TOOL_READ_ACCESS } from '../ai/mcp/toolAccess.js';
import { buildHeartRateTools } from '../ai/tools/heartRateTools.js';
import { getHealthMetricSamples } from '../models/genericHealthRepository.js';
import activitySamplesService from '../services/activitySamplesService.js';
import heartRateZoneService from '../services/heartRateZoneService.js';
import {
  collectRangeHeartRate,
  parseHeartRateInstant,
} from '../services/heartRateSeriesService.js';
import { toolOpts } from './helpers/toolExecutionOptions.js';
import type { HealthMetricSamples } from '@workspace/shared';

vi.mock('../models/genericHealthRepository.js', () => ({
  getHealthMetricSamples: vi.fn(),
}));
vi.mock('../services/activitySamplesService.js', () => ({
  default: { getActivitySamples: vi.fn() },
}));
vi.mock('../services/heartRateZoneService.js', () => ({
  default: { resolveZonesForUser: vi.fn() },
}));
vi.mock('../config/logging.js', () => ({ log: vi.fn() }));

const USER = 'user-1';
const ENTRY = '00000000-0000-4000-8000-00000000000a';
const TZ = 'America/Toronto';

const healthSamples = vi.mocked(getHealthMetricSamples);
const activityLookup = vi.mocked(activitySamplesService.getActivitySamples);
const zones = vi.mocked(heartRateZoneService.resolveZonesForUser);

const tools = () => buildHeartRateTools(USER, TZ);

const runRange = async (args: Record<string, unknown>) =>
  String(
    await tools().sparky_get_heart_rate_range.execute!(args as never, toolOpts)
  );

const runWorkout = async (args: Record<string, unknown>) =>
  String(
    await tools().sparky_get_workout_heart_rate.execute!(
      args as never,
      toolOpts
    )
  );

function hrBucket(
  day: string,
  samples: { t: string; bpm: number; ex?: string; checkin_only?: true }[],
  provider = 'googlehealth'
): HealthMetricSamples {
  return {
    id: `${day}-${provider}`,
    user_id: USER,
    entry_date: day,
    source_provider: provider,
    device_name: null,
    created_at: null,
    updated_at: null,
    metric: 'heart_rate',
    samples,
  };
}

beforeEach(() => {
  vi.clearAllMocks();
  zones.mockResolvedValue({
    maxHr: 190,
    maxHrSource: 'fallback',
    restingHr: null,
    method: 'percent_max',
    effectiveMethod: 'percent_max',
    floors: [95, 114, 133, 152, 171],
    zones: [],
  });
});

describe('heart rate helpers', () => {
  it('reads a naive local timestamp in America/Toronto', () => {
    const ms = parseHeartRateInstant('2026-12-29T23:30:00', TZ);
    expect(ms).toBe(Date.parse('2026-12-30T04:30:00.000Z'));
  });

  it('keeps samples from both sides of midnight and drops the rest', () => {
    const start = Date.parse('2026-12-30T04:30:00.000Z');
    const end = Date.parse('2026-12-30T05:30:00.000Z');
    const { samples } = collectRangeHeartRate(
      [
        hrBucket('2026-12-29', [
          { t: '2026-12-30T04:00:00.000Z', bpm: 70 },
          { t: '2026-12-30T04:45:00.000Z', bpm: 140 },
        ]),
        hrBucket('2026-12-30', [
          { t: '2026-12-30T05:10:00.000Z', bpm: 150 },
          { t: '2026-12-30T06:00:00.000Z', bpm: 80 },
        ]),
      ],
      start,
      end
    );
    expect(samples.map((s) => s.bpm)).toEqual([140, 150]);
  });
});

describe('sparky_get_heart_rate_range', () => {
  it('is classified as a read-only MCP tool', () => {
    expect(MCP_TOOL_READ_ACCESS.sparky_get_heart_rate_range).toBe('read');
    expect(MCP_TOOL_READ_ACCESS.sparky_get_workout_heart_rate).toBe('read');
  });

  it('returns per-minute HR across midnight from two day rows', async () => {
    healthSamples.mockResolvedValue([
      hrBucket('2026-12-29', [
        { t: '2026-12-30T04:30:00.000Z', bpm: 120 },
        { t: '2026-12-30T04:31:00.000Z', bpm: 130 },
      ]),
      hrBucket('2026-12-30', [
        { t: '2026-12-30T05:00:00.000Z', bpm: 140 },
        { t: '2026-12-30T05:01:00.000Z', bpm: 110 },
      ]),
    ]);

    const out = JSON.parse(
      await runRange({
        start: '2026-12-29T23:30:00-05:00',
        end: '2026-12-30T00:30:00-05:00',
      })
    );

    expect(healthSamples).toHaveBeenCalledWith(
      USER,
      USER,
      'heart_rate',
      '2026-12-28',
      '2026-12-31'
    );
    expect(out.timezone).toBe(TZ);
    expect(out.samples).toEqual([
      [0, 120],
      [1, 130],
      [30, 140],
      [31, 110],
    ]);
    expect(out.stats).toEqual({
      sample_count: 4,
      min_hr: 110,
      avg_hr: 125,
      max_hr: 140,
    });
    expect(out.zones.length).toBeGreaterThan(0);
  });

  it('returns empty samples when the range has no stored heart rate', async () => {
    healthSamples.mockResolvedValue([]);

    const out = JSON.parse(
      await runRange({
        start: '2026-12-29T19:00:00-05:00',
        end: '2026-12-29T20:00:00-05:00',
      })
    );

    expect(out.samples).toEqual([]);
    expect(out.stats.sample_count).toBe(0);
    expect(out.stats.min_hr).toBeNull();
  });

  it('defaults a naive timestamp to the profile timezone', async () => {
    healthSamples.mockResolvedValue([
      hrBucket('2026-12-29', [{ t: '2026-12-30T00:00:00.000Z', bpm: 101 }]),
    ]);

    const out = JSON.parse(
      await runRange({
        start: '2026-12-29T19:00:00',
        end: '2026-12-29T19:10:00',
      })
    );

    expect(out.samples).toEqual([[0, 101]]);
  });

  it('downsamples a long dense range so the JSON stays small', async () => {
    const start = Date.parse('2026-12-29T05:00:00.000Z');
    const samples = Array.from({ length: 24 * 60 }, (_, i) => ({
      t: new Date(start + i * 60_000).toISOString(),
      bpm: 90 + (i % 40),
    }));
    healthSamples.mockResolvedValue([hrBucket('2026-12-29', samples)]);

    const text = await runRange({
      start: '2026-12-29T00:00:00-05:00',
      end: '2026-12-29T23:59:00-05:00',
    });
    const out = JSON.parse(text);

    expect(text.length).toBeLessThanOrEqual(8_000);
    expect(out.downsampled).toBe(true);
    expect(out.interval_minutes).toBeGreaterThan(1);
    expect(out.stats.sample_count).toBe(24 * 60);
  });
});

describe('sparky_get_workout_heart_rate', () => {
  it('returns the per-minute curve for a workout id', async () => {
    const t0 = Date.parse('2026-12-29T23:50:00.000Z');
    activityLookup.mockResolvedValue({
      kind: 'found',
      activity: {
        entry: {
          id: ENTRY,
          exercise_name: 'Basketball',
          entry_date: '2026-12-29',
          entry_time: '18:50:00',
          record_timezone: TZ,
          source: 'manual',
          duration_minutes: 40,
        },
        heart_rate_source: 'health_samples',
        speed_source: null,
        heart_rate_capped: false,
        samples: [
          { timestampMs: t0, heartRate: 118, speedMps: null },
          { timestampMs: t0 + 60_000, heartRate: 142, speedMps: null },
          { timestampMs: t0 + 120_000, heartRate: 155, speedMps: null },
        ],
      },
    });

    const out = JSON.parse(await runWorkout({ exercise_entry_id: ENTRY }));

    expect(activityLookup).toHaveBeenCalledWith(
      USER,
      { exercise_entry_id: ENTRY },
      TZ
    );
    expect(out.exercise_entry_id).toBe(ENTRY);
    expect(out.exercise_name).toBe('Basketball');
    expect(out.samples).toEqual([
      [0, 118],
      [1, 142],
      [2, 155],
    ]);
    expect(out.stats.max_hr).toBe(155);
    expect(out.heart_rate_source).toBe('health_samples');
  });

  it('reports a missing workout', async () => {
    activityLookup.mockResolvedValue({ kind: 'not_found' });

    const out = await runWorkout({ exercise_entry_id: ENTRY });

    expect(out).toContain('Error [NOT_FOUND]');
    expect(out).toContain(ENTRY);
  });

  it('returns empty samples when the workout has no heart rate', async () => {
    activityLookup.mockResolvedValue({
      kind: 'found',
      activity: {
        entry: {
          id: ENTRY,
          exercise_name: 'Basketball',
          entry_date: '2026-12-29',
          entry_time: '18:50:00',
          record_timezone: TZ,
          source: 'manual',
          duration_minutes: 40,
        },
        heart_rate_source: null,
        speed_source: null,
        heart_rate_capped: false,
        samples: [],
      },
    });

    const out = JSON.parse(await runWorkout({ exercise_entry_id: ENTRY }));

    expect(out.samples).toEqual([]);
    expect(out.stats.sample_count).toBe(0);
  });
});
