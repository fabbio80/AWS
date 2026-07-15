#!/bin/bash
###############################################################################
# OpenSearch MCP server -> DevOps Agent (eu-west-1, IAM/SigV4 edition)
#
# Deploys the MCP server (opensearch-mcp/main.py) to AgentCore Runtime in the
# private-app VPC, fronts it with an AgentCore Gateway protected by Cognito
# OAuth (client_credentials), and grants the Runtime execution role es:ESHttp*
# on the domain so it can query OpenSearch with SigV4 (no basic auth, no secret).
#
# Prereqs (in your terminal, where AWS creds are exported):
#   - The private-app infra is deployed (OpenSearch domain "private-app-logs").
#   - pip3 install bedrock-agentcore-starter-toolkit
#   - awscli v2, python3
#
# Usage:  chmod +x setup-opensearch-mcp.sh && ./setup-opensearch-mcp.sh
###############################################################################
set -euo pipefail

# ---------------------------------------------------------------------------
# Config — must match the Terraform infra (var.project_name = "private-app")
# ---------------------------------------------------------------------------
AWS_REGION="eu-west-1"
DOMAIN_NAME="private-app-logs"
AGENT_NAME="opensearchmcp"
GATEWAY_NAME="opensearch-mcp-gateway"
COGNITO_POOL_NAME="agentcore-gateway-opensearch"
COGNITO_CLIENT_NAME="opensearch-mcp-client"

export AWS_DEFAULT_REGION="$AWS_REGION"
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
COGNITO_DOMAIN_PREFIX="agentcore-os-${ACCOUNT_ID:0:8}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "============================================"
echo " OpenSearch MCP -> DevOps Agent (eu-west-1)"
echo " Account: $ACCOUNT_ID | Region: $AWS_REGION"
echo "============================================"

# ---------------------------------------------------------------------------
# Discover the OpenSearch domain (endpoint, VPC, SG, subnets)
# ---------------------------------------------------------------------------
echo ""
echo "Discovering OpenSearch domain '$DOMAIN_NAME'..."
OS_ENDPOINT=$(aws opensearch describe-domain --domain-name "$DOMAIN_NAME" \
  --query 'DomainStatus.Endpoints.vpc' --output text 2>/dev/null || echo "")
if [ -z "$OS_ENDPOINT" ] || [ "$OS_ENDPOINT" = "None" ]; then
  echo "  ERROR: domain '$DOMAIN_NAME' not found or has no VPC endpoint."
  exit 1
fi
DOMAIN_ARN=$(aws opensearch describe-domain --domain-name "$DOMAIN_NAME" \
  --query 'DomainStatus.ARN' --output text)
VPC_ID=$(aws opensearch describe-domain --domain-name "$DOMAIN_NAME" \
  --query 'DomainStatus.VPCOptions.VPCId' --output text)
SG_ID=$(aws opensearch describe-domain --domain-name "$DOMAIN_NAME" \
  --query 'DomainStatus.VPCOptions.SecurityGroupIds[0]' --output text)
echo "  Endpoint: $OS_ENDPOINT"
echo "  VPC: $VPC_ID | SG: $SG_ID"

# AgentCore Runtime VPC mode wants 2 subnets in distinct AZs. The domain is
# single-AZ, so pick 2 private subnets (no public IP on launch) from the VPC in
# different AZs. The OpenSearch SG allows 443 from the whole VPC CIDR, so any
# in-VPC subnet can reach the domain.
echo "Selecting two private subnets in distinct AZs..."
read -r SUBNET_1 SUBNET_2 <<EOF
$(aws ec2 describe-subnets --region "$AWS_REGION" \
  --filters "Name=vpc-id,Values=$VPC_ID" "Name=map-public-ip-on-launch,Values=false" \
  --query 'Subnets[].{Id:SubnetId,Az:AvailabilityZone}' --output json \
  | python3 -c '
import sys, json
subnets = json.load(sys.stdin)
seen, out = set(), []
for s in subnets:
    if s["Az"] not in seen:
        seen.add(s["Az"]); out.append(s["Id"])
    if len(out) == 2: break
print(" ".join(out))
')
EOF
if [ -z "${SUBNET_1:-}" ] || [ -z "${SUBNET_2:-}" ]; then
  echo "  ERROR: could not find two private subnets in $VPC_ID."
  exit 1
fi
echo "  Subnets: $SUBNET_1, $SUBNET_2"

# ---------------------------------------------------------------------------
# STEP 1 — Deploy the MCP server to AgentCore Runtime (in-VPC)
# ---------------------------------------------------------------------------
echo ""
echo "[1/3] Deploying MCP server to AgentCore Runtime..."
pip install bedrock-agentcore-starter-toolkit >/dev/null 2>&1 || true

# Clean any previous runtime with the same name
EXISTING=$(aws bedrock-agentcore-control list-agent-runtimes --region "$AWS_REGION" \
  --query "agentRuntimes[?agentRuntimeName=='$AGENT_NAME'].agentRuntimeId" \
  --output text 2>/dev/null || echo "")
for A in $EXISTING; do
  for EP in $(aws bedrock-agentcore-control list-agent-runtime-endpoints \
      --agent-runtime-id "$A" --region "$AWS_REGION" \
      --query "runtimeEndpoints[].id" --output text 2>/dev/null); do
    aws bedrock-agentcore-control delete-agent-runtime-endpoint \
      --agent-runtime-id "$A" --endpoint-name "$EP" --region "$AWS_REGION" 2>/dev/null || true
  done
  aws bedrock-agentcore-control delete-agent-runtime \
    --agent-runtime-id "$A" --region "$AWS_REGION" 2>/dev/null || true
  echo "  Deleted stale runtime $A"
done
[ -n "$EXISTING" ] && sleep 10 || true

cd "$SCRIPT_DIR"
rm -f .bedrock_agentcore.yaml
rm -rf .bedrock_agentcore

agentcore configure \
  --vpc --subnets "$SUBNET_1,$SUBNET_2" --security-groups "$SG_ID" \
  --protocol MCP --region "$AWS_REGION" --non-interactive -n "$AGENT_NAME" -e main.py 2>/dev/null

# Pass the domain endpoint via env; SigV4 uses the Runtime role (no secret).
agentcore deploy --env "OS_ENDPOINT=$OS_ENDPOINT" --auto-update-on-conflict 2>&1 | tail -5

AGENT_ARN=$(grep 'agent_arn' .bedrock_agentcore.yaml | head -1 | awk '{print $2}')
AGENT_ID=$(echo "$AGENT_ARN" | grep -o 'runtime/[^"]*' | cut -d/ -f2)

echo "  Waiting for runtime to be READY..."
RT_STATUS="UNKNOWN"
for i in $(seq 1 30); do
  RT_STATUS=$(aws bedrock-agentcore-control get-agent-runtime --agent-runtime-id "$AGENT_ID" \
    --region "$AWS_REGION" --query 'status' --output text 2>/dev/null || echo "UNKNOWN")
  [ "$RT_STATUS" = "READY" ] && break
  sleep 10
done
[ "$RT_STATUS" = "READY" ] || { echo "  ERROR: runtime not READY ($RT_STATUS)"; exit 1; }

# Grant the Runtime execution role es:ESHttp* on the domain (SigV4 auth).
EXEC_ROLE=$(grep 'execution_role:' .bedrock_agentcore.yaml | head -1 | awk '{print $2}')
EXEC_ROLE_NAME=$(echo "$EXEC_ROLE" | grep -o '[^/]*$')
aws iam put-role-policy --role-name "$EXEC_ROLE_NAME" --policy-name opensearch-eshttp \
  --policy-document "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":\"es:ESHttp*\",\"Resource\":[\"$DOMAIN_ARN\",\"$DOMAIN_ARN/*\"]}]}"
echo "  Runtime deployed: $AGENT_ID (role $EXEC_ROLE_NAME granted es:ESHttp*)"

# ---------------------------------------------------------------------------
# STEP 2 — Cognito OAuth (client_credentials) for Gateway inbound auth
# ---------------------------------------------------------------------------
echo ""
echo "[2/3] Ensuring Cognito OAuth..."
COGNITO_POOL_ID=$(aws cognito-idp list-user-pools --max-results 60 --region "$AWS_REGION" \
  --query "UserPools[?Name=='$COGNITO_POOL_NAME'].Id" --output text 2>/dev/null | head -1)
if [ -z "$COGNITO_POOL_ID" ] || [ "$COGNITO_POOL_ID" = "None" ]; then
  COGNITO_POOL_ID=$(aws cognito-idp create-user-pool --pool-name "$COGNITO_POOL_NAME" \
    --admin-create-user-config '{"AllowAdminCreateUserOnly":true}' \
    --region "$AWS_REGION" --query 'UserPool.Id' --output text)
  echo "  User pool created: $COGNITO_POOL_ID"
else
  echo "  User pool exists: $COGNITO_POOL_ID"
fi

EXISTING_DOMAIN=$(aws cognito-idp describe-user-pool --user-pool-id "$COGNITO_POOL_ID" \
  --region "$AWS_REGION" --query 'UserPool.Domain' --output text 2>/dev/null || echo "None")
if [ -z "$EXISTING_DOMAIN" ] || [ "$EXISTING_DOMAIN" = "None" ]; then
  aws cognito-idp create-user-pool-domain --domain "$COGNITO_DOMAIN_PREFIX" \
    --user-pool-id "$COGNITO_POOL_ID" --region "$AWS_REGION"
  echo "  Cognito domain created: $COGNITO_DOMAIN_PREFIX"
else
  COGNITO_DOMAIN_PREFIX="$EXISTING_DOMAIN"
  echo "  Cognito domain exists: $EXISTING_DOMAIN"
fi

RS=$(aws cognito-idp describe-resource-server --user-pool-id "$COGNITO_POOL_ID" \
  --identifier "$GATEWAY_NAME" --region "$AWS_REGION" \
  --query 'ResourceServer.Identifier' --output text 2>/dev/null || echo "NOT_FOUND")
if [ "$RS" = "NOT_FOUND" ]; then
  aws cognito-idp create-resource-server --user-pool-id "$COGNITO_POOL_ID" \
    --identifier "$GATEWAY_NAME" --name "$GATEWAY_NAME" \
    --scopes '[{"ScopeName":"invoke","ScopeDescription":"Invoke the AgentCore gateway"}]' \
    --region "$AWS_REGION" >/dev/null
  echo "  Resource server created"
fi

COGNITO_CLIENT_ID=$(aws cognito-idp list-user-pool-clients --user-pool-id "$COGNITO_POOL_ID" \
  --region "$AWS_REGION" --query "UserPoolClients[?ClientName=='$COGNITO_CLIENT_NAME'].ClientId" \
  --output text 2>/dev/null | head -1)
if [ -z "$COGNITO_CLIENT_ID" ] || [ "$COGNITO_CLIENT_ID" = "None" ]; then
  RESP=$(aws cognito-idp create-user-pool-client --user-pool-id "$COGNITO_POOL_ID" \
    --client-name "$COGNITO_CLIENT_NAME" --generate-secret \
    --allowed-o-auth-flows "client_credentials" \
    --allowed-o-auth-scopes "$GATEWAY_NAME/invoke" \
    --allowed-o-auth-flows-user-pool-client \
    --supported-identity-providers "COGNITO" \
    --region "$AWS_REGION" --output json)
  COGNITO_CLIENT_ID=$(echo "$RESP" | python3 -c "import sys,json;print(json.load(sys.stdin)['UserPoolClient']['ClientId'])")
  COGNITO_CLIENT_SECRET=$(echo "$RESP" | python3 -c "import sys,json;print(json.load(sys.stdin)['UserPoolClient']['ClientSecret'])")
  echo "  App client created: $COGNITO_CLIENT_ID"
else
  COGNITO_CLIENT_SECRET=$(aws cognito-idp describe-user-pool-client \
    --user-pool-id "$COGNITO_POOL_ID" --client-id "$COGNITO_CLIENT_ID" \
    --region "$AWS_REGION" --query 'UserPoolClient.ClientSecret' --output text)
  echo "  App client exists: $COGNITO_CLIENT_ID"
fi

DISCOVERY_URL="https://cognito-idp.$AWS_REGION.amazonaws.com/$COGNITO_POOL_ID/.well-known/openid-configuration"
TOKEN_URL="https://$COGNITO_DOMAIN_PREFIX.auth.$AWS_REGION.amazoncognito.com/oauth2/token"
COGNITO_SCOPE="$GATEWAY_NAME/invoke"

# ---------------------------------------------------------------------------
# STEP 3 — AgentCore Gateway (CUSTOM_JWT) + target -> Runtime
# ---------------------------------------------------------------------------
echo ""
echo "[3/3] Ensuring AgentCore Gateway + target..."
GW_ROLE_NAME="agentcore-gateway-role"
if ! aws iam get-role --role-name "$GW_ROLE_NAME" >/dev/null 2>&1; then
  aws iam create-role --role-name "$GW_ROLE_NAME" --assume-role-policy-document '{
    "Version":"2012-10-17",
    "Statement":[{"Effect":"Allow","Principal":{"Service":"bedrock-agentcore.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null
  echo "  Gateway role created"; sleep 10
fi
aws iam put-role-policy --role-name "$GW_ROLE_NAME" --policy-name agentcore-invoke \
  --policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":"bedrock-agentcore:InvokeAgentRuntime","Resource":"*"}]}'
GW_ROLE_ARN="arn:aws:iam::${ACCOUNT_ID}:role/$GW_ROLE_NAME"

AUTHZ="{\"customJWTAuthorizer\":{\"discoveryUrl\":\"$DISCOVERY_URL\",\"allowedClients\":[\"$COGNITO_CLIENT_ID\"],\"allowedScopes\":[\"$GATEWAY_NAME/invoke\"]}}"
GATEWAY_ID=$(aws bedrock-agentcore-control list-gateways --region "$AWS_REGION" --output json 2>/dev/null \
  | python3 -c "
import sys,json
d=json.load(sys.stdin)
for gw in d.get('gateways', d.get('items', [])):
    if gw.get('name')=='$GATEWAY_NAME':
        print(gw.get('gatewayId', gw.get('gatewayIdentifier',''))); break
" 2>/dev/null || echo "")
if [ -z "$GATEWAY_ID" ]; then
  OUT=$(aws bedrock-agentcore-control create-gateway --name "$GATEWAY_NAME" \
    --role-arn "$GW_ROLE_ARN" --protocol-type MCP --authorizer-type CUSTOM_JWT \
    --authorizer-configuration "$AUTHZ" --region "$AWS_REGION" --output json)
  GATEWAY_ID=$(echo "$OUT" | python3 -c "import sys,json;d=json.load(sys.stdin);print(d.get('gatewayId',d.get('gatewayIdentifier','')))")
  echo "  Gateway created: $GATEWAY_ID"
else
  echo "  Gateway exists: $GATEWAY_ID"
fi

echo "  Waiting for gateway to be active..."
for i in $(seq 1 30); do
  GW_STATUS=$(aws bedrock-agentcore-control get-gateway --gateway-identifier "$GATEWAY_ID" \
    --region "$AWS_REGION" --query 'status' --output text 2>/dev/null || echo "CREATING")
  { [ "$GW_STATUS" = "READY" ] || [ "$GW_STATUS" = "ACTIVE" ]; } && break
  sleep 10
done

TARGET_NAME="opensearch-mcp-target"
EXISTING_T=$(aws bedrock-agentcore-control list-gateway-targets --gateway-identifier "$GATEWAY_ID" \
  --region "$AWS_REGION" --output json 2>/dev/null | python3 -c "
import sys,json
d=json.load(sys.stdin)
for t in d.get('targets', d.get('items', [])):
    if t.get('name')=='$TARGET_NAME': print(t.get('targetId','')); break
" 2>/dev/null || echo "")
if [ -n "$EXISTING_T" ]; then
  aws bedrock-agentcore-control delete-gateway-target --gateway-identifier "$GATEWAY_ID" \
    --target-id "$EXISTING_T" --region "$AWS_REGION" 2>/dev/null || true
  sleep 8
fi

aws bedrock-agentcore-control create-gateway-target --gateway-identifier "$GATEWAY_ID" \
  --name "$TARGET_NAME" \
  --target-configuration "{\"mcp\":{\"mcpServer\":{\"endpoint\":\"https://bedrock-agentcore.$AWS_REGION.amazonaws.com/runtimes/$AGENT_ID/invocations?qualifier=DEFAULT&accountId=$ACCOUNT_ID\"}}}" \
  --credential-provider-configurations '[{"credentialProviderType":"GATEWAY_IAM_ROLE","credentialProvider":{"iamCredentialProvider":{"service":"bedrock-agentcore","region":"'"$AWS_REGION"'"}}}]' \
  --region "$AWS_REGION" >/dev/null 2>&1

echo "  Waiting for gateway target to be READY..."
for i in $(seq 1 30); do
  T_STATUS=$(aws bedrock-agentcore-control list-gateway-targets --gateway-identifier "$GATEWAY_ID" \
    --region "$AWS_REGION" --output json 2>/dev/null | python3 -c "
import sys,json
d=json.load(sys.stdin)
for t in d.get('targets', d.get('items', [])):
    if t.get('name')=='$TARGET_NAME': print(t.get('status','UNKNOWN')); break
" 2>/dev/null || echo "UNKNOWN")
  [ "$T_STATUS" = "READY" ] && break
  [ "$T_STATUS" = "FAILED" ] && { echo "  ERROR: target FAILED (runtime connectivity?)"; exit 1; }
  sleep 5
done

GATEWAY_URL="https://${GATEWAY_ID}.gateway.bedrock-agentcore.$AWS_REGION.amazonaws.com/mcp"

echo ""
echo "============================================"
echo " DONE. Register in the DevOps Agent console"
echo " (Agent space eu-west-1 -> MCP servers -> Add):"
echo "============================================"
echo "  Name:          opensearch-mcp"
echo "  MCP Server URL:$GATEWAY_URL"
echo "  Auth:          OAuth 2.0 (Client Credentials)"
echo "  Token URL:     $TOKEN_URL"
echo "  Client ID:     $COGNITO_CLIENT_ID"
echo "  Client Secret: $COGNITO_CLIENT_SECRET"
echo "  Scope:         $COGNITO_SCOPE"
echo "============================================"
