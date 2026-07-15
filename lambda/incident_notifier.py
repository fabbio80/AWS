"""
On DevOps Agent investigation lifecycle events (EventBridge), sends a clean
formatted email via SES. On terminal events (COMPLETED/FAILED/TIMED_OUT) it
also creates a Systems Manager OpsItem and includes its console link — the
same pattern as the aws-samples health-event-impact-analyzer.
No SNS unsubscribe footer.
"""
import os
import boto3

_ses = boto3.client("ses")
_ssm = boto3.client("ssm")

TERMINAL = {"COMPLETED", "FAILED", "TIMED_OUT"}
PRIORITY_TO_SEVERITY = {"CRITICAL": "1", "HIGH": "2", "MEDIUM": "3", "LOW": "4", "MINIMAL": "4"}


def _create_opsitem(detail_type, status, priority, task_id, execution_id, space_id, account, region):
    severity = PRIORITY_TO_SEVERITY.get(priority, "3")
    title = f"DevOps Agent investigation {status} — {task_id[:8]}"
    description = (
        f"AWS DevOps Agent {detail_type}.\n"
        f"Status: {status} | Priority: {priority}\n"
        f"Task {task_id} / Execution {execution_id}\n"
        f"Agent space {space_id} in {account}/{region}."
    )
    resp = _ssm.create_ops_item(
        Title=title[:1020],
        Description=description[:1020],
        Source="DevOpsAgent",
        Severity=severity,
        Category="Availability",
        OperationalData={
            "task_id": {"Value": task_id, "Type": "SearchableString"},
            "execution_id": {"Value": execution_id, "Type": "String"},
            "agent_space_id": {"Value": space_id, "Type": "SearchableString"},
        },
    )
    return resp["OpsItemId"]


def handler(event, context):
    detail = event.get("detail", {}) or {}
    meta = detail.get("metadata", {}) or {}
    data = detail.get("data", {}) or {}

    detail_type = event.get("detail-type", "DevOps Agent event")
    task_id = meta.get("task_id", "")
    execution_id = meta.get("execution_id", "")
    space_id = meta.get("agent_space_id", "")
    status = data.get("status", "")
    priority = data.get("priority", "")
    updated = data.get("updated_at", "")
    region = event.get("region", os.environ.get("AWS_REGION", ""))
    account = event.get("account", "")

    # On terminal events, create an OpsItem and link to it (real, clickable URL).
    ops_line = ""
    if status in TERMINAL:
        try:
            ops_id = _create_opsitem(
                detail_type, status, priority, task_id, execution_id, space_id, account, region
            )
            ops_url = f"https://{region}.console.aws.amazon.com/systems-manager/opsitems/{ops_id}?region={region}"
            ops_line = f"OpsItem: {ops_url}\n"
        except Exception as exc:  # noqa: BLE001
            print(f"create_ops_item failed: {exc}")

    app_url = os.environ.get("APP_URL", "").strip()
    investigation_line = f"Investigation: {app_url}\n" if app_url else ""

    body = (
        f"AWS DevOps Agent — {detail_type}\n\n"
        f"Status:   {status}\n"
        f"Priority: {priority}\n"
        f"Updated:  {updated}\n\n"
        f"Task ID:      {task_id}\n"
        f"Execution ID: {execution_id}\n"
        f"Agent space:  {space_id}\n"
        f"Account/Region: {account} / {region}\n\n"
        f"{ops_line}"
        f"{investigation_line}"
        f"(locate task {task_id} to review the findings)\n"
    )

    sender = os.environ["SENDER"]
    recipient = os.environ["RECIPIENT"]

    _ses.send_email(
        Source=sender,
        Destination={"ToAddresses": [recipient]},
        Message={
            "Subject": {"Data": f"[DevOps Agent] {detail_type} — {status}"},
            "Body": {"Text": {"Data": body}},
        },
    )
    return {"ok": True}
