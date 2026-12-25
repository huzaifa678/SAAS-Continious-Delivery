# k6 load / strain tests

The `k6` addon (`gitops/infra/k6`) installs only the **k6-operator** (controller + the
`TestRun` CRD). The tests here are **on-demand** — applied by hand, CI, or an Argo Workflow —
never Argo CD–managed, so a one-shot run is never auto-synced or pruned and `selfHeal`
never recreates a finished run.

## Layout (why it's not raw YAML-with-JS)

Each test is a Kustomize package: the k6 script is a real `.js` file (editor support,
lint-able, diffable), turned into its ConfigMap by `configMapGenerator`. The `TestRun` just
references it. `disableNameSuffixHash: true` keeps the generated name stable, because a
`TestRun` is a CRD and Kustomize can't rewrite a hashed name inside `spec.script.configMap`.

```
tests/
  service/   kustomization.yaml · http-load.js · testrun.yaml
```

Run it:

```bash
kubectl apply -k gitops/infra/k6/tests/service     # generates the ConfigMap + TestRun
kubectl -n saas-apps get testrun service-load -w    # created -> started -> finished
kubectl -n saas-apps logs -l k6_cr=service-load -f  # live k6 summary + thresholds
kubectl delete -k gitops/infra/k6/tests/service     # clean up / before a re-run
```

Edit `http-load.js` and re-apply to change the test; a `TestRun` is one-shot, so re-running
means `delete -k` then `apply -k`.

## Targeting a service

The microservices are **ClusterIP, not public NLBs** (only the gateways / api-gateway have
NLBs). The Rollout publishes `<svc>`, `<svc>-stable`, `<svc>-canary`, all on **port 80** →
the container port. Target the in-cluster DNS, port 80 — set `TARGET_URL` in `testrun.yaml`:

| Service              | TARGET_URL                                               | container port |
|----------------------|----------------------------------------------------------|----------------|
| billing-service      | `http://billing-service.saas-apps.svc.cluster.local`      | 8082 |
| usage-service        | `http://usage-service.saas-apps.svc.cluster.local`        | 8083 |
| auth-service         | `http://auth-service.saas-apps.svc.cluster.local`         | 8080 |
| subscription-service | `http://subscription-service.saas-apps.svc.cluster.local` | 8081 |
| agent-service        | `http://agent-service.saas-apps.svc.cluster.local`        | 8083 |

You hit **port 80** regardless of the container port; `ENDPOINT` defaults to
`/healthz/ready`. For a real test point it at an actual API route, not the health probe.

### HTTP strain (pod under load)

Default profile: `GET` the target, ramping VUs, thresholds matching the Rollouts SLOs. Raise
`VUS`/`HOLD` and point `ENDPOINT` at a representative route. Enable KEDA
(`keda.enabled: true`) on the target first so you validate scale-out, not a fixed replica
count.

### Event load (the Kafka/async path) — via the service API

The chosen approach drives the **service's own publish endpoint**, so the service produces
to MSK with its real **Pod-Identity IAM** credentials. You exercise the whole chain —
`API -> service -> MSK -> consumers (usage ETL / agent event store / subscription) ->
downstream` — exactly as in production, and nothing new is needed.

Set in `testrun.yaml`:

```yaml
- { name: METHOD,       value: "POST" }
- { name: ENDPOINT,     value: "/v1/<publish-route>" }   # the route that emits an event
- { name: CONTENT_TYPE, value: "application/json" }
- { name: BODY,         value: '{"example":"event"}' }
- { name: AUTH_HEADER,  value: "Bearer <jwt>" }          # if the route requires auth
```

Then watch event throughput downstream (consumer lag, MSK `BytesInPerSec`, the consuming
services' metrics) rather than a direct producer count.

> **Why not a direct xk6-kafka producer?** It was considered and dropped: stock xk6-kafka
> (kafka-go) can't sign `AWS_MSK_IAM`, and the cluster is IAM-authenticated (staging is
> IAM-only — `msk_sasl_scram_enabled = false`). Going direct would mean enabling SASL/SCRAM
> on MSK, associating a SCRAM secret, and shipping a custom xk6 image — all to *bypass* the
> service and test the broker in isolation. Driving the real endpoint is more representative
> and needs no MSK change, so that's the path here.

### Mesh / mTLS

The runner lives in **saas-apps** so it's an allowed namespace for each service's
`AuthorizationPolicy` and can be Istio-injected for STRICT mTLS (`sidecar.istio.io/inject:
"true"` in `testrun.yaml`). The catch: an injected `istio-proxy` keeps the pod alive after
k6 exits, so the test's `teardown()` does `POST localhost:15020/quitquitquit` to let the
runner finish (toggle with `ISTIO_QUIT`).

- Cleanest long-term fix: enable Istio **native sidecars** (`ENABLE_NATIVE_SIDECARS`), so
  injected Jobs/TestRuns complete on their own and the quit hack isn't needed (it also fixes
  the k6-operator *initializer* pod, which otherwise hangs on its sidecar too).
- If your services are **not** in the mesh (`istio.enabled: false`, no namespace injection),
  set `sidecar.istio.io/inject: "false"` and `ISTIO_QUIT=false` — plain HTTP works from any
  namespace.
- North-south alternative: to test the real edge path, point `TARGET_URL` at the
  **api-gateway** NLB host and run with no sidecar (`ISTIO_QUIT=false`).

## Prometheus output

The runner ships metrics with `--out experimental-prometheus-rw` to
`http://prometheus-stack-kube-prom-prometheus.monitoring.svc.cluster.local:9090/api/v1/write`
— the same Prometheus the Rollouts AnalysisTemplates query. **Prerequisite:** enable the
remote-write receiver once (GitOps):

```yaml
# kube-prometheus-stack values:
prometheus:
  prometheusSpec:
    enableRemoteWriteReceiver: true
```

Without it the remote-write calls 404 (the test still runs; the summary is in the pod logs).

## Wiring into progressive delivery (the point)

Strongest use: a **canary gate**, not an ad-hoc script. Drive load at the canary during the
Rollout's analysis steps and let the existing `*-success-rate` / `*-latency-p95`
AnalysisTemplates judge promotion — via a Rollouts **`Experiment`** (k6 as background load)
or an **Argo Workflow** step that applies a `TestRun`, waits for `phase: finished`, and
fails the pipeline on a threshold breach before promotion.
