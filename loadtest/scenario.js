// Surge load test: mixed traffic against the local API.
//
//   PROFILE=standard k6 run loadtest/scenario.js
//
// Env vars:
//   PROFILE      a file in profiles/ without .json (default smoke)
//   BASE_URL     default http://localhost:8080 (Traefik in kind). Only localhost is allowed.
//   RESULTS_DIR  where handleSummary writes summary.json/.html (set by run-experiment.sh)
import http from 'k6/http';
import { check, sleep } from 'k6';
import { Counter } from 'k6/metrics';

const PROFILE = __ENV.PROFILE || 'smoke';
if (!/^[a-z0-9-]+$/.test(PROFILE)) {
  throw new Error(`invalid PROFILE '${PROFILE}'`);
}
const profile = JSON.parse(open(`./profiles/${PROFILE}.json`));

// Load-testing anything we don't own is a denial-of-service attack, so refuse
// any target that isn't this machine.
const BASE_URL = (__ENV.BASE_URL || 'http://localhost:8080').replace(/\/+$/, '');
if (!/^http:\/\/(localhost|127\.0\.0\.1)(:\d+)?$/.test(BASE_URL)) {
  throw new Error(`BASE_URL must be http://localhost[:port] or http://127.0.0.1[:port], got '${BASE_URL}'`);
}

// Matches the seed size (SEED_ITEMS) so every lookup hits an existing item.
const ITEM_COUNT = 10000;

export const options = {
  scenarios: {
    load: {
      executor: 'ramping-vus',
      startVUs: 0,
      stages: profile.stages,
      gracefulRampDown: profile.gracefulRampDown || '30s',
    },
  },
  thresholds: profile.thresholds,
  summaryTrendStats: ['avg', 'min', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'],
  // Every request carries a stable name, so these stay a handful of series.
  systemTags: ['status', 'method', 'name', 'scenario', 'expected_response', 'error_code'],
};

// Which pod answered. Bounded (at most the HPA's max pods), so fine as a tag.
const servedBy = new Counter('served_by');

function track(res) {
  servedBy.add(1, { pod: res.headers['X-Served-By'] || 'none' });
}

function randomInt(min, max) {
  return Math.floor(Math.random() * (max - min + 1)) + min;
}

export default function () {
  // Traffic mix: ~70% CPU work, ~20% cached reads, ~10% DB writes (loadtest/AGENTS.md).
  const roll = Math.random();
  let res;
  if (roll < 0.7) {
    res = http.get(`${BASE_URL}/api/work`, { tags: { name: '/api/work' } });
    check(res, { 'work 200': (r) => r.status === 200 });
  } else if (roll < 0.9) {
    res = http.get(`${BASE_URL}/api/items/${randomInt(1, ITEM_COUNT)}`, { tags: { name: '/api/items/{item_id}' } });
    check(res, { 'item 200': (r) => r.status === 200 });
  } else {
    const body = JSON.stringify({ item_id: randomInt(1, ITEM_COUNT), quantity: randomInt(1, 5) });
    res = http.post(`${BASE_URL}/api/orders`, body, {
      headers: { 'Content-Type': 'application/json' },
      tags: { name: '/api/orders' },
    });
    check(res, { 'order 201': (r) => r.status === 201 });
  }
  track(res);

  // Randomized think time so virtual users don't fire in lockstep.
  sleep(profile.sleep.min + Math.random() * (profile.sleep.max - profile.sleep.min));
}

// ------------------------------------------------------------------ summary ---

function metric(data, name, stat) {
  const m = data.metrics[name];
  return m && m.values && m.values[stat] !== undefined ? m.values[stat] : null;
}

function ms(v) {
  return v === null ? 'n/a' : `${v.toFixed(1)} ms`;
}

function pct(v) {
  return v === null ? 'n/a' : `${(v * 100).toFixed(2)}%`;
}

function thresholdLines(data) {
  const lines = [];
  for (const [name, m] of Object.entries(data.metrics)) {
    for (const [expr, t] of Object.entries(m.thresholds || {})) {
      lines.push({ name, expr, ok: t.ok });
    }
  }
  return lines;
}

function escapeHtml(s) {
  return String(s).replace(/[&<>"]/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' })[c]);
}

export function handleSummary(data) {
  const rows = [
    ['Profile', PROFILE],
    ['Requests', metric(data, 'http_reqs', 'count')],
    ['Requests/sec (average)', (metric(data, 'http_reqs', 'rate') || 0).toFixed(1)],
    ['Max VUs', metric(data, 'vus_max', 'max')],
    ['Latency p50', ms(metric(data, 'http_req_duration', 'med'))],
    ['Latency p95', ms(metric(data, 'http_req_duration', 'p(95)'))],
    ['Latency p99', ms(metric(data, 'http_req_duration', 'p(99)'))],
    ['Latency max', ms(metric(data, 'http_req_duration', 'max'))],
    ['Failed requests', pct(metric(data, 'http_req_failed', 'rate'))],
  ];
  const thresholds = thresholdLines(data);

  const text = [
    '',
    `Surge load test (${PROFILE})`,
    ...rows.slice(1).map(([k, v]) => `  ${k.padEnd(24)} ${v}`),
    '  Thresholds:',
    ...thresholds.map((t) => `    ${t.ok ? 'PASS' : 'FAIL'}  ${t.name} ${t.expr}`),
    '',
  ].join('\n');

  const html = `<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8"><title>Surge load test: ${escapeHtml(PROFILE)}</title>
<style>body{font-family:system-ui,sans-serif;margin:2rem;max-width:44rem}td,th{padding:.3rem .8rem;border-bottom:1px solid #ddd;text-align:left}.ok{color:#176f2c}.fail{color:#b3261e}</style>
</head><body>
<h1>Surge load test: ${escapeHtml(PROFILE)}</h1>
<table>${rows.map(([k, v]) => `<tr><th>${escapeHtml(k)}</th><td>${escapeHtml(v)}</td></tr>`).join('')}</table>
<h2>Thresholds</h2>
<table>${thresholds
    .map((t) => `<tr><td class="${t.ok ? 'ok' : 'fail'}">${t.ok ? 'PASS' : 'FAIL'}</td><td>${escapeHtml(t.name)} ${escapeHtml(t.expr)}</td></tr>`)
    .join('')}</table>
</body></html>
`;

  const out = { stdout: text };
  if (__ENV.RESULTS_DIR) {
    out[`${__ENV.RESULTS_DIR}/summary.json`] = JSON.stringify(data, null, 2);
    out[`${__ENV.RESULTS_DIR}/summary.html`] = html;
  }
  return out;
}
