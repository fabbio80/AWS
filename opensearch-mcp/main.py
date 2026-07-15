"""
OpenSearch MCP server for the DevOps Agent — SigV4 (IAM) edition.

Unlike the aws-samples reference (which uses HTTP basic auth against an
OpenSearch domain with fine-grained access control), the private-app domain
`private-app-logs` is gated by VPC + Security Group + an IAM resource policy
(es:ESHttp*). Therefore this server signs every request with SigV4 using the
AgentCore Runtime execution role credentials (service "es"). No username or
password / no Secrets Manager lookup is needed.

Env vars (set at deploy time):
  OS_ENDPOINT : the domain VPC endpoint host, e.g.
                vpc-private-app-logs-xxxx.eu-west-1.es.amazonaws.com
  AWS_REGION  : region of the domain (eu-west-1)

Exposed MCP tools: get_cluster_health, list_indices, search, get_index_mapping
"""
import json
import os
import urllib.request

import boto3
from botocore.auth import SigV4Auth
from botocore.awsrequest import AWSRequest
from mcp.server.fastmcp import FastMCP

mcp = FastMCP(host="0.0.0.0", stateless_http=True)

REGION = os.environ.get("AWS_REGION", "eu-west-1")
OS_HOST = os.environ["OS_ENDPOINT"].replace("https://", "").rstrip("/")
_SERVICE = "es"
_session = boto3.Session()


def _os_request(path, method="GET", body=None):
    """Send a SigV4-signed request to the OpenSearch domain."""
    url = f"https://{OS_HOST}{path}"
    data = body.encode() if body else None

    # Sign with the Runtime execution role credentials.
    aws_req = AWSRequest(
        method=method,
        url=url,
        data=data,
        headers={"Content-Type": "application/json"},
    )
    SigV4Auth(_session.get_credentials(), _SERVICE, REGION).add_auth(aws_req)

    req = urllib.request.Request(
        url, data=data, method=method, headers=dict(aws_req.headers)
    )
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.loads(resp.read().decode())


@mcp.tool()
def get_cluster_health() -> str:
    """Get OpenSearch cluster health status."""
    return json.dumps(_os_request("/_cluster/health"), indent=2)


@mcp.tool()
def list_indices() -> str:
    """List all indices with document counts and size."""
    result = _os_request("/_cat/indices?format=json")
    return json.dumps(
        [
            {
                "index": i["index"],
                "health": i.get("health", ""),
                "docs": i.get("docs.count", "0"),
                "size": i.get("store.size", "0"),
            }
            for i in result
            if not i["index"].startswith(".")
        ],
        indent=2,
    )


@mcp.tool()
def search(index: str, query: str, size: int = 10) -> str:
    """Search an index. Args: index=index name, query=Lucene query string, size=max results."""
    body = json.dumps({"query": {"query_string": {"query": query}}, "size": size})
    hits = _os_request(f"/{index}/_search", method="POST", body=body).get("hits", {})
    return json.dumps(
        {
            "total": hits.get("total", {}).get("value", 0),
            "hits": [h["_source"] for h in hits.get("hits", [])],
        },
        indent=2,
    )


@mcp.tool()
def get_index_mapping(index: str) -> str:
    """Get field mapping/schema for an index."""
    return json.dumps(_os_request(f"/{index}/_mapping"), indent=2)


app = mcp.streamable_http_app()

if __name__ == "__main__":
    mcp.run(transport="streamable-http")
