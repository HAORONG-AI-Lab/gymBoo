import express from 'express';
// @ts-expect-error TS(7016): supertest does not publish declarations in this workspace
import request from 'supertest';
import { afterEach, describe, expect, it, vi } from 'vitest';

const draining = { value: false };

vi.mock('../utils/shutdownHooks.js', () => ({
  isShuttingDown: () => draining.value,
}));

const { default: mcpHealthRoutes } =
  await import('../routes/mcpHealthRoutes.js');

const app = express();
app.use('/mcp/health', mcpHealthRoutes);

afterEach(() => {
  draining.value = false;
});

describe('GET /mcp/health', () => {
  it('answers UP without authentication while the process is serving', async () => {
    const response = await request(app).get('/mcp/health');

    expect(response.status).toBe(200);
    expect(response.body).toEqual({ status: 'UP', mcp: true });
    expect(response.headers['cache-control']).toBe('no-store');
  });

  it('answers 503 DRAINING once shutdown has begun', async () => {
    draining.value = true;

    const response = await request(app).get('/mcp/health');

    expect(response.status).toBe(503);
    expect(response.body).toEqual({ status: 'DRAINING', mcp: true });
  });
});
