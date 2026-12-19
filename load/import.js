// One CSV import of 20,000 new players while staff and the Connector work, through the routes the import page uses:
// upload, configure, validate (dry run), start. It begins a third into the run, as the first account, an Admin.
import http from 'k6/http';
import exec from 'k6/execution';
import { sleep } from 'k6';
import { Gauge } from 'k6/metrics';
import { DURATION_S, PROJECT_URL, fictionalPhone, staffParams } from './common.js';

const ROWS = 20000;
const POLL_S = 2;
const START_S = Math.floor(DURATION_S / 3);
const LEFT_S = DURATION_S - START_S;

const COLUMNS = ['external_id', 'first_name', 'last_name', 'email', 'phone', 'country', 'account_currency'];

// the import's status in the API
const DRAFT = 2;
const VALIDATED = 4;
const COMPLETED = 8;

// the import_state line of the summary, by the value of the gauge
const STATES = ['not_started', 'running', 'finished', 'failed'];
const RUNNING = 1;
const FINISHED = 2;
const FAILED = 3;

const state = new Gauge('import_state');
const seconds = new Gauge('import_seconds', true);

export const importScenario = {
  executor: 'per-vu-iterations',
  vus: 1,
  iterations: 1,
  startTime: `${START_S}s`,
  // the script stops at the end of the run by itself; this is for a request that hangs
  maxDuration: `${LEFT_S + 10}s`,
  gracefulStop: '0s',
  exec: 'importPlayers',
};

function csv(run) {
  const rows = [COLUMNS.join(',')];
  for (let i = 0; i < ROWS; i++) {
    const id = `imp-${run}-${i}`;
    rows.push(`${id},Load,Import ${i},${id}@example.com,${fictionalPhone(i)},GB,GBP`);
  }
  return rows.join('\n');
}

export function importPlayers(data) {
  const { token } = data.accounts[0];
  const deadline = exec.scenario.startTime + LEFT_S * 1000;
  const params = (name, extra) => staffParams(token, name, Object.assign({ responseType: 'text' }, extra));
  const json = { headers: { 'Content-Type': 'application/json' } };

  const fail = (step, res) => {
    console.error(`import: ${step} answered ${res.status}`);
    state.add(FAILED);
  };
  // Polls until the status is one of wanted (returns the import), another final one (null), or the run ends (null).
  const waitFor = (url, step, busy, wanted) => {
    while (Date.now() < deadline) {
      const res = http.get(url, params('import_poll'));
      // one bad poll under load is a failed request, not a failed import
      if (res.status === 200) {
        const status = res.json('status');
        if (wanted.includes(status)) {
          return res;
        }
        if (!busy.includes(status)) {
          console.error(`import: ${step} ended in status ${status}`);
          state.add(FAILED);
          return null;
        }
      }
      sleep(POLL_S);
    }
    return null;
  };

  const file = http.file(csv(data.run), `load-${data.run}.csv`, 'text/csv');
  state.add(RUNNING);
  const uploaded = http.post(`${PROJECT_URL}/imports`, { file }, params('import_upload'));
  if (uploaded.status !== 201) {
    fail('the upload', uploaded);
    return;
  }
  const url = `${PROJECT_URL}/imports/${uploaded.json('id')}`;

  const draft = waitFor(url, 'reading the file', [1], [DRAFT]);
  if (!draft) {
    return;
  }
  const sheet = {
    selected: true,
    entity: 1, // players
    on_missing: 2, // create
    strategy: 1, // overwrite
    mapping: COLUMNS.map((column, i) => ({ column_index: i, header: column, target: column })),
  };
  const configured = http.patch(`${url}/sheets/${draft.json('sheets.0.id')}`, JSON.stringify(sheet), params('import_configure', json));
  if (configured.status !== 200) {
    fail('the column setup', configured);
    return;
  }

  const validating = http.post(`${url}/validate`, null, params('import_validate'));
  if (validating.status !== 202) {
    fail('the dry run', validating);
    return;
  }
  if (!waitFor(url, 'the dry run', [3], [VALIDATED])) {
    return;
  }

  const started = Date.now();
  const running = http.post(`${url}/start`, null, params('import_start'));
  if (running.status !== 202) {
    fail('the start', running);
    return;
  }
  // queued, running, finalizing; "completed with errors" is a failure here: every row of the file is valid
  if (waitFor(`${url}/progress`, 'the import', [5, 6, 7], [COMPLETED])) {
    seconds.add(Date.now() - started);
    state.add(FINISHED);
  }
}

// import_state: not_started, running (still going when the run ended), finished or failed; import_seconds only when finished.
export function importLines(data) {
  const value = (name) => (data.metrics[name] ? data.metrics[name].values.value : undefined);
  const lines = [`import_rows ${ROWS}`, `import_state ${STATES[value('import_state') || 0]}`];
  if (value('import_seconds') !== undefined) {
    lines.push(`import_seconds ${(value('import_seconds') / 1000).toFixed(1)}`);
  }
  return lines;
}
