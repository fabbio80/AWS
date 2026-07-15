#!/usr/bin/env bash
#
# test-rds-cpu.sh — Carica la CPU dell'RDS MySQL con una stored procedure che
# gira un loop a tempo lato server (carico continuo), chiamata in parallelo su
# N connessioni persistenti. Parte da un'istanza EC2 (via SSM), perche' l'RDS
# e' privato e raggiungibile solo dalla SG delle app.
#
# NB: questo NON fa scalare l'ASG (lo scaling e' legato alla CPU delle EC2).
#     Serve a stressare la CPU del database.
#
# Da AWS CloudShell:
#   ./test-rds-cpu.sh [workers] [durata_sec]     # default: 4 worker, 300s
#   ./test-rds-cpu.sh monitor                    # CPU dell'RDS (ultimi 15 min)
#
set -euo pipefail

REGION="eu-west-1"
SECRET_NAME="private-app-rds-credentials"
INSTANCE_TAG="private-app-app"
DB_PRIMARY_ID="private-app-mysql-primary"

# ---- monitor mode ----
if [ "${1:-}" = "monitor" ]; then
  END=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  START=$(date -u -d '15 minutes ago' +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -v-15M +%Y-%m-%dT%H:%M:%SZ)
  aws cloudwatch get-metric-statistics --region "$REGION" \
    --namespace AWS/RDS --metric-name CPUUtilization \
    --dimensions Name=DBInstanceIdentifier,Value="$DB_PRIMARY_ID" \
    --start-time "$START" --end-time "$END" --period 60 --statistics Average Maximum \
    --query 'sort_by(Datapoints,&Timestamp)[].{Time:Timestamp,Avg:Average,Max:Maximum}' \
    --output table
  exit 0
fi

WORKERS="${1:-4}"
DURATION="${2:-300}"

# 1) Credenziali da Secrets Manager (CloudShell ha l'IAM per leggerle)
echo ">> Recupero credenziali RDS da Secrets Manager..."
SECRET_JSON="$(aws secretsmanager get-secret-value --region "$REGION" \
  --secret-id "$SECRET_NAME" --query SecretString --output text)"
DB_HOST="$(echo "$SECRET_JSON" | python3 -c 'import sys,json;print(json.load(sys.stdin)["host"])')"
DB_USER="$(echo "$SECRET_JSON" | python3 -c 'import sys,json;print(json.load(sys.stdin)["username"])')"
DB_PASS="$(echo "$SECRET_JSON" | python3 -c 'import sys,json;print(json.load(sys.stdin)["password"])')"
DB_NAME="$(echo "$SECRET_JSON" | python3 -c 'import sys,json;print(json.load(sys.stdin).get("dbname","appdb"))')"

# 2) Istanza EC2 da usare come client MySQL
INSTANCE_ID="$(aws ec2 describe-instances --region "$REGION" \
  --filters "Name=tag:Name,Values=${INSTANCE_TAG}" "Name=instance-state-name,Values=running" \
  --query 'Reservations[0].Instances[0].InstanceId' --output text)"
if [ -z "$INSTANCE_ID" ] || [ "$INSTANCE_ID" = "None" ]; then
  echo "ERRORE: nessuna istanza running con tag Name=${INSTANCE_TAG}."; exit 1
fi
echo ">> Client MySQL: $INSTANCE_ID | target RDS: $DB_HOST | ${WORKERS} worker per ${DURATION}s"

# 3) Script remoto: assicura un client MySQL, verifica la connessione (fail loud),
#    crea una stored procedure con loop a tempo (carico CPU continuo lato server),
#    poi la chiama in parallelo su N connessioni persistenti. Niente riconnessioni
#    per query -> CPU sostenuta, non a scatti.
REMOTE="$(cat <<EOF
if ! command -v mysql >/dev/null 2>&1 && ! command -v mariadb >/dev/null 2>&1; then
  dnf -y install mariadb105 >/dev/null 2>&1 || dnf -y install mariadb >/dev/null 2>&1 || true
fi
CLIENT="\$(command -v mysql || command -v mariadb || true)"
if [ -z "\$CLIENT" ]; then
  echo "ERROR: nessun client mysql/mariadb disponibile (install fallita)"; exit 1
fi
echo "client: \$CLIENT"
if ! "\$CLIENT" -h ${DB_HOST} -u ${DB_USER} -p'${DB_PASS}' -N -e "SELECT 1;" >/dev/null 2>&1; then
  echo "ERROR: impossibile connettersi a ${DB_HOST} come ${DB_USER}"; exit 1
fi
# Crea la procedura di CPU-burn (loop a tempo lato server)
"\$CLIENT" -h ${DB_HOST} -u ${DB_USER} -p'${DB_PASS}' ${DB_NAME} <<'SQL'
DROP PROCEDURE IF EXISTS cpu_burn;
DELIMITER \$\$
CREATE PROCEDURE cpu_burn(IN secs INT)
BEGIN
  DECLARE endt DATETIME DEFAULT DATE_ADD(NOW(), INTERVAL secs SECOND);
  WHILE NOW() < endt DO
    SET @x = MD5(RAND());
  END WHILE;
END\$\$
DELIMITER ;
SQL
echo "connesso OK, avvio ${WORKERS} worker per ${DURATION}s"
for w in \$(seq 1 ${WORKERS}); do
  ( "\$CLIENT" -h ${DB_HOST} -u ${DB_USER} -p'${DB_PASS}' ${DB_NAME} -e "CALL cpu_burn(${DURATION})" >/dev/null 2>&1 ) &
done
wait
echo "rds stress done"
EOF
)"

# 4) Invio via SSM. Parametri come JSON vero {"commands":[...]}, non shorthand.
PARAMS="$(printf '%s' "$REMOTE" | python3 -c 'import json,sys; print(json.dumps({"commands":[sys.stdin.read()]}))')"
CMD_ID="$(aws ssm send-command --region "$REGION" \
  --document-name "AWS-RunShellScript" \
  --instance-ids "$INSTANCE_ID" \
  --comment "RDS CPU stress test" \
  --parameters "$PARAMS" \
  --query 'Command.CommandId' --output text)"

echo ">> Comando SSM inviato: $CMD_ID"
echo ">> Monitora la CPU dell'RDS con:  $0 monitor"
echo
echo "AVVISO SICUREZZA: la password del DB compare nei parametri del comando SSM"
echo "(visibile in SSM Command History / CloudTrail). E' un DB di test con password"
echo "generata: se vuoi, ruotala dopo il test rigenerando il secret."
