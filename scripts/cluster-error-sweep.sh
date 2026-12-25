#!/usr/bin/env bash
# Staging bring-up ERROR sweep. Collects status + error-filtered logs from every known
# problem area (microservice migrate Jobs, the services, Airflow, Keycloak, Backstage,
# NGINX Gateway Fabric, cert-manager, Crossplane/provider-sql) into one log for triage
# and reuse on the next infra bring-up.
#
#   bash scripts/cluster-error-sweep.sh                 # ./cluster-errors-<ts>.log
#   bash scripts/cluster-error-sweep.sh /path/to.log    # custom path
#   ERR_RE='...' bash scripts/cluster-error-sweep.sh    # override the error filter
#
# kubectl calls are bounded with --request-timeout so a flaky private endpoint can't hang
# the sweep; unreachable calls record the error and move on.
set +e
KO="kubectl --request-timeout=20s"
OUT="${1:-./cluster-errors-$(date -u +%Y%m%dT%H%M%SZ).log}"

# ── Strong error filter ───────────────────────────────────────────────────────
# Case-insensitive. Tuned to catch k8s, Go, Java (Spring/liquibase), Node (prisma/
# typeorm/backstage) and Python (alembic) failure signatures without drowning in INFO.
ERR_RE="${ERR_RE:-\
error|exception|caused by|\bfail|failure|fatal|panic|traceback|stacktrace|\
refus|timed? ?out|deadline exceeded|unreachable|no such host|econnrefused|\
denied|unauthor|forbidden|permission denied|must be |invalid|violat|\
not found|missing|cannot|unable|could not|no healthy|notready|\
crashloop|back-?off|oomkill|evict|createcontainerconfigerror|imagepull|errimage|\
unterminated|rpc error|serviceunavailable|503 |500 |502 |409 |401 |403 |\
not started|secret .* not found|serviceaccount .* not found}"

exec > "$OUT" 2>&1
sec(){ echo; echo "########## $* ##########"; }
sub(){ echo; echo "----- $* -----"; }

# Error-filtered logs for a pod: current + previous, with stacktrace context (-A for the
# lines that follow a match so Java "Caused by:" chains and tracebacks come through).
errlog(){ # ns pod [tail]
  local ns="$1" pod="$2" tail="${3:-400}"
  $KO -n "$ns" logs "$pod" --all-containers --tail="$tail" 2>/dev/null \
    | grep -iE -A20 -B1 "$ERR_RE" | head -200
  local prev
  prev=$($KO -n "$ns" logs "$pod" --all-containers --previous --tail="$tail" 2>/dev/null \
    | grep -iE -A20 -B1 "$ERR_RE" | head -120)
  [ -n "$prev" ] && { echo "  --- previous container ---"; echo "$prev"; }
}

echo "# Cluster ERROR sweep  $(date -u)"
echo "context: $($KO config current-context 2>&1)"
echo "filter:  $ERR_RE"

sec "ArgoCD applications — only not (Synced+Healthy), with condition messages"
$KO -n argocd get applications -o json 2>/dev/null | jq -r '
  .items[]
  | select((.status.sync.status!="Synced") or (.status.health.status!="Healthy"))
  | "\(.metadata.name)  sync=\(.status.sync.status)  health=\(.status.health.status)  op=\(.status.operationState.phase // "-")\n    \((.status.conditions // [] | map(.message) | join(" | ")))\n    op-msg: \(.status.operationState.message // "-")"' 2>/dev/null \
  || $KO -n argocd get applications 2>/dev/null | grep -ivE 'Synced .*Healthy'

sec "Pods in a bad state (all namespaces) + restart counts"
$KO get pods -A 2>/dev/null | awk 'NR==1 || $4!="Running" && $4!="Completed" || $5+0>0'

sec "Warning events (all namespaces, error-filtered, newest 80)"
$KO get events -A --field-selector type=Warning --sort-by=.lastTimestamp 2>/dev/null | grep -iE "$ERR_RE" | tail -80

# ── Microservice migrate Jobs (the main ask) — full error logs ────────────────
for svc in auth-service billing-service subscription-service usage-service agent-service; do
  sec "MIGRATE JOB: $svc"
  $KO -n saas-apps get jobs 2>/dev/null | grep -E "$svc-db-migrate" || echo "(no job)"
  for p in $($KO -n saas-apps get pods -o name 2>/dev/null | grep "$svc-db-migrate"); do
    sub "$p"
    $KO -n saas-apps get "$p" -o jsonpath='{.status.phase}{"  containers: "}{range .status.containerStatuses[*]}{.name}={.state}{" "}{end}{"\n"}' 2>/dev/null
    errlog saas-apps "${p#pod/}"
  done
done

# ── The microservices themselves (rollout pods) ───────────────────────────────
for svc in auth-service billing-service subscription-service usage-service agent-service api-gateway; do
  sec "SERVICE: $svc (error-filtered logs)"
  for p in $($KO -n saas-apps get pods -o name -l app="$svc" 2>/dev/null | head -2); do
    sub "$p"; errlog saas-apps "${p#pod/}" 300
  done
done

# ── Airflow ───────────────────────────────────────────────────────────────────
sec "AIRFLOW: pods"
$KO -n airflow get pods 2>/dev/null
for p in $($KO -n airflow get pods -o name 2>/dev/null); do
  sub "$p"
  $KO -n airflow get "$p" -o jsonpath='{.status.phase}{"  "}{range .status.initContainerStatuses[*]}init:{.name}={.state}{" "}{end}{range .status.containerStatuses[*]}{.name}={.state}{" "}{end}{"\n"}' 2>/dev/null
  errlog airflow "${p#pod/}" 300
done
sub "airflow Warning events"
$KO -n airflow get events --field-selector type=Warning --sort-by=.lastTimestamp 2>/dev/null | tail -25

# ── Crossplane / AppDatabase ──────────────────────────────────────────────────
sec "APPDATABASE / CROSSPLANE"
$KO get appdatabase -A 2>/dev/null
sub "XAppDatabase composites + composed-resource errors"
$KO get xappdatabase -o json 2>/dev/null | jq -r '.items[] | "\(.metadata.name) claim=\(.spec.claimRef.name // "-") synced=\(.status.conditions[]?|select(.type=="Synced")|.status) ready=\(.status.conditions[]?|select(.type=="Ready")|.status)\n    \((.status.conditions // [] | map(.message) | join(" | ")))"' 2>/dev/null
sub "provider-sql managed resources (not Ready)"
$KO get managed 2>/dev/null | grep -iE 'sql\.crossplane' | grep -viE 'True .*True' || echo "(all ready or none)"
sub "crossplane functions"
$KO get functions.pkg.crossplane.io 2>/dev/null
sub "provider-sql admin secret endpoints (must be bare host, NOT host:port)"
for i in airflow billing usage auth subscription agent keycloak backstage; do
  v=$($KO -n crossplane-system get secret "rds-$i-admin" -o jsonpath='{.data.endpoint}' 2>/dev/null | base64 -d 2>/dev/null)
  [ -n "$v" ] && echo "rds-$i-admin endpoint=$v"
done
sub "provider-sql controller errors"
sp=$($KO -n crossplane-system get pods -o name 2>/dev/null | grep -i provider-sql | head -1)
[ -n "$sp" ] && errlog crossplane-system "${sp#pod/}" 300

# ── Keycloak ──────────────────────────────────────────────────────────────────
sec "KEYCLOAK"
$KO -n keycloak get pods 2>/dev/null
for p in $($KO -n keycloak get pods -o name 2>/dev/null); do sub "$p"; errlog keycloak "${p#pod/}" 200; done

# ── Backstage ─────────────────────────────────────────────────────────────────
sec "BACKSTAGE"
$KO -n backstage get pods 2>/dev/null
$KO -n backstage get secret backstage-generated 2>/dev/null || echo "backstage-generated MISSING (OIDC clientSecret bootstrap did not run)"
for p in $($KO -n backstage get pods -o name 2>/dev/null | grep -E 'backstage-[0-9a-f]{6,}'); do sub "$p"; errlog backstage "${p#pod/}" 300; done
sub "backstage bootstrap (PreSync hook) jobs + events"
$KO -n backstage get jobs 2>/dev/null
$KO -n backstage get events --field-selector type=Warning --sort-by=.lastTimestamp 2>/dev/null | tail -20

# ── NGINX Gateway Fabric ──────────────────────────────────────────────────────
sec "NGF: controller + gatewayclass + gateways"
$KO -n nginx-gateway get pods,deploy,rs 2>/dev/null
$KO get gatewayclass 2>/dev/null
$KO get gateway -A 2>/dev/null
ngf=$($KO -n nginx-gateway get pods -o name 2>/dev/null | head -1)
[ -n "$ngf" ] && { sub "controller log"; errlog nginx-gateway "${ngf#pod/}" 200; }
sub "nginx-gateway Warning events (RS FailedCreate etc.)"
$KO -n nginx-gateway get events --field-selector type=Warning --sort-by=.lastTimestamp 2>/dev/null | tail -20

# ── cert-manager ──────────────────────────────────────────────────────────────
sec "CERT-MANAGER: issuer + certs (+ not-Ready detail)"
$KO get clusterissuer -o custom-columns='NAME:.metadata.name,ACME:.spec.acme.server' 2>/dev/null
$KO get certificate -A 2>/dev/null
$KO get certificaterequest,order,challenge -A 2>/dev/null | grep -viE 'True|valid' | head -30

# ── Catch-all: any pod still crashing anywhere, with its logs ─────────────────
sec "CATCH-ALL: every pod not Running/Completed cluster-wide → events + error logs"
$KO get pods -A --no-headers 2>/dev/null | awk '$4!="Running" && $4!="Completed"{print $1" "$2}' | while read -r ns pod; do
  sub "$ns/$pod"
  $KO -n "$ns" describe pod "$pod" 2>/dev/null | sed -n '/Events:/,$p' | grep -iE "$ERR_RE" | tail -15
  errlog "$ns" "$pod" 200
done

sec "ERROR SUMMARY (unique error-ish lines across everything above)"
grep -iE "$ERR_RE" "$OUT" | grep -viE '^#|^-----|^filter:' | sed -E 's/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.Z-]+//g' | sort | uniq -c | sort -rn | head -60

echo; echo "# END OF SWEEP"
