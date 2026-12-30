import { z } from 'zod';
import { uuidSchema } from './common.js';

const intervalMinutes = z.coerce
  .number()
  .int()
  .min(1)
  .max(60)
  .optional()
  .describe('Length of each returned bucket in minutes (default 1).');

export const workoutHeartRateInput = z.object({
  exercise_entry_id: uuidSchema.describe(
    'Exercise entry id from the exercise diary (one workout or session exercise).'
  ),
  interval_minutes: intervalMinutes,
});

export const workoutHeartRateSchema = workoutHeartRateInput.strict();

export const heartRateRangeInput = z.object({
  start: z
    .string()
    .describe(
      'Range start as an ISO timestamp. Include an offset or Z, or a naive local time interpreted in timezone.'
    ),
  end: z
    .string()
    .describe(
      'Range end as an ISO timestamp. Include an offset or Z, or a naive local time interpreted in timezone.'
    ),
  timezone: z
    .string()
    .optional()
    .describe(
      'IANA timezone for naive timestamps. Defaults to the account profile timezone (America/Toronto when that zone is missing or invalid).'
    ),
  interval_minutes: intervalMinutes,
});

export const heartRateRangeSchema = heartRateRangeInput.strict();
