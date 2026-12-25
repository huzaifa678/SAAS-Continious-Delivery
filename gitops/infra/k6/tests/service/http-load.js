import http from 'k6/http';
import { check, sleep } from 'k6';

// Target an in-cluster ClusterIP service (the microservices are NOT publicly exposed —
// only the gateways / api-gateway have NLBs). The Rollout publishes <svc>, <svc>-stable
// and <svc>-canary, all on port 80 -> container http port. Override per run via env.
const TARGET  = __ENV.TARGET_URL || 'http://billing-service.saas-apps.svc.cluster.local';
const PATH    = __ENV.ENDPOINT   || '/healthz/ready';
const METHOD  = (__ENV.METHOD || 'GET').toUpperCase();
const BODY    = __ENV.BODY || null;              // JSON payload for event-producing POSTs
const VUS     = Number(__ENV.VUS || 50);

// For EVENT load (Option A): point METHOD=POST + ENDPOINT at the route that publishes to
// Kafka. The service then produces to MSK with its own Pod-Identity IAM creds, so you
// exercise API -> service -> MSK -> consumers end to end — no direct Kafka client needed.
const params = { headers: {} };
if (__ENV.CONTENT_TYPE) params.headers['Content-Type'] = __ENV.CONTENT_TYPE;
if (__ENV.AUTH_HEADER)  params.headers['Authorization'] = __ENV.AUTH_HEADER;  // e.g. "Bearer <jwt>"

export const options = {
  scenarios: {
    ramp: {
      executor: 'ramping-vus',
      startVUs: 0,
      stages: [
        { duration: '30s',              target: VUS },   // warm up
        { duration: __ENV.HOLD || '1m', target: VUS },   // sustained strain
        { duration: '30s',              target: 0 },     // ramp down
      ],
      gracefulRampDown: '10s',
    },
  },
  // Mirrors the Rollouts AnalysisTemplates (successRateThreshold 0.99, p95 500ms), so a
  // failing load test and a failing canary analysis mean the same thing.
  thresholds: {
    http_req_failed:   ['rate<0.01'],
    http_req_duration: ['p(95)<500'],
  },
};

export default function () {
  const res = http.request(METHOD, `${TARGET}${PATH}`, BODY, params);
  check(res, { 'status is 2xx': (r) => r.status >= 200 && r.status < 300 });
  sleep(1);
}

// Istio STRICT mesh: when the runner is sidecar-injected (so mTLS to the ClusterIP works),
// the istio-proxy keeps the pod alive after k6 exits and the TestRun never finishes. Tell
// the proxy to quit as the last step. Set ISTIO_QUIT=false when the runner has no sidecar
// (services not in the mesh, or you're hitting a public NLB instead).
export function teardown() {
  if ((__ENV.ISTIO_QUIT || 'true') === 'true') {
    http.post('http://localhost:15020/quitquitquit');
  }
}
