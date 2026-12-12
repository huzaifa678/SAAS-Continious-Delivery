# Staging bring-up incident — 2026-12-11

A sequential log of the service-startup / DB-connection / DNS / telemetry work done on the
`staging` (EKS `saas-eks-test`) environment, continuing directly from the 2026-11-06
writeup. That session made the control plane, DB tier, gateways and Crossplane composition
*correct for the next provision*; this one is the first against a **live** cluster — an
error sweep after everything came up. Crossplane could reach RDS but every `AppDatabase`
sat un-Ready, three services crash-looped at startup for unrelated reasons, the fixed
images weren't deploying, external-dns published nothing, and the OTLP exporters all failed
to reach the collector. Entries are roughly in the order they were encountered. Fixes are
tagged **[CD repo]** (this repo), **[infra]** (`saas-services-infra`, Terraform),
**[service]** (an individual microservice repo), or **[operational]** (a one-off
cluster/AWS action). Follows the 2026-11-06 incident format.

Starting state: the cluster was **live** this time, so most entries are live diagnoses.
Config fixes are validated by `helm template` / `terraform fmt` / `tsc` / `prisma validate`
render and paired, where the fix had to land immediately, with an **[operational]** live
hot-patch of the same value in the cluster / Secrets Manager.

## Cross-cutting root causes

Almost every failure in this session traces to a handful of themes:

1. **The RDS connection secret carried `host:port` where a host-only field was expected.**
   `modules/rds` wrote the secret's `endpoint` as `db_instance_endpoint` (i.e. `host:5432`).
   Crossplane `provider-sql`'s `PostgreSQLConnectionSecret` treats `endpoint` as the
   hostname and appends the port itself, so it tried to resolve `host:5432` as a DNS name
   and failed `no such host` — blocking every `AppDatabase` (billing/usage/airflow) (#5).
2. **RDS-generated passwords can contain URL-reserved characters, interpolated raw into a
   connection URL.** `random_password` used `override_special = "!#$&*"`; a `#` in the
   password, dropped unencoded into `postgresql://user:PASS@host/db`, is read as the start
   of a URL *fragment*, so the parser mis-reads the authority and rejects the string with
   Prisma `P1013: invalid port number` (#6).
3. **A failed sync hook pins the Argo operation to the revision it was launched for.** While
   the migrate hook kept failing, the operation retried that *old* revision and suppressed
   auto-sync, so the newly-promoted image (carrying the fix) never deployed until the stuck
   op was cleared (#7).
4. **Cilium default-deny egress allow-listed the data stores but not the in-cluster OTLP
   collector.** DNS resolution was permitted (`dnsMatchPatterns: ["*"]`) but no L3/L4 rule
   opened `monitoring/otel-collector:4318`, so every telemetry push was dropped and the
   exporter saw `EHOSTUNREACH` → `NoRouteToHostException` (#10).
5. **A hand-reconstructed migration drifted from the migration timeline.** Rebuilding the
   initial `subscriptions` table from the *current* entity reintroduced a `version` column
   that a later, dedicated migration already owns, so the two collided (#2).

---

## 1. `subscriptions` initial migration never created the table

- **Symptom:** the subscription migrate Job failed with `relation "subscriptions" does not
  exist` on the first `CREATE INDEX` of `CreateSubscriptionsTable1776322948831`.
- **Root cause:** the migration as shipped contained only the index DDL — the
  `CREATE TABLE` (and its enum type) was never written, so `migration:run` indexed a table
  that did not exist.
- **Fix [service]:** `subscription-service` — add `CREATE TYPE
  subscriptions_status_enum` + `CREATE TABLE "subscriptions"` (reconstructed from
  `SubscriptionOrmEntity`, `gen_random_uuid()` as a PG13+ core default) ahead of the
  existing indexes; mirror the drops in `down()`. Verified `tsc --noEmit` clean.
  **Committed + pushed** (`af19df9`).

## 2. `version` column added by two migrations

- **Symptom:** after #1 the table created, then `AddSubscriptionVersionColumn1777400000000`
  failed with `column "version" of relation "subscriptions" already exists`.
- **Root cause:** the reconstruction in #1 was built from the current entity, which has the
  optimistic-lock `version` column — but that column is owned by the later dedicated
  migration. Both now tried to add it.
- **Fix [service]:** `subscription-service` — drop `version` from
  `CreateSubscriptionsTable` (restoring the pre-version timeline) and make
  `AddSubscriptionVersionColumn` use `ADD COLUMN IF NOT EXISTS` so it is a no-op on the
  staging table the bad image already created and still correct on a fresh DB. Verified
  `tsc --noEmit` clean. **Committed** (`bfe57c0`, not yet pushed).

## 3. auth-service — Prisma engine / bcrypt libc mismatch

- **Symptom:** the auth migrate Job failed with `Can't write to
  /app/node_modules/.pnpm/@prisma+engines@.../@prisma/engines ... make sure you install
  prisma with the right permissions`.
- **Root cause:** the deps/build stages ran on glibc (`node:22`) while the runtime is musl
  (`node:22-alpine`). The baked Prisma schema engine and bcrypt were glibc builds; at
  runtime Prisma tried to download the musl engine into a root-owned `node_modules` as
  UID 10001 with no egress, and failed.
- **Fix [service]:** `auth-service` — build the deps/build stages on the same pinned alpine
  image as the runtime (`apk add openssl python3 make g++` for the bcrypt compile and
  Prisma), and add `binaryTargets = ["native", "linux-musl-openssl-3.0.x"]` to the Prisma
  generator. Verified `prisma validate`. **Committed + pushed** (`70d3141`).

## 4. agent-service — Spring Boot / Spring Cloud compatibility verifier abort

- **Symptom:** startup aborted with `Spring Boot [4.1.0] is not compatible with this Spring
  Cloud release train`.
- **Root cause:** the compatibility verifier was disabled in `application-test.properties`
  but not in the main `application.properties`, and the Gradle Boot plugin was pinned to
  `4.2.0` while `ext` declared `springBootVersion 4.1.0` / `springCloudVersion 2025.1.0`.
- **Fix [service]:** `agent-service` — pin the Boot plugin to `4.1.0` and set
  `spring.cloud.compatibility-verifier.enabled=false` in the main properties (matching the
  test profile). **Committed + pushed** (`4826fce`).

## 5. Crossplane provider-sql — `no such host` for every AppDatabase

- **Symptom:** `kubectl get appdatabase -A` showed all claims `Synced=True Ready=False`
  ("waiting for composite"), and every `provider-sql` managed resource (`Role`, `Database`,
  `Grant`, `Extension`) was `READY=False` with a blank `SYNCED`. The MR events read
  `cannot select role: dial tcp: lookup
  saas-billing-db.<...>.rds.amazonaws.com:5432: no such host`. `function-appdatabase` was
  Healthy and composing correctly; the AWS provider (elasticache) was Ready — only
  `provider-sql` was stuck.
- **Root cause:** the `ProviderConfig` reads its admin connection from the RDS custom secret
  (`saas-<svc>-db-secret`), whose `endpoint` field is `module.db.db_instance_endpoint` —
  i.e. `host:5432`. `provider-sql`'s `PostgreSQLConnectionSecret` treats `endpoint` as the
  **hostname** and appends the port itself, so it resolved `host:5432:5432` → looked up
  `host:5432` as a DNS name → `no such host`. With no admin connection, no DB/role was ever
  created and no `*-db` connection secret was written, so the claims never went Ready.
- **Fix [infra]:** `modules/rds/main.tf` — store the secret's `endpoint` host-only
  (`split(":", module.db.db_instance_endpoint)[0]`). All consumers are compatible: the app
  URLs default to 5432 when the port is absent, and subscription already did
  `split(":", endpoint)[0]`. `terraform fmt` clean. **Written** (not committed).
- **Fix [operational]:** stripped the trailing `:5432` from the live `endpoint` field in
  each `saas-<svc>-db-secret` in Secrets Manager and forced an ESO re-sync; the MRs went
  `Ready` and the connection secrets were written.

```bash
# Strip ":5432" from the endpoint of every RDS admin secret in Secrets Manager.
for s in billing usage airflow subscription agent auth; do
  sec="saas-${s}-db-secret"
  new=$(aws secretsmanager get-secret-value --secret-id "$sec" --query SecretString --output text \
        | jq -c '.endpoint |= sub(":5432$"; "")')
  aws secretsmanager put-secret-value --secret-id "$sec" --secret-string "$new"
done
# Force External Secrets to re-pull (target the ES/namespace that feeds the ProviderConfig):
kubectl -n crossplane-system annotate externalsecret --all force-sync="$(date +%s)" --overwrite
# Verify the provider-sql managed resources reconcile to Ready:
kubectl get managed -o wide | grep -iE 'database|role|grant|extension'
```

## 6. auth-service — `DATABASE_URL` `P1013: invalid port number`

- **Symptom:** the auth migrate Job (now reaching Prisma after #3) failed with `Error: P1013:
  The provided database string is invalid. invalid port number in database URL.`
- **Root cause:** the RDS master password contained a `#`
  (`random_password override_special = "!#$&*"`). The `saas/auth-service` secret builds
  `DATABASE_URL = postgresql://user:PASS@host/db?sslmode=require` by interpolating the
  password **raw**; the `#` starts a URL fragment, so the parser read the authority as
  `user:<pass-prefix>` and tried to parse `<pass-prefix>` as the port. (`billing/subscription
  /agent` pass the password as a separate field, so they were unaffected — billing's URL was
  valid.)
- **Fix [infra]:** `auth-service/main.tf` and `usage-service/main.tf` (the two services that
  embed the password in a URL) — percent-encode the password before interpolation
  (`replace(replace(local.db.password, "#", "%23"), "&", "%26")`, covering every URL-unsafe
  char `override_special` can emit). `terraform fmt` clean. **Written** (not committed). A
  harder-edged alternative — tightening `override_special` to a URL-safe set — was rejected
  because it rotates every DB master password on apply.
- **Fix [operational]:** percent-encoded the `#` in the live `saas/auth-service`
  `DATABASE_URL` in Secrets Manager and forced an ESO re-sync.

```bash
# Percent-encode the reserved chars in the live URL, then re-sync ESO.
# (In practice only the password segment carries '#'/'&', so a whole-string gsub is safe.)
sec="saas/auth-service"
new=$(aws secretsmanager get-secret-value --secret-id "$sec" --query SecretString --output text \
      | jq -c '.DATABASE_URL |= (gsub("#";"%23") | gsub("&";"%26"))')
aws secretsmanager put-secret-value --secret-id "$sec" --secret-string "$new"
kubectl -n saas-apps annotate externalsecret auth-service force-sync="$(date +%s)" --overwrite
# Re-run the migrate job (see #7) so Prisma picks up the corrected URL.
```

## 7. Fixed images not deploying — stuck sync operation

- **Symptom:** after the #1–#4 fixes were pushed and the CD pipeline promoted the new image
  tags into gitops, the migrate Jobs were still running the **pre-fix** image SHAs and
  re-failing with the old errors.
- **Root cause:** the failing Sync hook left the Argo sync *operation* retrying the revision
  it was originally launched for, which suppresses auto-sync to the newly-promoted revision —
  so the fixed image never got picked up.
- **Fix [operational]:** clear the stuck operation (`argocd app terminate-op`, or
  `kubectl patch application … --type json -p '[{"op":"remove","path":"/operation"}]'`),
  delete the stale `*-db-migrate` hook Job (`hook-delete-policy: BeforeHookCreation`
  recreates it), and hard-refresh the Application so it syncs to the new tag. Confirmed the
  migrate Job image flipped to the fix SHAs.

```bash
app=auth-service     # argocd Application name
ns=saas-apps         # workload namespace
# 1) clear the stuck sync operation (unblocks auto-sync to the promoted revision)
kubectl -n argocd patch application "$app" --type=json -p='[{"op":"remove","path":"/operation"}]'
# 2) delete the stale migrate hook Job — BeforeHookCreation recreates it on next sync
kubectl -n "$ns" delete job "${app}-db-migrate" --ignore-not-found
# 3) hard-refresh so Argo re-reads gitops and syncs to the new image tag
kubectl -n argocd annotate application "$app" argocd.argoproj.io/refresh=hard --overwrite
# verify the migrate Job now runs the fixed SHA:
kubectl -n "$ns" get job "${app}-db-migrate" -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
```

## 8. airflow — metadata DB never migrated

- **Symptom:** the scheduler's `wait-for-airflow-migrations` initContainer timed out with
  `There are still unapplied migrations after 60 seconds. MigrationHead(s) in DB: set() |
  Migration Head(s) in Source Code: {'d2f4e1b3c5a7'}`.
- **Root cause:** `wait-for-airflow-migrations` only *waits* — it is not the migrator. The
  schema is created by the separate `migrateDatabaseJob` (`airflow db migrate`), which ran
  before `airflow-db` was provisioned (see #5) and did not retry, so `alembic_version` was
  empty and the initContainer blocked forever. Airflow reads the connection from the `dsn`
  key of the Crossplane-written `airflow-db` secret
  (`AIRFLOW__DATABASE__SQL_ALCHEMY_CONN`).
- **Fix [operational]:** once provider-sql (#5) created the DB, re-run the migration — either
  re-sync the airflow Application so Argo re-runs the migrate hook, or run `airflow db
  migrate` in a one-off pod using the scheduler image and the `airflow-db` `dsn`.

```bash
# Option A — let Argo re-run the migrateDatabaseJob hook:
kubectl -n argocd annotate application airflow argocd.argoproj.io/refresh=hard --overwrite
# Option B — run the migration directly in a scheduler pod
# (reads AIRFLOW__DATABASE__SQL_ALCHEMY_CONN from the airflow-db 'dsn' key):
kubectl -n airflow exec deploy/airflow-scheduler -- airflow db migrate
# verify the heads are applied (should no longer print an empty set):
kubectl -n airflow exec deploy/airflow-scheduler -- airflow db check-migrations
```

## 9. external-dns — no records created

- **Symptom:** external-dns logged `All records are already up to date` and created no
  Route53 records for the staging hosts. The four UI `HTTPRoute`s carry
  `external-dns.alpha.kubernetes.io/controller: "none"`; the Gateways' `.status.addresses`
  are ClusterIPs (`172.20.x.x`).
- **Root cause (UI hosts — by design, not a bug):** per the 2026-11-06 rework, DNS is *not*
  published from the HTTPRoute/Gateway (hence `controller: none`, so the internal address
  isn't used). It is published by the `service` source from each per-gateway
  `nginx-gateway-lb` **LoadBalancer** Service, whose NLB hostname the AWS Load Balancer
  Controller (`aws-load-balancer-type: external`) writes into `.status.loadBalancer`.
  Records therefore appear only once those NLBs provision; "all up to date" + nothing
  created means the `nginx-gateway-lb` Services have no external hostname yet.
- **Root cause (api host — a real gap):** `saas-chart` was never migrated to this pattern.
  Its Gateway still uses the abandoned `external-dns.alpha.kubernetes.io/target` annotation
  gated on `.Values.gateway.nlbTarget` (unset → no annotation → no record) and has **no**
  `nginx-gateway-lb` Service, so `api.freeeasycrypto.com` cannot resolve.
- **Status: diagnosed.** UI-host fix is operational — check the AWS LB Controller is healthy
  and the public subnets carry `kubernetes.io/role/elb=1`, so the `nginx-gateway-lb` NLBs
  provision and external-dns publishes the CNAMEs. api-host fix (migrate `saas-chart` to the
  `nginx-gateway-lb` Service pattern) is **pending**.

## 10. agent-service — OTLP export `NoRouteToHostException`

- **Symptom:** `java.net.NoRouteToHostException: Host is unreachable` from the OTLP exporter
  to `otel-collector.monitoring.svc.cluster.local:4318`.
- **Root cause:** the service's Cilium egress policy (`<svc>-egress`, default-deny) allowed
  DNS, `*.rds.amazonaws.com:5432`, Kafka `:9098` and Redis `:6379` — but had **no** rule for
  the in-cluster collector. DNS resolved (`dnsMatchPatterns: ["*"]`), so the name turned
  into a ClusterIP, then Cilium dropped the connection and returned `EHOSTUNREACH` — hence
  `NoRouteToHost`, not `UnknownHost`. The endpoint config itself (`values-staging.yaml`
  overriding the `localhost:43180` default to the collector) was correct.
- **Fix [CD repo]:** `charts/agent-service/templates/security.yaml` — add an egress
  `toEndpoints` rule to `monitoring/otel-collector` (pod label `app: otel-collector`) on
  `4318` (HTTP) and `4317` (gRPC); bump `charts/agent-service/Chart.yaml` `0.1.10 → 0.1.11`
  (OCI charts in ECR are immutable; the appset `targetRevision: ">=0.1.0 <1.0.0"`
  auto-selects the new version). `helm template` render-verified. **Written** (not
  committed).
- **Also fixed [CD repo]:** the same rule + Chart.yaml bump were applied to the `billing`
  (`0.1.10 → 0.1.11`), `auth`, `subscription` and `usage` (`0.1.11 → 0.1.12`) charts — they
  share the identical egress policy and all push OTLP. `helm template` render-verified for
  all five.
- **To confirm it is the *whole* fix:** the rule is provably *necessary* (default-deny
  egress had no collector entry), but `EHOSTUNREACH` can also mean the `otel-collector`
  Service has no ready endpoints. Confirm the drop reason with
  `hubble observe --to-namespace monitoring --verdict DROPPED` (expect `Policy denied`) and
  `kubectl -n monitoring get endpoints otel-collector`.

## 11. subscription-service — opossum ESM/CJS interop crash

- **Symptom:** after migrations succeeded the app crashed at startup with `TypeError:
  opossum_1.default is not a constructor` at `CircuitBreakerService.create`.
- **Root cause:** `circuit-breaker.service.ts` does `import CircuitBreaker from 'opossum'`
  (a default import) while `tsconfig.json` has `esModuleInterop: false` with `module:
  nodenext`. `opossum` is a CommonJS module whose `module.exports` **is** the constructor,
  so without the interop helper `opossum_1.default` is `undefined` at runtime → `new
  undefined()`.
- **Fix [service]:** `subscription-service` — enable `esModuleInterop: true` in
  `tsconfig.json` (aligning it with `tsconfig.jest.json`, which already had it) so TS emits
  the `__importDefault` helper and the CJS default import resolves. This is the idiomatic,
  codebase-wide fix for every CJS default import, not a per-file `import = require` patch.
  Verified `tsc --noEmit` clean on both `tsconfig.json` and `tsconfig.build.json`.
  **Written** (not committed).

## 12. CUE schema regression — `make vet` rejected `lifecycle` / `pdb` on every service

- **Symptom:** `make check-schema` reported `values.schema.json ... out of sync with
  schemas/service`; after `make schema` regenerated the JSON, `make vet` failed for all 15
  service×env combinations with `lifecycle: field not allowed` and `pdb: field not allowed`.
- **Root cause:** the CUE source of truth (`schemas/service/values.cue`) had lost its
  `#Lifecycle` and `#Pdb` definitions, while the committed `values.schema.json` files still
  carried them. `#Values` is a closed CUE struct, so the two top-level keys — which every
  chart's `values*.yaml` sets and which `deployment.yaml` (`lifecycle`) and `pdb.yaml`
  (`pdb`) both consume — were rejected. `make schema` then regenerated JSON *without* the
  fields, clobbering the correct committed copy; `make vet` (CUE-based) failed outright.
  Not caused by the egress edits — schema generation reads CUE, not templates.
- **Fix [CD repo]:** restore `#Lifecycle` (`preStopSleepSeconds >=0`,
  `terminationGracePeriodSeconds >0`) and `#Pdb` (`enabled bool`,
  `minAvailable`/`maxUnavailable int|string`) to `values.cue` and wire them into `#Values`
  as optional, matching the definitions the committed JSON already advertised (prod overlays
  use `pdb.maxUnavailable: 0`). Regenerated: `make vet` 15/15 OK, `make check-schema` in
  sync. **Written** (not committed).

## 13. dev/prod parity — the staging OTLP + DNS fixes were staging-only

- **Symptom:** an audit after the staging work found the OTLP fixes only reached staging.
  Infra fixes were fine — `modules/rds` (endpoint host-only) and the `usage-service`
  DATABASE_URL encoding are *shared* Terragrunt components, so prod inherits them; prod does
  not deploy `auth-service` at all (`live/services/prod` omits it), so that fix is moot
  there. But the CD charts source templates from OCI (versioned) and values from git
  (`$values` ref, no bump needed), and two staging fixes lived only in `values-staging.yaml`:
  the OTEL collector endpoint override and `ciliumEgress.dnsMatchPatterns: ["*"]`.
- **Root cause:** prod/dev inherited the base defaults — no OTEL override (so the chart's
  `localhost:43180` default, nothing listening) and `dnsMatchPatterns` defaulting to
  `["*.amazonaws.com"]`, which Cilium refuses for the multi-label RDS host (#5's DNS theme).
  Prod would have repeated both failures.
- **Fix [CD repo]:** moved `dnsMatchPatterns: ["*"]` into every service's base `values.yaml`
  (one correctness fix for all ciliumEgress+RDS envs; staging's explicit override is now
  redundant but harmless), and added the per-runtime OTEL env block (Node / Spring / Python
  base-URL) to `values-prod.yaml` and `values-dev.yaml` for all five services, pointing at
  each cluster's own `monitoring/otel-collector`. No chart version bump (values are
  git-sourced). Verified: `make vet` 15/15 OK; `helm template` for all 15 service×env combos
  renders `dnsMatchPatterns: "*"`, the OTEL env vars and the collector egress rule.
  **Written** (not committed).
- **Also promoted:** `ciliumEgress.redis: true` moved into base `values.yaml` for all five
  services (was staging-only), so dev/staging/prod all allow ElastiCache egress
  (`*.cache.amazonaws.com:6379`) uniformly. Render-verified across all 15 combos.
