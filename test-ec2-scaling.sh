#!/usr/bin/env bash
#
# test-ec2-scaling.sh — Carica la CPU delle EC2 dell'ASG per testare
# l'auto-scaling (target tracking su ASGAverageCPUUtilization).
#
# Usa `yes` (uno per vCPU) dentro un'unita' transient systemd: nessun
# pacchetto da installare. I parametri SSM sono passati come JSON vero,
# non shorthand, per non corrompere i caratteri speciali del comando.
#
# Da AWS CloudShell:
#   ./test-ec2-scaling.sh start [durata_sec]   # avvia lo stress (default 900s)
#   ./test-ec2-scaling.sh verify               # load average reale via SSM
#   ./test-ec2-scaling.sh status               # stato ASG e istanze
#   ./test-ec2-scaling.sh monitor              # polling ASG ogni 30s
#   ./test-ec2-scaling.sh stop                 # ferma lo stress
#
set -euo pipefail

REGION="eu-west-1"
ASG_NAME="private-app-asg"
INSTANCE_TAG="private-app-app"

ACTION="${1:-start}"
DURATION="${2:-900}"

# Costruisce {"commands":[<script>]} come JSON valido (robusto ai caratteri speciali).
_params() { python3 -c 'import json,sys; print(json.dumps({"commands":[sys.stdin.read()]}))'; }

_send() {
  # $1 = comando remoto, $2 = commento
  local remote="$1" comment="$2" params
  params="$(printf '%s' "$remote" | _params)"
  aws ssm send-command --region "$REGION" \
    --document-name "AWS-RunShellScript" \
    --targets "Key=tag:Name,Values=${INSTANCE_TAG}" \
    --comment "$comment" \
    --parameters "$params" \
    --query 'Command.CommandId' --output text
}

case "$ACTION" in
  start)
    echo ">> Avvio stress CPU su '${INSTANCE_TAG}' per ${DURATION}s (un 'yes' per vCPU)..."
    REMOTE="systemd-run --unit=cpuburn --collect /bin/bash -c 'for i in \$(seq \$(nproc)); do timeout ${DURATION} yes > /dev/null & done; wait'"
    CID="$(_send "$REMOTE" "EC2 CPU stress test")"
    echo ">> CommandId: $CID"
    echo ">> Verifica il carico tra ~15s con:  $0 verify   (poi $0 monitor per lo scaling)"
    ;;

  stop)
    echo ">> Fermo lo stress su '${INSTANCE_TAG}'..."
    CID="$(_send "systemctl stop cpuburn 2>/dev/null || true; pkill -x yes 2>/dev/null || true" "stop EC2 CPU stress")"
    echo ">> CommandId: $CID"
    ;;

  verify)
    echo ">> Controllo load average e stato unita' cpuburn sulle istanze..."
    CID="$(_send "uptime; systemctl is-active cpuburn || echo cpuburn-inactive; echo nproc=\$(nproc)" "verify cpu load")"
    echo ">> CommandId: $CID (attendo 8s per l'output)"
    sleep 8
    aws ssm list-command-invocations --region "$REGION" --command-id "$CID" --details \
      --query 'CommandInvocations[].{Instance:InstanceId,Status:Status,Output:CommandPlugins[0].Output}' \
      --output json
    ;;

  status)
    aws autoscaling describe-auto-scaling-groups --region "$REGION" \
      --auto-scaling-group-names "$ASG_NAME" \
      --query 'AutoScalingGroups[0].{Desired:DesiredCapacity,Min:MinSize,Max:MaxSize,Instances:Instances[].{Id:InstanceId,State:LifecycleState,Health:HealthStatus}}' \
      --output table
    ;;

  monitor)
    echo ">> Polling ASG '${ASG_NAME}' ogni 30s (Ctrl-C per uscire)..."
    for _ in $(seq 1 40); do
      date +"%H:%M:%S"
      aws autoscaling describe-auto-scaling-groups --region "$REGION" \
        --auto-scaling-group-names "$ASG_NAME" \
        --query 'AutoScalingGroups[0].{Desired:DesiredCapacity,Running:length(Instances)}' \
        --output text
      sleep 30
    done
    ;;

  *)
    echo "uso: $0 [start|stop|verify|status|monitor] [durata_sec]"
    exit 1
    ;;
esac
