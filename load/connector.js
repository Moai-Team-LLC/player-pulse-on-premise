// The client's platform pushing data: every 10 seconds 200 new players, then 500 transactions of theirs.
import http from 'k6/http';
import exec from 'k6/execution';
import { CONNECTOR_URL, DURATION_S, connectorParams, fictionalPhone } from './common.js';

const PLAYERS = 200;
const TRANSACTIONS = 500;

export const connectorScenario = {
  executor: 'constant-arrival-rate',
  rate: 1,
  timeUnit: '10s',
  duration: `${DURATION_S}s`,
  // the second one takes over when a push needs more than 10 s
  preAllocatedVUs: 2,
  exec: 'connector',
};

export function connector(data) {
  const batch = exec.scenario.iterationInTest;
  const now = new Date().toISOString();

  const players = [];
  for (let k = 0; k < PLAYERS; k++) {
    players.push({
      external_id: `lt-${data.run}-${batch}-${k}`,
      first_name: 'Load',
      last_name: `Test ${k}`,
      phone: fictionalPhone(batch * PLAYERS + k),
      country: 'GB',
      account_currency: 'GBP',
      registered_at: now,
      last_activity_at: now,
    });
  }
  http.post(`${CONNECTOR_URL}/v1/players`, JSON.stringify({ players }), connectorParams('connector_players'));

  const transactions = [];
  for (let k = 0; k < TRANSACTIONS; k++) {
    const player = players[k % PLAYERS].external_id;
    transactions.push({
      external_player_id: player,
      external_transaction_id: `${player}-t${k}`,
      type: k % 4 === 0 ? 'withdrawal' : 'deposit',
      amount: `${10 + (k % 90)}.00`,
      currency: 'GBP',
      status: k % 10 === 0 ? 'failed' : 'success',
      created_at: now,
    });
  }
  http.post(`${CONNECTOR_URL}/v1/transactions`, JSON.stringify({ transactions }), connectorParams('connector_transactions'));
}
