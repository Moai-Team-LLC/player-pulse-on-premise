// A staff member's working day: one round of 7 reads every 10 seconds, each round with another player.
// Only first pages and endpoints that exist in both 1.7.0 and 1.8.0, so compare.js compares like for like.
import http from 'k6/http';
import exec from 'k6/execution';
import { sleep } from 'k6';
import { DURATION_S, PROJECT_URL, STAFF, staffParams } from './common.js';

const ROUND_S = 10;

export const staffScenario = {
  executor: 'constant-vus',
  vus: STAFF,
  duration: `${DURATION_S}s`,
  gracefulStop: `${ROUND_S}s`,
  exec: 'staff',
};

export function staff(data) {
  const user = exec.vu.idInTest - 1;
  const round = exec.vu.iterationInScenario;
  if (round === 0) {
    // spread the first rounds over 10 s, or everybody would click in the same second for the whole run
    sleep(((user % STAFF) / STAFF) * ROUND_S);
  }
  const started = Date.now();

  const account = data.accounts[user % data.accounts.length];
  const player = account.players[(user + round) % account.players.length];
  const get = (name, path) => http.get(`${PROJECT_URL}${path}`, staffParams(account.token, name));

  get('list', '/players?limit=50');
  get('card', `/players/${player.id}`);
  get('timeline', `/players/${player.id}/communication-events?limit=50`);
  get('transactions', `/players/${player.id}/transactions?limit=50`);
  get('leads', '/leads?limit=50');
  if (account.audit) {
    get('audit', '/audit-logs?limit=50');
  }
  get('phone_lookup', `/players?limit=50&search=${encodeURIComponent(player.phone)}`);

  sleep(Math.max(0, ROUND_S - (Date.now() - started) / 1000));
}
