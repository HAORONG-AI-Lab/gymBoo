import { tool } from 'ai';
import { log } from '../../config/logging.js';
import heartRateSeriesService, {
  HeartRateSeriesError,
} from '../../services/heartRateSeriesService.js';
import { ERRORS, formatZodError, toolError } from './errors.js';
import { formatJsonResult } from './formatting.js';
import {
  heartRateRangeInput,
  heartRateRangeSchema,
  workoutHeartRateInput,
  workoutHeartRateSchema,
} from './schemas/heartRate.js';

function asToolError(error: unknown): string | null {
  if (error instanceof HeartRateSeriesError) {
    if (error.code === 'NOT_FOUND') {
      return toolError(
        'NOT_FOUND',
        error.message,
        'Check the ID and try again.'
      );
    }
    return ERRORS.VALIDATION(error.message);
  }
  return null;
}

export function buildHeartRateTools(userId: string, tz: string) {
  return {
    sparky_get_workout_heart_rate: tool({
      description: `Per-minute heart rate for one workout or session exercise, as compact JSON for reviewing the HR curve. Read-only.

Pass exercise_entry_id from the exercise diary. samples is an array of [elapsedMinute, bpm] from the first reading. Also returns min/avg/max and minutes in each heart-rate zone. Heart rate comes from the activity recording when present, else from the day's background samples (Google Health / Fitbit all-day HR). Long series widen interval_minutes so the response stays small.`,
      inputSchema: workoutHeartRateInput,
      execute: async (rawArgs) => {
        const parsed = workoutHeartRateSchema.safeParse(rawArgs);
        if (!parsed.success) return formatZodError(parsed.error);
        try {
          const series = await heartRateSeriesService.getWorkoutHeartRate(
            userId,
            parsed.data,
            tz
          );
          return formatJsonResult(series);
        } catch (error) {
          const known = asToolError(error);
          if (known) return known;
          log('error', '[Workout Heart Rate Tool] Error:', error);
          return ERRORS.DB_ERROR(error);
        }
      },
    }),

    sparky_get_heart_rate_range: tool({
      description: `Per-minute heart rate for any clock range, as compact JSON. Read-only. Slices the stored all-day heart rate across day rows, including ranges that cross midnight.

start and end are ISO timestamps. Naive times (no offset) are read in timezone, which defaults to the account profile timezone (America/Toronto if that zone is missing or invalid). samples is [minuteFromStart, bpm]. Also returns min/avg/max and minutes in each heart-rate zone. Ranges longer than 7 days are refused. Long series widen interval_minutes so the response stays small.`,
      inputSchema: heartRateRangeInput,
      execute: async (rawArgs) => {
        const parsed = heartRateRangeSchema.safeParse(rawArgs);
        if (!parsed.success) return formatZodError(parsed.error);
        try {
          const series = await heartRateSeriesService.getHeartRateRange(
            userId,
            parsed.data,
            tz
          );
          return formatJsonResult(series);
        } catch (error) {
          const known = asToolError(error);
          if (known) return known;
          log('error', '[Heart Rate Range Tool] Error:', error);
          return ERRORS.DB_ERROR(error);
        }
      },
    }),
  };
}
