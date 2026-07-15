"""
Bridges CloudWatch alarms (via SNS) to the AWS DevOps Agent webhook.

For each SNS record it parses the CloudWatch alarm, builds an incident
payload, signs it with HMAC-SHA256 over "<timestamp>:<payload>", and POSTs
it to the DevOps Agent generic webhook.

Webhook URL + signing secret are read from a Secrets Manager secret whose
JSON is: {"url": "...", "secret": "..."}.
"""
import base64
import datetime
import hashlib
import hmac
import json
import os
import urllib.request

import boto3

_sm = boto3.client("secretsmanager")
_cache = {}


def _webhook():
    if not _cache:
        secret = json.loads(
            _sm.get_secret_value(SecretId=os.environ["WEBHOOK_SECRET_ARN"])["SecretString"]
        )
        _cache["url"] = secret["url"]
        _cache["secret"] = secret["secret"]
    return _cache["url"], _cache["secret"]


def _post(url, secret, payload_obj):
    payload = json.dumps(payload_obj)
    ts = datetime.datetime.utcnow().strftime("%Y-%m-%dT%H:%M:%S.000Z")
    signature = base64.b64encode(
        hmac.new(secret.encode("utf-8"), f"{ts}:{payload}".encode("utf-8"), hashlib.sha256).digest()
    ).decode("utf-8")

    req = urllib.request.Request(
        url,
        data=payload.encode("utf-8"),
        method="POST",
        headers={
            "Content-Type": "application/json",
            "x-amzn-event-timestamp": ts,
            "x-amzn-event-signature": signature,
        },
    )
    with urllib.request.urlopen(req, timeout=10) as resp:
        body = resp.read().decode("utf-8")
        print(f"webhook status={resp.status} body={body}")
        return resp.status


def handler(event, context):
    url, secret = _webhook()
    service = os.environ.get("SERVICE_NAME", "private-app")
    priority = os.environ.get("PRIORITY", "HIGH")

    for record in event.get("Records", []):
        raw = record.get("Sns", {}).get("Message", "{}")
        try:
            alarm = json.loads(raw)
        except (ValueError, TypeError):
            alarm = {}

        # Only fire on ALARM state to avoid triggering on OK transitions.
        if alarm.get("NewStateValue") and alarm.get("NewStateValue") != "ALARM":
            print(f"skip state={alarm.get('NewStateValue')} alarm={alarm.get('AlarmName')}")
            continue

        name = alarm.get("AlarmName", "CloudWatch Alarm")
        reason = alarm.get("NewStateReason", "")
        region = alarm.get("Region", os.environ.get("AWS_REGION", ""))
        account = alarm.get("AWSAccountId", "")
        trigger = alarm.get("Trigger", {}) or {}
        metric = trigger.get("MetricName", "")
        namespace = trigger.get("Namespace", "")

        payload_obj = {
            "eventType": "incident",
            "incidentId": f"cw-{name}-{int(datetime.datetime.utcnow().timestamp())}",
            "action": "created",
            "priority": priority,
            "title": f"CloudWatch alarm: {name}",
            "description": (
                f"{metric} ({namespace}) breached in account {account} region {region}. "
                f"Reason: {reason}"
            ),
            "timestamp": datetime.datetime.utcnow().strftime("%Y-%m-%dT%H:%M:%SZ"),
            "service": service,
            "data": {
                "metadata": {"region": region, "environment": "test"},
                "alarm": alarm,
            },
        }
        _post(url, secret, payload_obj)

    return {"ok": True}
