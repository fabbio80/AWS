#!/usr/bin/env bash
#
# simulate-app-fault.sh — Tier-2 fault APPLICATIVO (5xx -> log httpd -> OpenSearch),
# con causa ORGANICA interna invece del /boom sintetico.
#
# Modello: Apache fa reverse-proxy di un path realistico (/api/orders) verso un
# backend applicativo locale ('orders-api' su 127.0.0.1:8080). Stato normale = 200.
# Il fault = il processo backend interno muore -> Apache restituisce 503 organici
# per /api/orders -> finiscono in /private-app/httpd -> metric filter -> Firehose
# -> indice OpenSearch app-logs*. Root cause reale: backend 'orders-api' crashato.
#
# Il traffico verso /api/orders passa dall'ALB (User-Agent browser), quindi nei
# log NON compare ne' ::1 ne' curl verso /boom.
#
# Azioni:
#   setup            -> installa backend + proxy + avvia traffico realistico
#   fault  [durata]  -> uccide il backend per N secondi (default 300) -> 503 organici
#   recover          -> riavvia il backend (torna 200)
#   stop             -> ferma backend, traffico, rimuove la conf proxy
#   monitor          -> stato allarmi app-errors / unhealthy-hosts
#
# Uso (host con AWS CLI + permessi SSM su istanze tag Name=private-app-app):
#   ./simulate-app-fault.sh setup
#   ./simulate-app-fault.sh fault 300
#   ./simulate-app-fault.sh recover
#   ./simulate-app-fault.sh stop
#
set -euo pipefail

REGION="eu-west-1"
INSTANCE_TAG="private-app-app"
ALB_NAME="private-app-alb"

send_ssm() {
  local remote="$1" comment="$2" params
  params="$(printf '%s' "$remote" | python3 -c 'import json,sys; print(json.dumps({"commands":[sys.stdin.read()]}))')"
  aws ssm send-command --region "$REGION" \
    --document-name "AWS-RunShellScript" \
    --targets "Key=tag:Name,Values=${INSTANCE_TAG}" \
    --comment "$comment" \
    --parameters "$params" \
    --query 'Command.CommandId' --output text
}

ACTION="${1:-}"

case "$ACTION" in
  monitor)
    aws cloudwatch describe-alarms --region "$REGION" \
      --alarm-names "private-app-app-errors" "private-app-alb-unhealthy-hosts" \
      --query 'MetricAlarms[].{Alarm:AlarmName,State:StateValue,Reason:StateReason}' --output json
    exit 0
    ;;

  setup)
    echo ">> Risolvo il DNS dell'ALB ${ALB_NAME}..."
    ALB_DNS="$(aws elbv2 describe-load-balancers --region "$REGION" \
      --names "$ALB_NAME" --query 'LoadBalancers[0].DNSName' --output text)"
    echo ">> ALB DNS: ${ALB_DNS}"
    echo ">> Installo backend 'orders-api', proxy Apache e traffico realistico su '${INSTANCE_TAG}'..."
    REMOTE=$(cat <<'EOS'
# --- backend applicativo interno: risponde 200 su 127.0.0.1:8080 ---
cat >/usr/local/bin/orders-api <<'SCRIPT'
#!/usr/bin/env python3
from http.server import BaseHTTPRequestHandler, HTTPServer
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.end_headers()
        self.wfile.write(b'{"orders":[],"status":"ok"}')
    def log_message(self, *a):
        pass
HTTPServer(('127.0.0.1', 8080), H).serve_forever()
SCRIPT
chmod +x /usr/local/bin/orders-api
pkill -f /usr/local/bin/orders-api 2>/dev/null || true
setsid /usr/local/bin/orders-api </dev/null >/dev/null 2>&1 &

# --- reverse proxy Apache: /api/orders -> backend locale ---
cat >/etc/httpd/conf.d/orders.conf <<'CONF'
ProxyPass        "/api/orders" "http://127.0.0.1:8080/"
ProxyPassReverse "/api/orders" "http://127.0.0.1:8080/"
CONF
systemctl reload httpd

# --- generatore di traffico realistico: chiama /api/orders via ALB con UA browser ---
cat >/usr/local/bin/orders-traffic <<'SCRIPT'
#!/bin/bash
UA="Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0 Safari/537.36"
while :; do
  curl -s -o /dev/null -H "User-Agent: $UA" "http://__ALB_DNS__/api/orders"
  sleep 0.5
done
SCRIPT
chmod +x /usr/local/bin/orders-traffic
pkill -f /usr/local/bin/orders-traffic 2>/dev/null || true
setsid /usr/local/bin/orders-traffic </dev/null >/dev/null 2>&1 &
echo "setup done: backend up, proxy /api/orders active, traffic running"
EOS
)
    REMOTE="${REMOTE//__ALB_DNS__/$ALB_DNS}"
    CMD_ID="$(send_ssm "$REMOTE" "app-fault setup (backend+proxy+traffic)")"
    echo ">> Comando SSM inviato: $CMD_ID"
    echo ">> Stato normale: GET /api/orders -> 200. Ora puoi iniettare il fault."
    ;;

  fault)
    DURATION="${2:-300}"
    echo ">> Fault: uccido il backend interno 'orders-api' per ${DURATION}s -> 503 organici su /api/orders..."
    REMOTE=$(cat <<'EOS'
pkill -f /usr/local/bin/orders-api 2>/dev/null || true
echo "backend orders-api killed; Apache returns 503 for /api/orders"
# ripristino automatico dopo la durata (il traffico continua a girare)
setsid bash -c 'sleep __DURATION__; setsid /usr/local/bin/orders-api </dev/null >/dev/null 2>&1 &' </dev/null >/dev/null 2>&1 &
echo "auto-recover scheduled in __DURATION__s"
EOS
)
    REMOTE="${REMOTE//__DURATION__/$DURATION}"
    CMD_ID="$(send_ssm "$REMOTE" "app-fault inject (kill backend)")"
    echo ">> Comando SSM inviato: $CMD_ID"
    echo ">> I 503 di /api/orders vanno in /private-app/httpd -> Firehose -> OpenSearch (app-logs*)."
    echo ">> Root cause reale: processo backend 'orders-api' terminato. Auto-recover dopo ${DURATION}s."
    echo ">> Stato allarmi:  $0 monitor"
    ;;

  recover)
    echo ">> Riavvio il backend 'orders-api' (torna 200)..."
    REMOTE=$(cat <<'EOS'
pkill -f /usr/local/bin/orders-api 2>/dev/null || true
setsid /usr/local/bin/orders-api </dev/null >/dev/null 2>&1 &
echo "backend orders-api restarted"
EOS
)
    CMD_ID="$(send_ssm "$REMOTE" "app-fault recover")"
    echo ">> Comando SSM inviato: $CMD_ID"
    ;;

  stop)
    echo ">> Pulizia: fermo backend, traffico e rimuovo la conf proxy..."
    REMOTE=$(cat <<'EOS'
pkill -f /usr/local/bin/orders-traffic 2>/dev/null || true
pkill -f /usr/local/bin/orders-api 2>/dev/null || true
rm -f /etc/httpd/conf.d/orders.conf /usr/local/bin/orders-api /usr/local/bin/orders-traffic
systemctl reload httpd
echo "cleanup done"
EOS
)
    CMD_ID="$(send_ssm "$REMOTE" "app-fault stop/cleanup")"
    echo ">> Comando SSM inviato: $CMD_ID"
    ;;

  *)
    echo "Uso: $0 [setup|fault [durata]|recover|stop|monitor]" >&2
    exit 1
    ;;
esac
