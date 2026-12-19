// Shared by capacity.js (the client's check, capacity-check.sh) and compare.js (our 1.7.0 against 1.8.0 rehearsal).
//
// Settings (k6 run -e NAME=value), none of them secret:
//   BASE_URL       the CRM, e.g. https://sample.crm.example.com (no path)
//   HOST           Host header for a run that skips the proxy; empty = don't override
//   CONNECTOR_URL  the Connector API, e.g. https://integrations.example.com (no path)
//   PROJECT        id of the project the load goes to
//   STAFF          how many staff work at once (default: one per login)
//   DURATION_S     length of the run in seconds (default 300, at most 840)
//   RUN            label inside the external ids, unique per run (default: made from the time)
//
// Secrets are files in SECRETS_DIR (default /secrets, mounted read-only), never -e values or arguments:
//   logins         one "<email> <password>" per line, the Admin first (the import needs an Admin)
//   connector_key  the project's Connector API key
//   bypass_token   optional: E2E_BYPASS_TOKEN of the install, so the API's rate limits don't stop the load
import http from 'k6/http';

export const PROJECT = __ENV.PROJECT || '';
export const DURATION_S = Number(__ENV.DURATION_S || 300);
export const CONNECTOR_URL = __ENV.CONNECTOR_URL || '';

const BASE = `${__ENV.BASE_URL || ''}/api/v1`;
export const PROJECT_URL = `${BASE}/projects/${PROJECT}`;

// Every request the run reports, in the order of the report.
const REQUESTS = [
  'list',
  'card',
  'timeline',
  'transactions',
  'leads',
  'audit',
  'phone_lookup',
  'connector_players',
  'connector_transactions',
];

// The CRM's login token lives 15 minutes and each account logs in once.
const MAX_DURATION_S = 840;

// Empty when the file is missing: setup() then says which one, and `k6 inspect` works without secrets.
function readSecret(name) {
  try {
    return open(`${__ENV.SECRETS_DIR || '/secrets'}/${name}`);
  } catch (e) {
    return '';
  }
}

const LOGINS = readSecret('logins')
  .split(/\r?\n/)
  .filter((line) => line.includes(' '))
  .map((line) => ({ email: line.slice(0, line.indexOf(' ')), password: line.slice(line.indexOf(' ') + 1) }));
const CONNECTOR_KEY = readSecret('connector_key').trim();
const BYPASS_TOKEN = readSecret('bypass_token').trim();

export const STAFF = Number(__ENV.STAFF || LOGINS.length || 1);

// Anything else counts as a failed request: a 207 is a Connector batch with refused items.
http.setResponseCallback(http.expectedStatuses(200, 201, 202));

// Request params of one staff request. Bodies are dropped (discardResponseBodies) unless extra asks for them.
export function staffParams(token, name, extra) {
  const headers = {};
  if (token) {
    headers.Cookie = `access_token=${token}`;
  }
  if (__ENV.HOST) {
    headers.Host = __ENV.HOST;
  }
  if (BYPASS_TOKEN) {
    headers['X-E2E-Bypass'] = BYPASS_TOKEN;
  }
  const params = Object.assign({ tags: { name } }, extra);
  params.headers = Object.assign(headers, params.headers);
  return params;
}

export function connectorParams(name) {
  return {
    headers: { Authorization: `Bearer ${CONNECTOR_KEY}`, 'Content-Type': 'application/json' },
    tags: { name },
  };
}

// UK numbers Ofcom keeps for fiction (Leeds, Sheffield, Nottingham, Leicester, Bristol, Reading, Birmingham, Edinburgh,
// Glasgow, Liverpool, Manchester, London, Tyneside, Northern Ireland, Cardiff, no area), 1,000 each, then they repeat.
// None is in the sample data's ranges: a pushed player with a sample lead's number would convert that lead.
const FICTIONAL_PREFIXES = [
  '+441134960', '+441144960', '+441154960', '+441164960', '+441174960', '+441184960', '+441214960', '+441314960',
  '+441414960', '+441514960', '+441614960', '+442079460', '+441914980', '+442896496', '+442920180', '+441632960',
];

export function fictionalPhone(index) {
  const n = index % (FICTIONAL_PREFIXES.length * 1000);
  return FICTIONAL_PREFIXES[Math.floor(n / 1000)] + String(n % 1000).padStart(3, '0');
}

// What a staff read searches for when the player's own phone is masked. Ofcom's drama mobile range (07700 900000 to 900999) is
// outside the 16,000 numbers above, so the Connector pushes and the import never create it: the lookup stays a no-match.
export const UNKNOWN_PHONE = '+447700900000';

// Logs every account in once and picks the players it will open. Errors name a login by its line, never by its email.
export function setup() {
  if (!__ENV.BASE_URL || !CONNECTOR_URL || !PROJECT) {
    throw new Error('BASE_URL, CONNECTOR_URL and PROJECT must be set');
  }
  if (!(DURATION_S > 0 && DURATION_S <= MAX_DURATION_S)) {
    throw new Error(`DURATION_S must be 1 to ${MAX_DURATION_S}: the login token lives 15 minutes`);
  }
  if (LOGINS.length === 0 || !CONNECTOR_KEY) {
    throw new Error('the secrets folder must hold "logins" (<email> <password> per line) and "connector_key", readable by the k6 container');
  }
  return {
    run: __ENV.RUN || Date.now().toString(36),
    accounts: LOGINS.map((login, i) => openAccount(login, `login ${i + 1} of ${LOGINS.length}`)),
  };
}

function openAccount(login, label) {
  const res = http.post(
    `${BASE}/auth/login`,
    JSON.stringify(login),
    staffParams('', 'setup', {
      headers: { 'Content-Type': 'application/json' },
      // its own jar: the next account must not send this one's cookie
      jar: new http.CookieJar(),
    }),
  );
  const cookie = res.cookies.access_token;
  if (!cookie) {
    throw new Error(`${label}: no session, status ${res.status} (200: the CRM asks for the emailed code; 401: wrong email or password)`);
  }
  const token = cookie[0].value;

  // the oldest players: the newest are the ones an earlier run pushed, with almost no history
  const page = http.get(`${PROJECT_URL}/players?limit=50&sort_by=id&order=asc`, staffParams(token, 'setup', { responseType: 'text' }));
  if (page.status !== 200) {
    throw new Error(`${label}: the player list of the project answered ${page.status}`);
  }
  const players = (page.json('data') || [])
    .filter((p) => p.phone)
    // a masked phone can't be searched: look up a number nobody has, through the same index
    .map((p) => ({ id: p.id, phone: p.phone.includes('*') ? UNKNOWN_PHONE : p.phone }));
  if (players.length === 0) {
    throw new Error(`${label}: sees no player with a phone in the project`);
  }

  // the audit log is for Admins and project managers
  const audit = http.get(`${PROJECT_URL}/audit-logs?limit=1`, staffParams(token, 'setup', { responseCallback: http.expectedStatuses(200, 403) }));

  return { token, players, audit: audit.status !== 403 };
}

// Options both entry scripts share. limits: {request name: p95 limit in ms}; failedLimitPercent goes with them.
export function baseOptions(limits, failedLimitPercent) {
  const thresholds = {};
  for (const name of REQUESTS) {
    // k6 keeps numbers per request name only for the names a threshold mentions; "max>=0" and "rate>=0" always pass
    thresholds[`http_req_duration{name:${name}}`] = [limits[name] ? `p(95)<=${limits[name]}` : 'max>=0'];
    // per name too: the pushes are under 1% of all requests, so the overall rate stays low when every push fails
    thresholds[`http_req_failed{name:${name}}`] = [limits[name] ? `rate<${failedLimitPercent / 100}` : 'rate>=0'];
  }
  return {
    thresholds,
    discardResponseBodies: true,
    setupTimeout: '3m',
    summaryTrendStats: ['count', 'p(50)', 'p(95)', 'p(99)'],
  };
}

// The result as plain "name value" lines: numbers only, no address, email or id.
export function summaryLines(data, limits, failedLimitPercent) {
  const lines = [];
  for (const name of REQUESTS) {
    const metric = data.metrics[`http_req_duration{name:${name}}`];
    const values = metric ? metric.values : {};
    const count = values.count || 0;
    // no request at all counts as 100% failed
    const failed = count > 0 ? data.metrics[`http_req_failed{name:${name}}`].values.rate * 100 : 100;
    lines.push(`${name}_requests ${count}`);
    if (count > 0) {
      lines.push(`${name}_p50_ms ${values['p(50)'].toFixed(1)}`);
      lines.push(`${name}_p95_ms ${values['p(95)'].toFixed(1)}`);
      lines.push(`${name}_p99_ms ${values['p(99)'].toFixed(1)}`);
      lines.push(`${name}_failed_percent ${failed.toFixed(2)}`);
    }
    if (limits[name]) {
      lines.push(`${name}_limit_ms ${limits[name]}`);
      lines.push(`${name}_result ${values['p(95)'] <= limits[name] && failed < failedLimitPercent ? 'OK' : 'FAIL'}`);
    }
  }
  // no request at all counts as 100% failed
  const sent = data.metrics.http_reqs ? data.metrics.http_reqs.values.count : 0;
  const failed = sent > 0 ? data.metrics.http_req_failed.values.rate * 100 : 100;
  lines.push(`failed_percent ${failed.toFixed(2)}`);
  if (failedLimitPercent) {
    lines.push(`failed_limit_percent ${failedLimitPercent}`);
    lines.push(`failed_result ${failed < failedLimitPercent ? 'OK' : 'FAIL'}`);
  }
  return lines;
}
