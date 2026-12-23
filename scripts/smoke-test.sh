#!/usr/bin/env bash
# Smoke test for a deployed model-access-gateway.
# Usage: scripts/smoke-test.sh <venue-suffix> [hostname]   (venue: dev | test | prod)
#   hostname: the name on the ACM certificate, for example model-gateway.pds-sit.mcp.nasa.gov.
#   Omit it for a stack deployed with enable_https = false: the checks then use plain HTTP on port 80
#   against the load balancer DNS name.
# The HTTPS checks connect to this venue's load balancer (from SSM) and present <hostname>, so the
# certificate is verified and the test also works before the DNS cutover.
# Requires AWS credentials for the target venue, plus the aws and curl CLIs.
set -uo pipefail

VENUE="${1:?usage: smoke-test.sh <dev|test|prod> [hostname]}"
HOST="${2:-}"
COMPONENT="${COMPONENT:-model-access-gateway}"
REGION="${AWS_REGION:-us-west-2}"
PREFIX="/pds/${COMPONENT}"
FAILED=0

check() { if "${@:2}" >/dev/null 2>&1; then echo "PASS  $1"; else echo "FAIL  $1"; FAILED=1; fi; }
ssm() {
  local name="$1"
  aws ssm get-parameter --region "$REGION" --name "${PREFIX}/${name}" --query Parameter.Value --output text
}

echo "== SSM interface (${PREFIX})"
for p in s3/config_bucket_name rds/db_endpoint rds/db_secret_arn ecs/master_key_secret_arn ecs/salt_key_secret_arn \
         iam/ecs_task_role_arn iam/ecs_task_execution_role_arn alb/dns_name ecs/cluster_name ecs/service_name; do
  check "parameter ${p}" ssm "$p"
done

CLUSTER="$(ssm ecs/cluster_name 2>/dev/null)"
SERVICE="$(ssm ecs/service_name 2>/dev/null)"
ALB="$(ssm alb/dns_name 2>/dev/null)"

echo "== ECS service (${CLUSTER}/${SERVICE})"
RUNNING="$(aws ecs describe-services --region "$REGION" --cluster "$CLUSTER" --services "$SERVICE" \
  --query 'services[0].[runningCount,desiredCount]' --output text 2>/dev/null | tr '\t' '/')"
echo "running/desired: ${RUNNING:-unknown}"
# A missing service yields "None/None" (or nothing), so require two numeric counts.
check "running count equals desired count" bash -c \
  '[[ "$1" =~ ^([0-9]+)/([0-9]+)$ ]] && [ "${BASH_REMATCH[1]}" = "${BASH_REMATCH[2]}" ]' _ "$RUNNING"

# Certificate checks stay on: never add --insecure, because the second check sends a key.
if [[ -n "$HOST" ]]; then
  BASE="https://${HOST}"
  status() { curl -s -m 10 -o /dev/null -w '%{http_code}' --connect-to "${HOST}:443:${ALB}:443" "$@"; }
  echo "== Load balancer (${ALB}, as ${HOST})"
else
  BASE="http://${ALB}"
  status() { curl -s -m 10 -o /dev/null -w '%{http_code}' "$@"; }
  echo "== Load balancer (${ALB}, plain HTTP: no hostname given)"
fi
check "GET /health/readiness returns 200" test "$(status "${BASE}/health/readiness")" = "200"

if [[ -n "${ANTHROPIC_AUTH_TOKEN:-}" ]]; then
  check "GET /v1/models with ANTHROPIC_AUTH_TOKEN returns 200" \
    test "$(status -H "Authorization: Bearer ${ANTHROPIC_AUTH_TOKEN}" "${BASE}/v1/models")" = "200"
else
  echo "SKIP  /v1/models (set ANTHROPIC_AUTH_TOKEN to a master or virtual key to enable)"
fi

echo
[[ "$FAILED" -eq 0 ]] && echo "SMOKE TEST PASSED (${VENUE})" || { echo "SMOKE TEST FAILED (${VENUE})"; exit 1; }
