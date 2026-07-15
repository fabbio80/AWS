#!/usr/bin/env bash
#
# open-opensearch-dashboards.sh — open the private OpenSearch Dashboards from
# your laptop via an SSM port-forwarding tunnel through an app EC2 instance.
#
# The domain is VPC-only (no public endpoint), so this jumps through a running
# private-app instance and forwards a local port to the domain endpoint:443.
# Auto-discovers the OpenSearch endpoint and a running instance — nothing to
# copy/paste.
#
# Usage:
#   ./open-opensearch-dashboards.sh            # tunnel + open browser (port 8443)
#   ./open-opensearch-dashboards.sh 9443       # use a different local port
#
# Ctrl-C closes the tunnel.
set -euo pipefail

REGION="eu-west-1"
DOMAIN_NAME="private-app-logs"
INSTANCE_TAG="private-app-app"
LOCAL_PORT="${1:-8443}"

# --- Prereq: Session Manager plugin ---
if ! command -v session-manager-plugin >/dev/null 2>&1; then
  echo "ERROR: session-manager-plugin not found. Install it with:"
  echo "  brew install --cask session-manager-plugin"
  echo "or the AWS bundle (Apple Silicon):"
  echo '  curl "https://s3.amazonaws.com/session-manager-downloads/plugin/latest/mac_arm64/session-manager-plugin.pkg" -o smp.pkg && sudo installer -pkg smp.pkg -target /'
  exit 1
fi

# --- Discover the OpenSearch VPC endpoint ---
echo ">> Resolving OpenSearch endpoint for domain '${DOMAIN_NAME}'..."
OS_ENDPOINT="$(aws opensearch describe-domain --region "$REGION" \
  --domain-name "$DOMAIN_NAME" \
  --query 'DomainStatus.Endpoints.vpc' --output text 2>/dev/null || true)"
if [ -z "$OS_ENDPOINT" ] || [ "$OS_ENDPOINT" = "None" ]; then
  echo "ERROR: could not resolve the VPC endpoint for domain '${DOMAIN_NAME}'."
  exit 1
fi
echo "   endpoint: $OS_ENDPOINT"

# --- Pick a running app instance to jump through ---
echo ">> Finding a running '${INSTANCE_TAG}' instance..."
INSTANCE_ID="$(aws ec2 describe-instances --region "$REGION" \
  --filters "Name=tag:Name,Values=${INSTANCE_TAG}" "Name=instance-state-name,Values=running" \
  --query 'Reservations[0].Instances[0].InstanceId' --output text 2>/dev/null || true)"
if [ -z "$INSTANCE_ID" ] || [ "$INSTANCE_ID" = "None" ]; then
  echo "ERROR: no running instance tagged Name=${INSTANCE_TAG} found."
  exit 1
fi
echo "   jump host: $INSTANCE_ID"

URL="https://localhost:${LOCAL_PORT}/_dashboards/app/discover"
echo ">> Opening tunnel  localhost:${LOCAL_PORT} -> ${OS_ENDPOINT}:443"
echo ">> Dashboards (Discover): ${URL}"
echo ">> (accept the TLS warning: the cert is for the domain host, not localhost)"
echo ""
echo "   Index pattern to use:  app-logs*"
echo "   DQL queries to paste in the Discover search bar:"
echo "     - only 503 errors:   logGroup: \"/private-app/httpd\" and logEvents.message: *503*"
echo "     - all httpd logs:    logGroup: \"/private-app/httpd\""
echo "     - everything:        (leave the search bar empty)"
echo ""
echo ">> Ctrl-C to close the tunnel."

# Open the browser shortly after the tunnel comes up (macOS 'open').
if command -v open >/dev/null 2>&1; then
  ( sleep 5; open "$URL" >/dev/null 2>&1 || true ) &
fi

# Foreground, blocking session. Ctrl-C ends it.
exec aws ssm start-session --region "$REGION" \
  --target "$INSTANCE_ID" \
  --document-name AWS-StartPortForwardingSessionToRemoteHost \
  --parameters host="${OS_ENDPOINT}",portNumber="443",localPortNumber="${LOCAL_PORT}"
