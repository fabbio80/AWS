#!/bin/bash
###############################################################################
# Teardown for the OpenSearch MCP -> DevOps Agent setup (eu-west-1).
#
# Removes everything setup-opensearch-mcp.sh created OUTSIDE Terraform:
#   - AgentCore Gateway target + Gateway
#   - AgentCore Runtime (endpoints + runtime) + memory
#   - Cognito user pool (domain, app client, resource server)
#   - Gateway IAM role + the es:ESHttp* inline policy on the Runtime role
#
# Does NOT touch the Terraform-managed infra (OpenSearch domain, VPC, etc.).
# Best-effort and idempotent: safe to re-run.
#
# Usage:  chmod +x cleanup-opensearch-mcp.sh && ./cleanup-opensearch-mcp.sh
###############################################################################
set -uo pipefail

AWS_REGION="eu-west-1"
AGENT_NAME="opensearchmcp"
GATEWAY_NAME="opensearch-mcp-gateway"
TARGET_NAME="opensearch-mcp-target"
COGNITO_POOL_NAME="agentcore-gateway-opensearch"
GW_ROLE_NAME="agentcore-gateway-role"

export AWS_DEFAULT_REGION="$AWS_REGION"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
echo "== OpenSearch MCP teardown (region $AWS_REGION) =="

# --- 1. Gateway target + gateway ---
GATEWAY_ID=$(aws bedrock-agentcore-control list-gateways --region "$AWS_REGION" --output json 2>/dev/null \
  | python3 -c "
import sys,json
d=json.load(sys.stdin)
for gw in d.get('gateways', d.get('items', [])):
    if gw.get('name')=='$GATEWAY_NAME':
        print(gw.get('gatewayId', gw.get('gatewayIdentifier',''))); break
" 2>/dev/null || echo "")

if [ -n "$GATEWAY_ID" ]; then
  for TID in $(aws bedrock-agentcore-control list-gateway-targets --gateway-identifier "$GATEWAY_ID" \
      --region "$AWS_REGION" --output json 2>/dev/null | python3 -c "
import sys,json
d=json.load(sys.stdin)
print(' '.join(t.get('targetId','') for t in d.get('targets', d.get('items', []))))
" 2>/dev/null); do
    [ -n "$TID" ] && aws bedrock-agentcore-control delete-gateway-target \
      --gateway-identifier "$GATEWAY_ID" --target-id "$TID" --region "$AWS_REGION" 2>/dev/null \
      && echo "  deleted gateway target $TID"
  done
  sleep 5
  aws bedrock-agentcore-control delete-gateway --gateway-identifier "$GATEWAY_ID" \
    --region "$AWS_REGION" 2>/dev/null && echo "  deleted gateway $GATEWAY_ID"
else
  echo "  no gateway found"
fi

# --- 2. Agent runtime (try agentcore destroy, then CLI fallback) ---
if [ -f "$SCRIPT_DIR/.bedrock_agentcore.yaml" ]; then
  ( cd "$SCRIPT_DIR" && agentcore destroy 2>/dev/null ) && echo "  agentcore destroy ran"
fi
for A in $(aws bedrock-agentcore-control list-agent-runtimes --region "$AWS_REGION" \
    --query "agentRuntimes[?agentRuntimeName=='$AGENT_NAME'].agentRuntimeId" --output text 2>/dev/null); do
  for EP in $(aws bedrock-agentcore-control list-agent-runtime-endpoints --agent-runtime-id "$A" \
      --region "$AWS_REGION" --query "runtimeEndpoints[].id" --output text 2>/dev/null); do
    aws bedrock-agentcore-control delete-agent-runtime-endpoint --agent-runtime-id "$A" \
      --endpoint-name "$EP" --region "$AWS_REGION" 2>/dev/null || true
  done
  aws bedrock-agentcore-control delete-agent-runtime --agent-runtime-id "$A" \
    --region "$AWS_REGION" 2>/dev/null && echo "  deleted runtime $A"
done

# --- 3. Memory (if the toolkit created one) ---
for MEM in $(aws bedrock-agentcore-control list-memories --region "$AWS_REGION" \
    --query "memories[?starts_with(name,'${AGENT_NAME}')].memoryId" --output text 2>/dev/null); do
  aws bedrock-agentcore-control delete-memory --memory-id "$MEM" --region "$AWS_REGION" 2>/dev/null \
    && echo "  deleted memory $MEM"
done

# --- 4. Cognito user pool (domain first, then pool) ---
POOL_ID=$(aws cognito-idp list-user-pools --max-results 60 --region "$AWS_REGION" \
  --query "UserPools[?Name=='$COGNITO_POOL_NAME'].Id" --output text 2>/dev/null | head -1)
if [ -n "$POOL_ID" ] && [ "$POOL_ID" != "None" ]; then
  DOM=$(aws cognito-idp describe-user-pool --user-pool-id "$POOL_ID" --region "$AWS_REGION" \
    --query 'UserPool.Domain' --output text 2>/dev/null)
  if [ -n "$DOM" ] && [ "$DOM" != "None" ]; then
    aws cognito-idp delete-user-pool-domain --domain "$DOM" --user-pool-id "$POOL_ID" \
      --region "$AWS_REGION" 2>/dev/null && echo "  deleted cognito domain $DOM"
    sleep 3
  fi
  aws cognito-idp delete-user-pool --user-pool-id "$POOL_ID" --region "$AWS_REGION" 2>/dev/null \
    && echo "  deleted user pool $POOL_ID"
else
  echo "  no cognito user pool found"
fi

# --- 5. Gateway IAM role (inline policy + role) ---
if aws iam get-role --role-name "$GW_ROLE_NAME" >/dev/null 2>&1; then
  aws iam delete-role-policy --role-name "$GW_ROLE_NAME" --policy-name agentcore-invoke 2>/dev/null || true
  aws iam delete-role --role-name "$GW_ROLE_NAME" 2>/dev/null && echo "  deleted $GW_ROLE_NAME"
fi

# --- 6. Remove es:ESHttp* inline policy from the Runtime exec role (if it survived) ---
if [ -f "$SCRIPT_DIR/.bedrock_agentcore.yaml" ]; then
  EXEC_ROLE=$(grep 'execution_role:' "$SCRIPT_DIR/.bedrock_agentcore.yaml" | head -1 | awk '{print $2}')
  EXEC_ROLE_NAME=$(echo "$EXEC_ROLE" | grep -o '[^/]*$')
  if [ -n "$EXEC_ROLE_NAME" ] && aws iam get-role --role-name "$EXEC_ROLE_NAME" >/dev/null 2>&1; then
    aws iam delete-role-policy --role-name "$EXEC_ROLE_NAME" --policy-name opensearch-eshttp 2>/dev/null \
      && echo "  removed es:ESHttp* policy from $EXEC_ROLE_NAME"
  fi
fi

echo "== teardown complete =="
echo "Remember to remove the 'opensearch-mcp' MCP server entry from the DevOps Agent console."
