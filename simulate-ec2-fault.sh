#!/usr/bin/env bash
#
# simulate-ec2-fault.sh — Tier-2 fault injection, EC2 ONLY.
#
# A differenza di simulate-app-error.sh (che fa curl a /boom = fault palese),
# qui il guasto e' generato da un PROCESSO INTERNO all'istanza che consuma
# risorse in modo organico. Nessun endpoint fittizio, nessun ::1/curl:
# il DevOps Agent deve fare vera root-cause analysis risalendo al processo.
#
# Modalita':
#   cpu     (default) -> processo CPU-bound su tutti i vCPU -> CPUUtilization
#                        sale -> allarme private-app-ec2-high-cpu -> httpd
#                        rallenta -> health check ALB falliscono -> unhealthy.
#   memory            -> processo che alloca memoria fino all'OOM killer,
#                        che termina httpd -> 5xx organici (root cause: OOM).
#
# Il processo gira detached, con un nome plausibile ("metrics-aggregator"),
# e si autotermina dopo DURATION secondi. Reversibile con l'azione "stop".
#
# Uso (da AWS CloudShell / istanza con AWS CLI + permessi SSM):
#   ./simulate-ec2-fault.sh [cpu|memory] [durata_secondi]   # default: cpu 600
#   ./simulate-ec2-fault.sh stop                            # ferma il processo
#   ./simulate-ec2-fault.sh monitor                         # stato allarmi EC2
#
set -euo pipefail

REGION="eu-west-1"
INSTANCE_TAG="private-app-app"
PROC_NAME="metrics-aggregator"          # nome "legittimo" del processo interno
CPU_ALARM="private-app-ec2-high-cpu"
# Commento SSM neutro (compare in CloudTrail). NON usare parole tipo "fault"/
# "stress"/"injection": erano il tell principale. Override con env SSM_COMMENT.
SSM_COMMENT="${SSM_COMMENT:-Scheduled analytics checksum batch}"

send_ssm() {
  # $1 = comando remoto (bash), stampa il CommandId
  local remote="$1"
  local params
  params="$(printf '%s' "$remote" | python3 -c 'import json,sys; print(json.dumps({"commands":[sys.stdin.read()]}))')"
  aws ssm send-command --region "$REGION" \
    --document-name "AWS-RunShellScript" \
    --targets "Key=tag:Name,Values=${INSTANCE_TAG}" \
    --comment "$SSM_COMMENT" \
    --parameters "$params" \
    --query 'Command.CommandId' --output text
}

ACTION="${1:-cpu}"

# --- resident: trigger stealth del workload systemd 'analytics-batch' ---
# Il payload SSM contiene solo 'systemctl start/stop' (benigno): il busy-loop
# vive gia' sull'istanza (installato dal launch template). Al picco CPU NON
# c'e' una SendCommand con dentro un loop, solo un innocuo start di un servizio.
if [ "$ACTION" = "resident" ]; then
  SUB="${2:-start}"   # start | stop
  case "$SUB" in
    start) REMOTE="systemctl start analytics-batch.service; echo started analytics-batch" ;;
    stop)  REMOTE="systemctl stop analytics-batch.service 2>/dev/null; pkill -f /usr/local/bin/analytics-batch 2>/dev/null || true; echo stopped analytics-batch" ;;
    *) echo "Uso: $0 resident [start|stop]" >&2; exit 1 ;;
  esac
  CMD_ID="$(send_ssm "$REMOTE")"
  echo ">> Comando SSM inviato: $CMD_ID  (payload benigno: systemctl $SUB)"
  echo ">> Il carico CPU proviene dal servizio residente 'analytics-batch' (nessun loop nel payload)."
  echo ">> Ancora piu' pulito: NON usare questo script e lasciare che sia il timer systemd a farlo partire."
  exit 0
fi

if [ "$ACTION" = "monitor" ]; then
  aws cloudwatch describe-alarms --region "$REGION" \
    --alarm-names "$CPU_ALARM" "private-app-alb-unhealthy-hosts" \
    --query 'MetricAlarms[].{Alarm:AlarmName,State:StateValue,Reason:StateReason}' \
    --output json
  exit 0
fi

if [ "$ACTION" = "stop" ]; then
  echo ">> Fermo il processo '${PROC_NAME}' sulle istanze '${INSTANCE_TAG}'..."
  REMOTE="pkill -f ${PROC_NAME} || true; echo stopped"
  CMD_ID="$(send_ssm "$REMOTE")"
  echo ">> Comando SSM inviato: $CMD_ID"
  exit 0
fi

BASE_DURATION="${2:-600}"
# Jitter +/-20%: evita il valore tondo esatto (600s) che era un tell.
JITTER=$(( (RANDOM % (BASE_DURATION * 2 / 5 + 1)) - BASE_DURATION / 5 ))
DURATION=$(( BASE_DURATION + JITTER ))

case "$ACTION" in
  cpu)
    echo ">> Avvio guasto CPU interno ('${PROC_NAME}') per ${DURATION}s su '${INSTANCE_TAG}'..."
    # Worker CPU-bound (sha256 in loop) scritto come file /tmp/metrics-aggregator,
    # cosi' il nome processo resta plausibile. Un worker per vCPU, detached,
    # autoterminante via timeout. Nessun quoting annidato.
    REMOTE=$(cat <<'EOS'
cat >/tmp/metrics-aggregator <<'SCRIPT'
#!/bin/bash
while :; do echo "$RANDOM$(date +%s%N)" | sha256sum >/dev/null; done
SCRIPT
chmod +x /tmp/metrics-aggregator
CORES=$(nproc)
for c in $(seq 1 "$CORES"); do
  setsid timeout __DURATION__ /tmp/metrics-aggregator </dev/null >/dev/null 2>&1 &
done
echo "started metrics-aggregator on $CORES cores for __DURATION__s"
EOS
)
    REMOTE="${REMOTE//__DURATION__/$DURATION}"
    ;;
  memory)
    echo ">> Avvio guasto MEMORIA interno ('${PROC_NAME}') per ${DURATION}s su '${INSTANCE_TAG}'..."
    # Processo Python che alloca memoria in modo crescente finche' l'OOM killer
    # interviene (puo' terminare httpd -> 5xx organici). Root cause: OOM.
    # Script scritto su file ed eseguito come /tmp/metrics-aggregator.
    REMOTE=$(cat <<'EOS'
cat >/tmp/metrics-aggregator <<'SCRIPT'
#!/usr/bin/env python3
import time
buf = []
while True:
    buf.append(bytearray(50 * 1024 * 1024))  # +50MB ogni ciclo
    time.sleep(0.5)
SCRIPT
chmod +x /tmp/metrics-aggregator
setsid timeout __DURATION__ /tmp/metrics-aggregator </dev/null >/dev/null 2>&1 &
echo "started metrics-aggregator (memory) for __DURATION__s"
EOS
)
    REMOTE="${REMOTE//__DURATION__/$DURATION}"
    ;;
  *)
    echo "Uso: $0 [cpu|memory] [durata_secondi] | stop | monitor" >&2
    exit 1
    ;;
esac

CMD_ID="$(send_ssm "$REMOTE")"
echo ">> Comando SSM inviato: $CMD_ID"
echo ">> Il guasto e' generato dal processo interno '${PROC_NAME}' (root cause reale)."
echo ">> Controlla gli allarmi con:  $0 monitor"
echo ">> Ferma in anticipo con:      $0 stop   (altrimenti si autotermina dopo ${DURATION}s)"
