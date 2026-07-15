#!/usr/bin/env bash
#
# update-alb-ingress.sh
# Aggiorna la regola di ingress della security group dell'ALB interno
# per consentire SOLO il tuo IP sulla porta 80.
#
# Uso (da AWS CloudShell):
#   ./update-alb-ingress.sh 203.0.113.45
#   ./update-alb-ingress.sh 203.0.113.45/32
#
# Se non passi l'IP, lo script si ferma: NON auto-rileva l'IP, perche' in
# CloudShell "curl checkip" restituirebbe l'IP di CloudShell, non il tuo.
#
set -euo pipefail

# ---- Config (allinea a terraform.tfvars) ----
REGION="eu-west-1"
SG_NAME="private-app-alb-sg"   # = "${project_name}-alb-sg"
PORT=80

# ---- Input ----
if [ $# -lt 1 ]; then
  echo "ERRORE: passa il tuo IP pubblico come argomento."
  echo "Trova il tuo IP dal browser (es. https://checkip.amazonaws.com) e lancia:"
  echo "  $0 <TUO_IP>"
  exit 1
fi

RAW_IP="$1"
# Aggiunge /32 se hai passato solo l'IP
case "$RAW_IP" in
  */*) CIDR="$RAW_IP" ;;
  *)   CIDR="${RAW_IP}/32" ;;
esac
echo ">> IP consentito: $CIDR"

# ---- Risolvi la SG id dal nome ----
SG_ID="$(aws ec2 describe-security-groups \
  --region "$REGION" \
  --filters "Name=group-name,Values=${SG_NAME}" \
  --query 'SecurityGroups[0].GroupId' --output text)"

if [ -z "$SG_ID" ] || [ "$SG_ID" = "None" ]; then
  echo "ERRORE: security group '${SG_NAME}' non trovata in ${REGION}."
  exit 1
fi
echo ">> Security group: $SG_ID"

# ---- Revoca eventuali regole di ingress esistenti sulla porta ----
EXISTING="$(aws ec2 describe-security-groups \
  --region "$REGION" --group-ids "$SG_ID" \
  --query "SecurityGroups[0].IpPermissions[?FromPort==\`${PORT}\` && ToPort==\`${PORT}\`]" \
  --output json)"

if [ "$EXISTING" != "[]" ]; then
  echo ">> Revoco le regole esistenti sulla porta ${PORT}..."
  aws ec2 revoke-security-group-ingress \
    --region "$REGION" --group-id "$SG_ID" \
    --ip-permissions "$EXISTING" >/dev/null
fi

# ---- Autorizza il nuovo /32 ----
echo ">> Autorizzo ${CIDR} sulla porta ${PORT}..."
aws ec2 authorize-security-group-ingress \
  --region "$REGION" --group-id "$SG_ID" \
  --ip-permissions "IpProtocol=tcp,FromPort=${PORT},ToPort=${PORT},IpRanges=[{CidrIp=${CIDR},Description=allowed-client-ip}]" >/dev/null

echo ">> Fatto. '${SG_NAME}' ora consente ${CIDR} in ingresso sulla porta ${PORT}."
echo ">> NB: questa modifica e' fuori da Terraform. Aggiorna 'allowed_alb_cidr'"
echo "   in terraform.tfvars con ${CIDR} per evitare che 'terraform apply' la sovrascriva."
