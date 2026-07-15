#!/usr/bin/env bash
#
# simulate-app-error.sh — Simula un problema applicativo: colpisce l'endpoint
# /boom (che ritorna HTTP 503) sulle EC2, generando errori 5xx nei log httpd.
# I log vanno in CloudWatch/OpenSearch, il metric filter conta i 503 e fa
# scattare l'allarme "private-app-app-errors" -> SNS -> Lambda -> DevOps Agent.
#
# Da AWS CloudShell:
#   ./simulate-app-error.sh [numero_richieste]   # default 300
#   ./simulate-app-error.sh monitor              # stato dell'allarme app-errors
#
set -euo pipefail

REGION="eu-west-1"
INSTANCE_TAG="private-app-app"
ALARM_NAME="private-app-app-errors"

if [ "${1:-}" = "monitor" ]; then
  aws cloudwatch describe-alarms --region "$REGION" \
    --alarm-names "$ALARM_NAME" \
    --query 'MetricAlarms[0].{State:StateValue,Reason:StateReason}' --output json
  exit 0
fi

COUNT="${1:-300}"
echo ">> Genero ${COUNT} richieste a /boom (HTTP 503) su '${INSTANCE_TAG}'..."

REMOTE="for i in \$(seq 1 ${COUNT}); do curl -s -o /dev/null http://localhost/boom; done; echo \"generated ${COUNT} 503s\""
# Parametri come JSON vero {"commands":[...]}, non shorthand (robusto ai caratteri speciali)
PARAMS="$(printf '%s' "$REMOTE" | python3 -c 'import json,sys; print(json.dumps({"commands":[sys.stdin.read()]}))')"

CMD_ID="$(aws ssm send-command --region "$REGION" \
  --document-name "AWS-RunShellScript" \
  --targets "Key=tag:Name,Values=${INSTANCE_TAG}" \
  --comment "app error simulation (/boom 503)" \
  --parameters "$PARAMS" \
  --query 'Command.CommandId' --output text)"

echo ">> Comando SSM inviato: $CMD_ID"
echo ">> Gli errori 503 finiscono in /private-app/httpd -> metric filter -> allarme,"
echo ">> e (via Firehose + Lambda transform) nell'indice OpenSearch app-logs*."
echo ">> Controlla lo stato con:  $0 monitor"
echo ""
echo ">> Per vederli in OpenSearch Dashboards (attendi ~1-2 min il buffer Firehose):"
echo "     ./open-opensearch-dashboards.sh"
echo "   Query DQL da incollare in Discover (index pattern app-logs*):"
echo "     logGroup: \"/private-app/httpd\" and logEvents.message: *503*"
