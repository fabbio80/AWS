# OpenSearch MCP → DevOps Agent (eu-west-1)

Connects the private `private-app-logs` OpenSearch domain to the eu-west-1
DevOps Agent space so the agent can query the httpd application logs in natural
language.

## How it differs from the aws-samples reference

The reference (`~/Downloads/osmcp`) authenticates to OpenSearch with HTTP basic
auth (username/password from a secret). Our domain has **no fine-grained access
control** — access is gated by VPC + Security Group + an IAM resource policy
(`es:ESHttp*`). So `main.py` here signs every request with **SigV4 (IAM)** using
the AgentCore Runtime execution role. No secret, no password.

## Architecture

```
DevOps Agent (eu-west-1)
   │  OAuth 2.0 client_credentials (Cognito)
   ▼
AgentCore Gateway (CUSTOM_JWT)  ──IAM SigV4──►  AgentCore Runtime (in VPC)
                                                   │ SigV4 (es)
                                                   ▼
                                        OpenSearch  private-app-logs
```

Only the Runtime → OpenSearch hop is inside the customer VPC (443, allowed by
the OpenSearch SG which permits the VPC CIDR). No NAT/IGW required.

## Files

| File | Purpose |
|------|---------|
| `main.py` | MCP server (SigV4 edition). Tools: `get_cluster_health`, `list_indices`, `search`, `get_index_mapping` |
| `pyproject.toml` | Runtime dependencies (`mcp`, `boto3`) |
| `setup-opensearch-mcp.sh` | Deploys Runtime + Cognito + Gateway, prints console registration values |
| `cleanup-opensearch-mcp.sh` | Tears down all AgentCore/Cognito/IAM resources created by setup |

## Prerequisites

- The `private-app` Terraform infra is applied (OpenSearch domain `private-app-logs`).
- AWS creds exported in your terminal, region eu-west-1.
- `pip3 install bedrock-agentcore-starter-toolkit`, awscli v2, python3.

## Run

```bash
cd opensearch-mcp
chmod +x setup-opensearch-mcp.sh
./setup-opensearch-mcp.sh
```

At the end it prints: MCP Server URL, Token URL, Client ID, Client Secret, Scope.
Register them in the DevOps Agent console (eu-west-1 agent space → MCP servers →
Add → OAuth 2.0 / Client Credentials).

## Try it

Ask the DevOps Agent:
- "What is the health of my OpenSearch cluster?"
- "List all indices in OpenSearch"
- "Search the httpd-logs index for status 503 in the last hour"

## Teardown

```bash
./cleanup-opensearch-mcp.sh
```

Then remove the `opensearch-mcp` MCP server entry from the DevOps Agent console.
