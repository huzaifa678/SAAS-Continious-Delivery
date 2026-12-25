# Staging bring-up incident — 2026-12-24

A sequential log of the staging (EKS `saas-eks-test`, cluster id
`B35252C0DD1CB826F18DCE8C670257D5`, us-east-1) firefight on 2026-12-24, continuing from the
2026-12-22 writeup. This session worked a *live* cluster through a long chain of
per-service startup failures and an ArgoCD reconcile/sync-loop that kept getting stuck: the
billing-service Redis `WRONGPASS`, the Airflow migration job that "completed" but migrated
the wrong database, the telemetry/OTLP collector crash, three billing build/scan failures,
and finally Backstage — which walked from a **stuck sync-hook loop** through a Keycloak
readiness race, an ArgoCD account 404, an NLB cross-zone misconfig, and (the real
browser-side culprit) an ISP content filter. It closes with the `auth-service` crashloop.

Entries are roughly in the order encountered. Fixes are tagged **[CD repo]** (this repo),
**[infra]** (`saas-services-infra`, Terraform), **[service]** (a microservice repo), or
**[operational]** (a one-off cluster/AWS action). Follows the 2026-12-22 incident format.

Starting state: the cluster was **live** throughout (no teardown this session). Config fixes
are validated by `helm template` render; where a fix had to land immediately it is paired
with an **[operational]** live hot-patch of the same value. Because the app charts are pulled
from **immutable OCI charts in ECR** (`…/helm`, floating `>=0.1.0 <1.0.0`) while their
value files come from git `main`, a **template** change requires a `Chart.yaml` version bump
+ re-push (the `push-charts.yml` workflow), whereas a **values** change deploys on commit.

## Cross-cutting root causes

Almost every failure traces to a handful of themes:

1. **ArgoCD advances only when the current step is Healthy — a stuck hook or wave freezes the
   whole reconcile loop.** Backstage's sync hung for the entire sync waiting on the PreSync
   hook `backstage-keycloak-client`, which itself *failed* because Keycloak's `saas` realm was
   not ready yet. A failed/looping hook (or a left-over `operation`) blocks `selfHeal` until
   the hook can complete or the op is cleared — the sync loop "retries" against the same gate
   forever (#8). Sync-waves on the Job **and** its ServiceAccount are what let an init/migrate
   step run before the workloads that depend on it (#2).
2. **Crossplane selectors resolve exactly once by default.** A `userIdSelector`/ref with no
   `policy.resolve: Always` is resolved on first reconcile and then frozen, so members added
   later (a new tenant's Redis `User`) never join the `UserGroup` — the group silently keeps
   its original membership and the new service authenticates with a user that isn't in the
   group → `WRONGPASS` (#1).
3. **A value file that is "allowed to be missing" hides a hard dependency.** With
   `ignoreMissingValueFiles: true`, an un-rendered `values-<env>.generated.yaml` is skipped
   silently; the exporter endpoint it should supply comes through empty and the collector
   crash-loops on an invalid config — which surfaces three hops away as every service's OTLP
   export failing with `NoRouteToHost` (#3).
4. **`containerPort` is just metadata; the app's real listen port is its own `PORT` env.** If
   the chart's port/probes and the app's default port disagree and nothing reconciles them,
   the probe connects to a port nothing is listening on → `connection refused` → liveness
   kills the pod → crashloop, even though the app started fine (#11).
5. **"It's not always the cluster."** Backstage's browser failure was two non-cluster problems
   stacked on top of a healthy service: an AWS NLB attribute (cross-zone off) and an ISP
   content filter (CUJO) — and the diagnostic tool itself (macOS LibreSSL 3.3) lied with a
   bogus TLS error. The in-cluster path was green the whole time (#9, #10).

---

## 1. billing-service: Redis `WRONGPASS` (ElastiCache RBAC/IAM)

- **Symptom:** billing-service failed its Redis bean on startup with `WRONGPASS invalid
  username-password pair or user is disabled`. The `billing-service` ElastiCache `User`
  existed and was `SYNCED/READY=True` (external-name `billing-service`), but
  `kubectl get usergroup saas-redis` showed `spec/status userIds = ["saas-redis-default"]` —
  the `billing-service` user was **not** a member of the group the cluster authenticates
  against.
- **Root cause:** the `saas-redis` `UserGroup`'s `userIdSelector` (match on the
  `platform.saas.example/redis-tenant-group: saas-redis` label the AppCache composition stamps
  on each tenant `User`) resolved **once** on first reconcile and then stayed frozen. When
  billing's `User` was composed later it carried the label but the group never re-selected, so
  the member list never grew past `saas-redis-default`. Crossplane selectors are resolve-once
  unless told otherwise.
- **Fix [CD repo]:** add `policy: { resolve: Always }` to the `saas-redis` UserGroup's
  `userIdSelector` in `platform/appcache/redis-tenant-usergroup.yaml` so it re-resolves every
  reconcile and picks up new members. After commit + sync (+ a hard refresh/poke),
  `spec.forProvider.userIds` and then `status.atProvider.userIds` both became
  `["billing-service","saas-redis-default"]`, and billing's `WRONGPASS` cleared (its next error
  moved on to the Kafka path, #7). **Committed + pushed.**

## 2. Airflow: migration job "completed" but pods still wait for migrations

- **Symptom:** the `airflow` migrate job showed Complete, yet every Airflow pod's
  `wait-for-airflow-migrations` init container timed out with `MigrationHead(s) in DB: set()` —
  i.e. the real metadata DB had **no** migrations applied.
- **Root cause:** two issues. (a) The migrate `Job` ran with `migrateDatabaseJob.applyCustomEnv:
  false`, which **strips the `.Values.secret` env** (the `AIRFLOW__DATABASE__SQL_ALCHEMY_CONN`
  that points at the real `airflow-db` Postgres). With no DSN the job migrated Airflow's
  *default local SQLite* and exited 0 — so it "succeeded" while the Postgres the schedulers use
  stayed empty. (b) Hook ordering: the job had no sync-wave, so it was not guaranteed to run
  before the dependent workloads.
- **Fix [CD repo]:** in `gitops/infra/airflow/values.yaml`, set
  `migrateDatabaseJob.applyCustomEnv: true` (so the Job gets the `airflow-db` DSN, matching the
  scheduler's env) and add `argocd.argoproj.io/sync-wave: "-5"` to both the migrate `Job`
  (`jobAnnotations`) and its `serviceAccount.annotations`. Render-verified: the Job now carries
  `AIRFLOW__DATABASE__SQL_ALCHEMY_CONN` from secret `airflow-db` key `dsn`, both Job and SA
  carry wave `-5`, and no Helm hooks remain. Deploy requires deleting the old immutable Job so a
  clean re-sync recreates it. **Committed.**

## 3. otel-collector `CrashLoopBackOff` → OTLP `NoRouteToHost` for billing (and all services)

- **Symptom:** billing-service (and others) logged
  `java.net.NoRouteToHostException: Host is unreachable` exporting OTLP to the in-cluster
  collector on `:4318`. The ADOT collector pod (`otel-collector-grafana`) was crash-looping:
  `failed to create "prometheusremotewrite" exporter: ... endpoint must be specified` →
  config invalid.
- **Root cause:** the `prometheusremotewrite` exporter endpoint is built from
  `.Values.prometheusEndpoint`, which is supplied by `values-staging.generated.yaml` (rendered
  by `scripts/render_gitops.py --obs-contract … --otel-out` from the SSM observability
  contract). That generated file was **missing**, and the Application has
  `ignoreMissingValueFiles: true`, so it was skipped silently — `prometheusEndpoint` came
  through empty, the exporter was invalid, and the collector crashed. Empty `endpoints` on the
  Service → every service's OTLP export got `NoRouteToHost`.
- **Fix [CD repo]:** render + commit the generated value files for both collectors
  (`gitops/observability/grafana/otel-collector/values-staging.generated.yaml` and the `elk`
  one) via `render_gitops.py --obs-contract`. Verified they carry
  `prometheusEndpoint: https://aps-workspaces.us-east-1.amazonaws.com/workspaces/ws-…/` and
  `region: us-east-1`. Collector came up `Running`. **Committed** (rendered by the operator).

## 4. Grafana: "Only one datasource per organization can be marked as default"

- **Symptom:** `prometheus-stack-staging-grafana` failed datasource provisioning:
  `Datasource provisioning error: config is invalid. Only one datasource per organization can
  be marked as default`. Two datasource ConfigMaps were present
  (`loki-stack-staging`, `prometheus-stack-…-grafana-datasource`).
- **Root cause:** the `loki-stack` chart defaults `loki.isDefault: true`, and the
  kube-prometheus-stack already ships Prometheus as the org default — two `isDefault: true`
  datasources, which the Grafana sidecar refuses.
- **Fix [CD repo]:** set `loki-stack.loki.isDefault: false` in
  `gitops/observability/grafana/loki-stack/values.yaml`. Render-verified the Loki datasource is
  now `isDefault: false` (the chart still emits the datasource CM via the sidecar even with
  `grafana.enabled: false`). **Committed.**

## 5. billing CI: `NoClassDefFoundError: …ExtendedAttributeKey`

- **Symptom:** `:billing-bootstrap:test` failed — `java.lang.NoClassDefFoundError:
  io/opentelemetry/api/incubator/common/ExtendedAttributeKey` (`ClassNotFoundException` for
  the same) — 2 of 8 tests failed (contextLoads + a controller test).
- **Root cause:** the Spring Boot 4.1.0 BOM manages `opentelemetry-api`/`-sdk` at **1.62.0**,
  but `opentelemetry-api-incubator` (which is **not** BOM-managed) was pinned at
  `1.68.0-alpha`. The SDK's `ExtendedSdkLogRecordBuilder` needs the incubator
  `ExtendedAttributeKey` at the SDK's own version, so the version skew removed/moved the class.
- **Fix [service]:** pin `opentelemetry-api-incubator:1.62.0-alpha` in
  `billing-bootstrap/build.gradle` to match the BOM-managed OTel version. Resolution shows
  `1.68.0-alpha -> 1.62.0-alpha`; `:billing-bootstrap:test` = BUILD SUCCESSFUL. **[service]
  repo.**

## 6. billing Trivy scan: 15 CVEs (7 CRITICAL / 8 HIGH)

- **Symptom:** the image scan reported 15 vulnerabilities across netty, kafka-clients,
  postgresql, and spring-beans/web/webmvc.
- **Root cause:** transitive dependency versions pulled by the Spring Boot BOM were behind the
  patched releases.
- **Fix [service]:** add four `ext['<prop>.version']` overrides in the `subprojects` block of
  billing-service's root `build.gradle` (Spring `io.spring.dependency-management` honours
  these): `netty.version = 4.2.17.Final`, `kafka.version = 4.2.2`,
  `postgresql.version = 42.7.12`, `spring-framework.version = 7.0.9`. Resolution confirms all
  are forced (incl. confluent kafka-clients → 4.2.2 and spring-beans/web/webmvc → 7.0.9);
  `:billing-bootstrap:test` = BUILD SUCCESSFUL. **[service] repo.**

## 7. billing-service: Kafka MSK IAM `IAMClientCallbackHandler could not be found`

- **Symptom:** after Redis (#1) was fixed, billing moved further in startup then crashed on the
  Kafka listener: `org.apache.kafka.common.config.ConfigException: Invalid value
  software.amazon.msk.auth.iam.IAMClientCallbackHandler for configuration
  sasl.client.callback.handler.class: Class … could not be found`.
- **Root cause:** MSK SASL/IAM auth needs `software.amazon.msk:aws-msk-iam-auth` on the
  classpath (it provides `IAMClientCallbackHandler`). It is **not** pulled transitively by
  `spring-boot-starter-kafka`, so the handler class the broker config references was absent.
- **Fix [service]:** add `implementation 'software.amazon.msk:aws-msk-iam-auth:2.3.2'` to
  `billing-adapters/build.gradle`. Resolves cleanly in the dependency tree. **[service] repo**
  (full `:billing-bootstrap:test` re-verification was interrupted; the dependency resolves).

## 8. Backstage: stuck sync loop → Keycloak readiness race → ArgoCD account 404

- **Symptom:** `backstage-staging` sat `OutOfSync / Missing`. The operation was `Running` with
  `opMsg: waiting for completion of hook batch/Job/backstage-keycloak-client` — the sync loop
  was frozen on a PreSync hook. The hook then went `Failed (0/1)` with its probe
  `Could not connect to keycloak-http:80 … realm saas HTTP 000`. Once Keycloak was healthy and
  re-synced, the keycloak-client hook **succeeded** (`published KEYCLOAK_CLIENT_SECRET`), but
  the next hook (`backstage-argocd-token`) failed `curl 404 … token mint failed (is
  'backstage' an apiKey account in argocd-cm?)`.
- **Root cause:** a chain of ordering/readiness gates.
  - The hook `backstage-keycloak-client` blocks the sync until Keycloak's `saas` realm answers
    (`until curl .../realms/saas/.well-known/openid-configuration`). Keycloak-0 was only ~8m
    old and the realm was not importable yet, so the hook failed inside its deadline and the
    whole sync loop retried against the same not-ready gate.
  - `backstage-argocd-token` mints an ArgoCD API token via
    `POST /api/v1/account/backstage/token`, which 404s because `accounts.backstage: apiKey`,
    though declared in infra's `argocd-values.yaml`, was **not present in the live
    `argocd-cm`** (`accounts.backstage=` empty). ArgoCD loads local accounts at
    **argocd-server startup**, not hot-reload, so a newly-declared account 404s until the
    server restarts.
- **Fix [operational]:** let Keycloak finish (realm `saas` → HTTP 200) and re-sync so the
  keycloak-client hook completes; patch the live `argocd-cm` to add `accounts.backstage: apiKey`
  (+ the `p, backstage, applications/projects, get` RBAC in `argocd-rbac-cm`) and **restart
  `argocd-server`** so the account loads, then re-run the token hook.
- **Fix [infra]:** durable — `terragrunt apply` the `k8s-and-helm/argocd` layer so
  `accounts.backstage` + RBAC (already declared in
  `modules/k8s-and-helm/argocd-values.yaml`) are reconciled into `argocd-cm`/`argocd-rbac-cm`.
  After the account existed, all Backstage hook Jobs completed and the app synced.

## 9. Backstage edge: NLB cross-zone load balancing OFF (dead-AZ timeouts)

- **Symptom:** `https://backstage.staging.freeeasycrypto.com` failed in the browser
  (`ERR_SSL_PROTOCOL_ERROR`). DNS resolved to the NLB's three AZ IPs; one
  (`32.194.111.228`) **timed out** on TCP connect while another connected. The whole in-cluster
  path was healthy: `backstage-tls` cert `Ready=True`, Gateway + HTTPS listener
  `programmed=True resolvedRefs=True`, the NGF data-plane pod and backstage pod Running, the
  HTTPRoute Accepted, node SG covering the nodePorts, and a port-forward straight to the NGF
  pod's `:443` completed a full TLS 1.3 handshake.
- **Root cause:** the gateway NLB had `load_balancing.cross_zone.enabled = false` (the AWS
  default). An NLB has one frontend IP per AZ subnet; with cross-zone off, each AZ IP only
  routes to targets **in its own AZ**, and the single NGF data-plane pod lives in one AZ — so a
  client that resolved to an AZ IP without a local target (or a frontend in a subnet with no
  registered node) timed out. The listener was correct (`443 TCP → the 30105 target group`),
  targets were healthy, proxy-protocol was off, and the cert was valid — cross-zone was the one
  wrong attribute.
- **Fix [operational]:** enable it live —
  `aws elbv2 modify-load-balancer-attributes … Key=load_balancing.cross_zone.enabled,Value=true`
  — after which all three IPs became reachable.
- **Fix [CD repo]:** durable — add
  `service.beta.kubernetes.io/aws-load-balancer-cross-zone-load-balancing-enabled: "true"` to
  **all four** gateway NLB Services (`gitops/infra/backstage`, `…/keycloak`,
  `…/argocd-gateway`, `gitops/observability/grafana/grafana-gateway` `templates/gateway.yaml`),
  since all four had it off and would hit the same dead-AZ failure. Render-verified on all four.
  **Committed in this session's gateway batch.**

## 10. Backstage edge: ISP CUJO content filter (NOT the cluster)

- **Symptom:** even after #9, the browser still failed. Every TLS client the operator had
  locally — macOS `curl`, `openssl`, and Python — reported a TLS error
  (`tlsv1 alert protocol version` / `WRONG_VERSION_NUMBER` / `ERR_SSL_PROTOCOL_ERROR`), while
  an **in-cluster** modern client (`curlimages/curl`) got **HTTP 200**.
- **Root cause:** a plaintext probe of `http://backstage.staging.freeeasycrypto.com:443`
  returned `HTTP/1.1 302 Found → https://block.charter-prod.hosted.cujo.io/warn.html?...`. The
  operator's **Charter/Spectrum CUJO** security filter (and a filtering path that followed the
  device across Wi-Fi and a hotspot) intercepts `*.staging.freeeasycrypto.com` and injects a
  plaintext block-page redirect — which every TLS client reads as a protocol error. Likely
  trigger: the apex `freeeasycrypto.com` tripping crypto-scam / newly-registered-domain threat
  intel. Two red herrings compounded it: macOS `curl`/`openssl` use **LibreSSL 3.3**, which has
  its own TLS 1.3 client bug that throws the same `protocol version` alert (so the CLI tools
  were never a reliable verdict); and in-cluster curl to the public NLB hostname hairpins and
  is flaky. The service itself is fully healthy (valid production Let's Encrypt cert, DNS → the
  real NLB, in-cluster HTTP 200).
- **Fix:** none in the cluster — this is client/ISP-side. Allowlist
  `*.staging.freeeasycrypto.com` in the Spectrum security app (or reach it from an unfiltered
  network); longer term, a less scam-flagged staging domain or a CUJO de-listing would stop it
  biting the whole team on Spectrum. The NGF logs full of
  `client closed connection while SSL handshaking` from `10.0.x.x` are **benign NLB TCP health
  checks**, not errors — and their total absence of a real completed handshake confirmed the
  browser traffic never reached the cluster.

## 11. auth-service: `CrashLoopBackOff` — app `PORT` vs chart port mismatch

- **Symptom:** `auth-service-…` in `saas-apps` crash-looped. Events:
  `Readiness/Liveness probe failed: Get http://<pod>:8080/healthz/ready: connect: connection
  refused` → `Container … failed liveness probe, will be restarted` → `BackOff`. The app logs
  showed a **clean start**: `Server running on port 3000`, metrics on 4001, then `SIGTERM`
  ~48s later (the liveness kill).
- **Root cause:** `index.js` binds `const PORT = process.env.PORT || 3000`, but **no values
  file sets `PORT`**, so the app bound **3000**. The chart's `containerPort` and both probes
  use `.Values.port` = **8080** (`charts/auth-service`). The probe connected to 8080, found
  nothing listening (the app was on 3000), got `connection refused`, and liveness killed the
  pod every cycle. Declaring `containerPort: 8080` is only metadata — it does not make the app
  listen there.
- **Fix [CD repo]:** make the chart inject `PORT = .Values.port` in
  `charts/auth-service/templates/deployment.yaml` so the app's listen port can never drift from
  the probe/container port, and bump `Chart.yaml` `0.1.12 → 0.1.13` (OCI chart versions are
  immutable, so a bump is required to publish). Render-verified: `env` now carries
  `PORT: "8080"`, `containerPort: 8080`, probes on 8080. Committed as `d841279`. Deploy path:
  pushing `charts/**` to `main` triggers `push-charts.yml` → publishes `auth-service 0.1.13` to
  ECR → ArgoCD's floating `>=0.1.0 <1.0.0` resolves it → the pod restarts with `PORT=8080` →
  probes pass. **Committed (pending push/publish).**
- **Siblings:** all five service charts share the no-`PORT`-env template, but the bug only
  bites where the app's default differs from `.Values.port`. `subscription-service` is **safe**
  (`process.env.PORT || 8081`, matching `.Values.port: 8081`). `agent-service` (8083),
  `usage-service` (8083), and `billing-service` (8082) were not verified locally — each should
  be checked (or given the same `PORT = .Values.port` injection) before the next bring-up.

---

## Appendix: recurring startup loops & how to clear them

Two failure modes recur on almost every bring-up. They are not new bugs — they are
**ordering/cache races** inherent to "ArgoCD + External Secrets + Crossplane pulling OCI
charts from ECR." Both present as apps that sit `Unknown`/`OutOfSync` and *loop* (ArgoCD keeps
retrying against the same gate). Playbook below.

### A. The ECR credential loop — `basic credential not found`

- **What you see:** every microservice Application (`agent/auth/billing/subscription/
  usage-service-staging`) stuck at `SYNC: Unknown` with
  `ComparisonError: ... GET …/v2/helm/<svc>/tags/list: basic credential not found`. Nothing
  deploys because ArgoCD can't even pull the chart.
- **Why it happens / why it loops:** ArgoCD authenticates to the ECR OCI Helm registry with
  the repository Secret `argocd-ecr-helm-repo` (namespace `argocd`, label
  `argocd.argoproj.io/secret-type: repository`). That Secret is **not static** — it is minted
  from a *short-lived* ECR token by an External Secrets `ECRAuthorizationToken` generator
  (`ecr-helm-token`) and refreshed every `refreshInterval` (1h), using the external-secrets
  SA's EKS Pod Identity (needs `ecr:GetAuthorizationToken` + pull on `repository/helm/*`). On a
  fresh/cold cluster the ESO controller/webhook, Pod Identity, or the generator may not be
  ready yet, so the Secret is **absent or stale** → ArgoCD's registry auth fails → every app
  reports `basic credential not found`. ArgoCD then **caches that manifest-generation failure**
  at the repo-server, so even after the Secret appears the apps keep showing the cached error
  and never re-pull — the loop. (Source: `gitops/infra/argocd-ecr-credentials/`.)
- **Resolve — refresh the token, then bust the ArgoCD cache:**
  ```bash
  # 1. Is the credential present, fresh, and labelled as an ArgoCD repo secret?
  kubectl -n argocd get externalsecret argocd-ecr-helm-repo
  kubectl -n argocd get secret argocd-ecr-helm-repo \
    -o jsonpath='{.metadata.labels.argocd\.argoproj\.io/secret-type}{"\n"}'   # want: repository

  # 2. Force the token to re-mint now (don't wait out refreshInterval):
  kubectl -n argocd annotate externalsecret argocd-ecr-helm-repo \
    force-sync="$(date +%s)" --overwrite

  # 3. Clear the cached ComparisonError on the apps (re-queries the OCI tags):
  kubectl -n argocd annotate app \
    agent-service-staging auth-service-staging billing-service-staging \
    subscription-service-staging usage-service-staging \
    argocd.argoproj.io/refresh=hard --overwrite

  # 4. If the cred failure is cached at the repo-server itself, restart it:
  kubectl -n argocd rollout restart deploy argocd-repo-server
  ```
- **If step 1 shows the Secret missing/`SecretSyncError`:** the problem is upstream (ESO
  webhook not up, or Pod Identity/IAM). Confirm `external-secrets` is Healthy and the SA has
  the role; this is the same ESO-readiness chain as the 2026-12-22 webhook incident.

### B. The platform-staging reconcile loop — Crossplane provider gates the sync waves

- **What you see:** `platform-staging` stuck `OutOfSync`/progressing and retrying; downstream
  `billing/usage-service-staging` fail with `failed to discover server resources for group
  version platform.saas.example/v1alpha1` / `Make sure the "AppDatabase" CRD is installed`, and
  `kubectl get crd appdatabases.platform.saas.example` → NotFound. The redis/appcache path
  (`UserGroup/saas-redis`) also won't reconcile.
- **Why it happens / why it loops:** `platform` is ordered by ArgoCD **sync-waves** and ArgoCD
  advances a wave only when every resource in it is **Healthy**:
  - wave **-1**: Crossplane Functions, `DeploymentRuntimeConfig`,
    `Provider/provider-aws-elasticache` (`xpkg.upbound.io/upbound/provider-aws-elasticache:v2.9.4`)
  - wave **0**: the XRDs (`xappdatabases`, `xappcaches`), the Compositions, the `ProviderConfig`
  - wave **1**: the redis-tenant `User`/`UserGroup`

  ArgoCD **health-gates Crossplane `Provider`s**. When `provider-aws-elasticache` is
  `UnhealthyPackageRevision` (a v2 family provider needs a compatible `provider-family-aws` +
  core; a missing/incompatible dep or CRD-ownership conflict leaves the revision unhealthy),
  wave -1 never goes Healthy → ArgoCD **never applies wave 0** → the XRDs are never Established →
  Crossplane never generates the `appdatabases`/`appcaches` CRDs → the DB/cache-backed services
  can't render. Every retry re-hits the same wave -1 gate, so it loops. (Source:
  `platform/providers/provider-aws.yaml`; see 2026-12-22 #8/#12.)
- **Resolve — diagnose the gate, bypass it to unblock, then clear the stuck op:**
  ```bash
  # 1. Confirm it's the wave gate: usually only wave -1 resources are "attempted".
  kubectl -n argocd get app platform-staging \
    -o jsonpath='{range .status.operationState.syncResult.resources[*]}{.name}{" "}{.status}{"\n"}{end}'
  # Why is the provider unhealthy?
  kubectl get provider.pkg.crossplane.io provider-aws-elasticache \
    -o jsonpath='{.status.conditions}{"\n"}'
  kubectl get providerrevision -l pkg.crossplane.io/provider=provider-aws-elasticache \
    -o custom-columns=NAME:.metadata.name,HEALTHY:'.status.conditions[?(@.type=="Healthy")].status',REASON:'.status.conditions[?(@.type=="Healthy")].reason'

  # 2. Bypass the wave gate: apply the wave-0 XRDs + Compositions DIRECTLY so Crossplane
  #    generates the CRDs independent of the stuck Provider.
  kubectl apply --server-side --force-conflicts \
    -f platform/xrds/appdatabase.yaml -f platform/xrds/appcache.yaml
  kubectl apply --server-side --force-conflicts \
    -f platform/compositions/appdatabase-postgres.yaml -f platform/compositions/appcache.yaml
  kubectl get crd appdatabases.platform.saas.example appcaches.platform.saas.example

  # 3. Clear a stuck/stale ArgoCD operation (an op left "Running" blocks selfHeal), then
  #    refresh the downstream apps so they re-render against the now-present CRDs.
  kubectl -n argocd patch app platform-staging --type merge -p '{"operation": null}'
  kubectl -n argocd annotate app billing-service-staging usage-service-staging \
    argocd.argoproj.io/refresh=hard --overwrite
  ```
- **Durable:** this only unblocks the downstream — the real fix is getting
  `provider-aws-elasticache` **Healthy** (right `provider-family-aws`/core versions, no
  CRD-ownership conflict). Until then platform stays OutOfSync and the whole wave-0/1 chain
  (XRDs, ProviderConfig, redis `User`/`UserGroup` — see #1's `policy.resolve: Always`) relies on
  the manual bypass above.

### General: clearing a stuck ArgoCD sync (applies to any app, incl. Backstage #8)

```bash
# A sync wedged on a hook batch or a left-over operation blocks selfHeal. Clear the op:
kubectl -n argocd patch app <app>-staging --type merge -p '{"operation": null}'
# Then re-drive it:
kubectl -n argocd annotate app <app>-staging argocd.argoproj.io/refresh=hard --overwrite
# Inspect what it's wedged on:
kubectl -n argocd get app <app>-staging \
  -o jsonpath='{.status.operationState.phase}{" | "}{.status.operationState.message}{"\n"}'
```
