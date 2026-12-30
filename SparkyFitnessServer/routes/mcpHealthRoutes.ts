import express from 'express';
import { isShuttingDown } from '../utils/shutdownHooks.js';

const router = express.Router();

/**
 * Unauthenticated MCP liveness. Answers as long as this process serves HTTP.
 * It does not check the database or require an API key, so a watchdog can
 * tell a hung or stopped MCP listener from an auth failure on POST /mcp.
 */
router.get('/', (_req, res) => {
  res.set('Cache-Control', 'no-store');
  if (isShuttingDown()) {
    return res.status(503).json({ status: 'DRAINING', mcp: true });
  }
  return res.status(200).json({ status: 'UP', mcp: true });
});

export default router;
