# Staging bring-up incident — 2026-12-22

A sequential log of the staging (EKS `saas-eks-test`) firefight on 2026-12-22, continuing
from the 2026-12-11 writeup. This session began on the *live* cluster chasing why every
microservice Application sat at `Unknown` sync with `basic credential not found`, uncovered a
cluster-wide admission-webhook outage, then — after a **full teardown + re-provision** —
worked the fresh cluster back up through a chain of ordering/health-gate failures. Entries are
roughly in the order encountered. Fixes are tagged **[CD repo]** (this repo), **[infra]**
(`saas-services-infra`, Terraform), **[service]** (a microservice repo), or **[operational]**
(a one-off cluster/AWS action). Follows the 2026-12-11 incident format.

Starting state: the cluster was **live**. Partway through, the environment was torn down
(`terragrunt destroy`) and re-provisioned from `main`, so later entries are fresh-bring-up
diagnoses. Config fixes are validated by `helm template` render; where a fix had to land
immediately it is paired with an **[operational]** live hot-patch of the same value.

## Cross-cutting root causes

Almost every failure traces to a handful of themes:

1. **One broken admission webhook can take out an entire resource kind cluster-wide.** The
   AWS Load Balancer Controller's mutating webhook (`mservice.elbv2.k8s.aws`) intercepts
   *every* `v1/Service` create. When its serving cert and the webhook `caBundle` drifted
   apart, every Service create failed TLS verify — including the External Secrets webhook's
   own Service, which then could not be created, which blocked `ExternalSecret` admission,
   which blocked the ECR repo credential, which left every microservice app unable to pull
   its chart (#1–#3).
2. **ArgoCD advances sync waves only when the current wave is Healthy — an unhealthy
   health-gated resource stalls everything behind it.** A Crossplane `Provider` stuck
   `UnhealthyPackageRevision` in platform's wave `-1` meant ArgoCD never applied the wave-`0`
   XRDs, so the `AppDatabase` CRD was never generated and the DB-backed services could not
   render (#8).
3. **Helm cert generation is non-deterministic under ArgoCD.** `genSignedCert` mints a fresh
   CA on every repo-server render (cluster `lookup` returns nothing there), so a chart that
   stores both the webhook `caBundle` and the serving Secret from "the current render" drifts
   the moment the two are written from different renders (#2).
4. **Two ArgoCD Applications owning one set of Kubernetes resources clobber each other.**
   Staging runs `observability = ["elk","grafana"]`, so both the elk and grafana stacks
   deployed an `otel-collector` into `monitoring` with identical resource names and
   incompatible images/configs — the pod crash-looped on a config/image mismatch (#9).
5. **Secrets Manager is read-after-write eventually consistent, and deleted secrets linger.**
   A create-then-read in the same Terraform apply raced (#6); a teardown left an orphaned
   Cilium-created security group pinning the VPC (#5).

---

## 1. Every microservice Application: `basic credential not found`

- **Symptom:** `agent/auth/billing/subscription/usage-service-staging` all at `SYNC: Unknown`
  with `ComparisonError: ... unable to get tags: GET .../v2/helm/<svc>/tags/list: basic
  credential not found`.
- **Root cause:** ArgoCD had no repository credential for the ECR OCI registry. That
  credential is minted by the `argocd-ecr-helm-repo` `ExternalSecret`, which never
  materialised — see #2/#3. Downstream symptom, not a root.
- **Fix [operational]:** once the chain below was cleared, a hard refresh re-queried the tags
  with the now-present credential. **Resolved** via #2/#3.
  ```bash
  kubectl -n argocd annotate app agent-service-staging subscription-service-staging \
    usage-service-staging argocd.argoproj.io/refresh=hard --overwrite
  ```

## 2. AWS Load Balancer Controller webhook: x509 cert drift (cluster-wide Service outage)

- **Symptom:** `external-secrets-staging` sync failed: `failed calling webhook
  "mservice.elbv2.k8s.aws": ... tls: failed to verify certificate: x509: certificate signed
  by unknown authority`. Creating *any* Service failed.
- **Root cause:** the webhook `caBundle` and the controller's serving Secret
  (`aws-load-balancer-tls`) were signed by **different** CAs — same CN, different serials
  (`5921…` vs `3C3D…`). The chart generates these with Helm `genSignedCert`, which under
  ArgoCD re-mints a CA on every render, so the `caBundle` (one render) and the Secret
  (another render) drifted. The Service-mutating webhook then rejected every Service create.
- **Fix [operational]:** realign the live `caBundle` to the CA in the serving Secret, then
  restart the controller so it serves a matching cert.
  ```bash
  CA=$(kubectl -n kube-system get secret aws-load-balancer-tls -o jsonpath='{.data.ca\.crt}')
  [ -z "$CA" ] && CA=$(kubectl -n kube-system get secret aws-load-balancer-tls -o jsonpath='{.data.tls\.crt}')
  for WH in mutatingwebhookconfiguration validatingwebhookconfiguration; do
    kubectl get $WH aws-load-balancer-webhook -o json \
      | jq --arg ca "$CA" '.webhooks |= map(.clientConfig.caBundle = $ca)' | kubectl replace -f -
  done
  kubectl -n kube-system rollout restart deploy aws-load-balancer-controller
  ```
- **Fix [CD repo]:** durable — `gitops/infra/aws-lb-controller/values.yaml` set
  `enableCertManager: true` so cert-manager issues the serving cert and its cainjector keeps
  the `caBundle` in lock-step (auto-rotating), eliminating the drift. Verified by
  `helm template` (2 Issuers + 2 Certificates render, both webhook configs carry
  `cert-manager.io/inject-ca-from`, zero hardcoded `caBundle`) and validated on the fresh
  cluster (`aws-lb-controller-staging` Healthy, both Certificates `Ready=True`, `caBundle`
  injected). **Committed + pushed** (`635ece1`).

## 3. External Secrets webhook Service never created

- **Symptom:** `kubectl -n external-secrets get svc` → `No resources found`; the ESO webhook
  pod and Deployment were Running, but the `external-secrets-staging-webhook` Service was
  missing, so `ExternalSecret`/`ClusterSecretStore` admission failed `service ... not found`.
- **Root cause:** the Service create was blocked by #2 (the LB-controller webhook rejected
  all Service creates). Pure downstream.
- **Fix:** resolved automatically once #2 was fixed and the app re-synced. **Resolved** via #2.

## 4. (durable) cert-manager for the LB-controller webhook

- Captured as the durable half of #2. See the **[CD repo]** fix there (`enableCertManager`).

## 5. Teardown: `DeleteVpc … DependencyViolation`

- **Symptom:** `terragrunt destroy` on `live/test/00-network` failed:
  `deleting EC2 VPC (vpc-…): DependencyViolation: has dependencies and cannot be deleted`.
- **Root cause:** a Cilium-created security group `k8s-traffic-saasekstest-…` — not in
  Terraform state — remained after the cluster was destroyed and pinned the VPC. (No LBs/ENIs
  /endpoints were left; NAT gateways were already deleted.)
- **Fix [operational]:** delete the orphaned SG, then re-run the destroy. The pre-teardown
  `scripts/teardown.sh` is meant to delete K8s-created AWS resources first and was skipped.
  ```bash
  aws ec2 delete-security-group --region us-east-1 --group-id sg-0bda36f732e17247a
  terragrunt destroy -auto-approve --terragrunt-working-dir live/test/00-network
  ```

## 6. billing-service apply: `reading Secrets Manager Secret … couldn't find resource`

- **Symptom:** `make svc-apply-all` — 7/8 units applied; `billing-service` failed reading
  `saas/billing-service-0VsEVN` with `couldn't find resource`.
- **Root cause:** **not** stale state — Secrets Manager read-after-create eventual
  consistency. Terraform created the secret (`CreatedDate` 15:49:17) and read it back ~2s
  later (15:49:19) before AWS propagated it.
- **Fix [operational]:** re-run the apply; the secret was consistent on retry. If it recurs
  deterministically, add a `depends_on` / drop the data-source re-read in `billing-service/main.tf`.
  **Resolved** on re-apply.

## 7. Service apps held a cached `ComparisonError` after the credential was fixed

- **Symptom:** after #1–#3, 3 of 5 service apps still showed `basic credential not found`.
- **Root cause:** ArgoCD cached the manifest-generation failure from before the repo
  credential existed. Benign staleness.
- **Fix [operational]:** `argocd.argoproj.io/refresh=hard` forced repo-server to re-query the
  OCI tags; fall back to `kubectl -n argocd rollout restart deploy argocd-repo-server` if the
  cred failure is cached at the repo-server. **Resolved.**

## 8. `AppDatabase` CRD never created → billing/usage blocked

- **Symptom:** `billing/usage-service-staging` sync failed: `failed to discover server
  resources for group version platform.saas.example/v1alpha1` / `Make sure the "AppDatabase"
  CRD is installed`. `kubectl get crd appdatabases.platform.saas.example` → NotFound.
- **Root cause:** an **intra-Application sync-wave health gate**, not retry-looping and not a
  cross-appset wave. Platform's own `argocd.argoproj.io/sync-wave` ordering:
  - wave **-1**: Crossplane Functions, `DeploymentRuntimeConfig`, `Provider/provider-aws-elasticache`
  - wave **0** (default): `CompositeResourceDefinition/xappdatabases` + `xappcaches`, the
    Compositions, `ProviderConfig/aws-elasticache`
  - wave **1**: redis-tenant `User`/`UserGroup`

  ArgoCD applies a wave, then **waits for every resource in it to be Healthy before applying
  the next wave**. `Provider/provider-aws-elasticache` (wave -1) was stuck
  `UnhealthyPackageRevision`, and ArgoCD health-gates Crossplane `Provider`s — so wave -1
  never went Healthy, ArgoCD never advanced to wave 0, and the XRDs were never applied
  (Crossplane generates the `appdatabases…` CRD only once the XRD is Established). The
  `syncResult` confirmed it: only wave-`-1` resources appeared as *attempted* (Functions
  Succeeded, Provider Failed); the XRDs/Compositions/ProviderConfig/User/UserGroup were in
  `notSynced` and never attempted. The retry loop (#4, #5…) is a symptom — each retry
  re-hits the same wave -1 gate.
- **Fix [operational]:** apply the wave-0 XRD + Composition directly, bypassing ArgoCD's wave
  sequencing, so Crossplane generates the CRD independent of the stuck Provider.
  ```bash
  kubectl apply --server-side --force-conflicts -f platform/xrds/appdatabase.yaml
  kubectl apply --server-side --force-conflicts -f platform/compositions/appdatabase-postgres.yaml
  kubectl get crd appdatabases.platform.saas.example
  kubectl -n argocd annotate app billing-service-staging usage-service-staging \
    argocd.argoproj.io/refresh=hard --overwrite
  ```
- **Open:** the deeper root — *why* `provider-aws-elasticache` (`v2.9.4`) is
  `UnhealthyPackageRevision` — is unresolved (likely a `provider-family-aws` dependency /
  version or CRD-ownership issue; needs the `ProviderRevision` condition). Until the Provider
  is Healthy, platform stays OutOfSync and the redis/appcache path (`UserGroup/saas-redis`,
  which also fails `userIdsSelector: field not declared in schema` because the provider CRDs
  aren't properly installed) will not reconcile.

## 9. otel-collector `CrashLoopBackOff` → OTLP `NoRouteToHost` for all services

- **Symptom:** `agent-service` (and all services) logged
  `NoRouteToHostException: Host is unreachable` to `otel-collector…:4318`. The Cilium egress
  rule to `monitoring/otel-collector:4318` was present and correct, but
  `kubectl -n monitoring get endpoints otel-collector` was **empty** — the collector pod was
  `CrashLoopBackOff` with a second pod stuck `Terminating`.
- **Root cause:** staging runs `observability = ["elk","grafana"]`
  (`live/test/env.hcl`), so **both** the elk and grafana observability stacks deployed an
  `otel-collector` into `monitoring` — the `observability` ApplicationSet gives the two
  Applications distinct *names* (`otel-collector-elk` / `otel-collector-grafana`) but their
  charts create **identical** `Deployment`/`Service`/`ConfigMap/otel-collector`. The two apps
  clobbered each other: the ADOT image (grafana) ended up with the contrib/`opensearch`
  config (elk) it rejects as `unknown type` → crash loop. (Four `SharedResourceWarning`s on
  the shared Deployment/Service/ConfigMap/ServiceAccount.)
- **Fix [CD repo]:** keep the **elk/contrib** collector as the primary `otel-collector` (it is
  a superset — exports metrics→Prometheus, traces→X-Ray+OpenSearch, logs→OpenSearch — so
  services keep their existing endpoint, egress rule, and the Pod-Identity-bound
  `otel-collector` ServiceAccount unchanged), and rename the grafana/ADOT collector's
  `Deployment`/`Service`/`ConfigMap` + labels/selectors to `otel-collector-grafana` so the two
  no longer collide. The shared `otel-collector` ServiceAccount is still declared by both
  (identical, co-owned — keeps Pod Identity working in grafana-only envs too). Verified both
  charts render with distinct, non-colliding resource names and the grafana pod still mounts
  its renamed ConfigMap and uses the shared SA. The kustomize post-renderer only adds
  `commonLabels`, so the rename is safe. **Not committed** (staged in working tree for review).
- **Follow-up:** one benign `SharedResourceWarning` remains on the shared SA; the fully-clean
  version is a per-collector SA + an infra Pod Identity association for each — deferred.

## 10. subscription-service: Kafka broker port `NaN` (open)

- **Symptom:** process exits with `KafkaJSNonRetriableError … KafkaJSConnectionError: Failed
  to connect: Port should be >= 0 and < 65536. Received type number (NaN)`, broker
  `b-1.saasmsk.…kafka.us-east-1.amazonaws.com:NaN`.
- **Root cause (suspected):** the broker string is passed to kafkajs with the hostname but no
  `:9098` port (MSK SASL/IAM), so the port parses to `NaN`. The Cilium egress rule to
  `*.kafka.*.amazonaws.com:9098` is present, so this is a config/wiring bug, not network.
- **Open:** confirm the `KAFKA`/`BROKER` env the pod receives vs the contract's
  `bootstrap_brokers_sasl_iam`; fix the values/app wiring so the broker carries its port.

## 11. billing-service: Redis connection timeout / `<unresolved>` (open)

- **Symptom:** `io.lettuce.core.RedisConnectionException: Unable to connect to
  master.saas-redis.feqfz5.use1.cache.amazonaws.com/<unresolved>:6379` →
  `RedisCommandTimeoutException: Connection initialization timed out after 1 minute`.
- **Root cause (suspected):** the endpoint is valid and `available` in AWS, and the Cilium
  egress/DNS rules (DNS `matchPattern: '*'`, `*.cache.amazonaws.com:6379`) are present — so
  the likely cause is TLS/AUTH (in-transit encryption or RBAC auth the client isn't using) or
  the broken elasticache RBAC-user path from #8. Not a policy gap.
- **Open:** confirm from a non-crashing pod whether DNS resolves and whether the cluster
  requires TLS/AUTH; tie off against #8's Provider fix if RBAC auth is required.

## 12. `provider-aws-elasticache` `UnhealthyPackageRevision` (open — root of #8)

- **Symptom:** `platform-staging` `syncResult`:
  `Provider/provider-aws-elasticache [SyncedFailed]: ActivePackageRevision
  UnhealthyPackageRevision`.
- **Root cause:** unresolved. The package is
  `xpkg.upbound.io/upbound/provider-aws-elasticache:v2.9.4` (Upbound family provider); a v2
  family provider needs a compatible `provider-family-aws` and Crossplane core — a missing/
  incompatible dependency or a CRD-ownership conflict leaves the revision unhealthy.
- **Open:** read the `ProviderRevision` condition + the controller pod state in
  `crossplane-system` to pin it; this is the gate behind #8 and the redis/appcache path.
