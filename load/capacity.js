// The client's capacity check: staff, Connector pushes and an import at once, against limits. Run by capacity-check.sh on a
// staging server's sample tenant. Settings and secret files: common.js.
// Exit code of k6: 0 every limit held, 99 a limit was crossed, anything else: the check didn't run.
import { baseOptions, summaryLines } from './common.js';
import { staffScenario } from './staff.js';
import { connectorScenario } from './connector.js';
import { importLines, importScenario } from './import.js';

export { setup } from './common.js';
export { staff } from './staff.js';
export { connector } from './connector.js';
export { importPlayers } from './import.js';

// p95 in milliseconds
const LIMITS = {
  list: 500,
  card: 500,
  timeline: 500,
  phone_lookup: 800,
  connector_players: 2000,
  connector_transactions: 2000,
};
// of all requests, and of each request above
const FAILED_LIMIT_PERCENT = 1;

const base = baseOptions(LIMITS, FAILED_LIMIT_PERCENT);
export const options = Object.assign(base, {
  scenarios: { staff: staffScenario, connector: connectorScenario, import: importScenario },
  thresholds: Object.assign(base.thresholds, { http_req_failed: [`rate<${FAILED_LIMIT_PERCENT / 100}`] }),
});

export function handleSummary(data) {
  const lines = summaryLines(data, LIMITS, FAILED_LIMIT_PERCENT).concat(importLines(data));
  return { stdout: `${lines.join('\n')}\n` };
}
