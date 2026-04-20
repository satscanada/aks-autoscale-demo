// K6 Load Test — AKS Autoscaling Demo
// Tests all CRUD endpoints plus a stress endpoint
// Designed to trigger KEDA scale-out at ~50 VUs

import http from 'k6/http';
import { check, sleep } from 'k6';
import { Rate, Trend } from 'k6/metrics';

const errorRate    = new Rate('errors');
const crudDuration = new Trend('crud_duration', true);

export const options = {
  stages: [
    { duration: '1m',  target: 5  },   // Warm-up
    { duration: '2m',  target: 20 },   // Ramp-up — may trigger first scale
    { duration: '3m',  target: 50 },   // Peak load — should trigger scale-out to ~5 pods
    { duration: '2m',  target: 20 },   // Step down
    { duration: '2m',  target: 5  },   // Wind-down — triggers scale-in
    { duration: '1m',  target: 0  },   // Cool-off
  ],
  thresholds: {
    http_req_duration: ['p(95)<500'],
    http_req_failed:   ['rate<0.05'],
    errors:            ['rate<0.05'],
  },
};

const BASE_URL = __ENV.BASE_URL || 'http://demo-crud-app.demo-app.svc.cluster.local';

function randomItem() {
  return JSON.stringify({
    name:  'Item-' + Math.random().toString(36).slice(2, 8),
    value: Math.floor(Math.random() * 1000),
    tags:  ['test', 'k6', 'autoscale'],
  });
}

export default function () {
  const headers = { 'Content-Type': 'application/json' };

  // CREATE
  const createStart = Date.now();
  const createRes = http.post(BASE_URL + '/items', randomItem(), { headers });
  crudDuration.add(Date.now() - createStart);

  const created = check(createRes, {
    'POST /items status 201': (r) => r.status === 201,
    'POST /items has id':     (r) => r.json('id') !== undefined,
  });
  errorRate.add(!created);

  if (!created) { sleep(1); return; }

  const itemId = createRes.json('id');
  sleep(0.2);

  // READ ALL
  const listRes = http.get(BASE_URL + '/items', { headers });
  check(listRes, { 'GET /items status 200': (r) => r.status === 200 });
  sleep(0.2);

  // READ ONE
  const getRes = http.get(BASE_URL + '/items/' + itemId, { headers });
  check(getRes, { 'GET /items/:id 200': (r) => r.status === 200 });
  sleep(0.2);

  // UPDATE
  const updateRes = http.put(
    BASE_URL + '/items/' + itemId,
    JSON.stringify({ name: 'Updated-' + itemId, value: 999 }),
    { headers }
  );
  check(updateRes, { 'PUT /items/:id 200': (r) => r.status === 200 });
  sleep(0.2);

  // STRESS endpoint — 30% of VUs, drives heavier load
  if (Math.random() < 0.3) {
    const stressRes = http.get(BASE_URL + '/stress', { headers });
    check(stressRes, { 'GET /stress 200': (r) => r.status === 200 });
  }
  sleep(0.3);

  // DELETE
  const delRes = http.del(BASE_URL + '/items/' + itemId, null, { headers });
  check(delRes, { 'DELETE /items/:id 204': (r) => r.status === 204 });
  sleep(0.5);
}

export function setup() {
  const res = http.get(BASE_URL + '/health');
  if (res.status !== 200) {
    throw new Error('Health check failed: ' + res.status);
  }
  console.log('Health check passed — starting load test');
}
