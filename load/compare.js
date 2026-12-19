// The 1.7.0 against 1.8.0 comparison (tests/scenarios/volume.sh): staff and Connector pushes only, nothing 1.7.0 lacks, and
// no limits: the two runs are compared with each other. Settings and secret files: common.js.
import { baseOptions, summaryLines } from './common.js';
import { staffScenario } from './staff.js';
import { connectorScenario } from './connector.js';

export { setup } from './common.js';
export { staff } from './staff.js';
export { connector } from './connector.js';

export const options = Object.assign(baseOptions({}), {
  scenarios: { staff: staffScenario, connector: connectorScenario },
});

export function handleSummary(data) {
  return { stdout: `${summaryLines(data, {}).join('\n')}\n` };
}
