# Private Application Infrastructure + DevOps Agent demo (eu-west-1)

Fully private AWS environment provisioned with Terraform. **No Internet Gateway and no NAT Gateway** — the VPC has no path to or from the public internet. AWS service access is provided exclusively through VPC endpoints.

It also wires an end-to-end **incident pipeline** for the AWS DevOps Agent: CloudWatch alarms → SNS → Lambda → DevOps Agent webhook (investigation), plus application logging into OpenSearch and an email when an investigation completes.

## What gets created

| Layer | Resources |
|-------|-----------|
| **Network** | VPC `10.20.0.0/16`, 2 AZs, private app subnets + private data subnets, single private route table (no `0.0.0.0/0` route) |
| **Endpoints** | S3 gateway endpoint (free, enables `dnf`); interface endpoints for `ssm`, `ssmmessages`, `ec2messages`, `secretsmanager`, `logs` |
| **Compute** | Launch Template (Amazon Linux 2023, IMDSv2, detailed monitoring, CloudWatch Agent, `/boom` failing endpoint), Auto Scaling Group (`t3.micro`, 2/2/6), internal ALB + target group + HTTP listener |
| **Chaos/QA** | Resident `analytics-batch` systemd workload + `/api/reports/generate` ALB-triggerable CGI endpoint for realistic (non-attributable) CPU faults (gated by `enable_chaos_workload`) |
| **Scaling** | Target tracking policy on `ASGAverageCPUUtilization` (target 60%) |
| **Database** | RDS MySQL 8.0 primary (`db.t3.medium`, encrypted, private, backups on, `prevent_destroy`) + 1 read replica |
| **Logging** | CloudWatch log group `/private-app/httpd`; Firehose → OpenSearch (VPC) + S3 backup |
| **Search** | OpenSearch domain in VPC (`t3.small.search` ×2, encrypted, HTTPS, private) |
| **Monitoring** | CloudWatch dashboard + alarms: EC2 CPU, RDS CPU, RDS replica lag, ALB 5xx, ALB unhealthy hosts, app-errors (log metric filter) |
| **DevOps Agent trigger** | SNS + Lambda that signs an HMAC incident and POSTs the DevOps Agent webhook (gated by `enable_devops_agent_trigger`) |
| **Local agent space** | DevOps Agent space in eu-west-1 via the `awscc` provider + IAM roles + operator app + account association (gated by `enable_local_agent_space`) |
| **Incident email** | EventBridge (eu-west-1) → SNS → email on investigation lifecycle events (gated by `enable_incident_email`) |
| **Tagging** | `auto-delete = no` applied to all taggable resources via provider `default_tags` (protects against auto-cleanup) |
| **Secrets** | RDS master password + DevOps Agent webhook, in Secrets Manager |
| **IAM** | EC2 role: SSM + CloudWatch Agent + read DB secret; Firehose, CWL→Firehose, Lambda roles |

## Access model

- No public IPs, no bastion, no SSH exposed. Everything is private.
- Administer instances via **SSM Session Manager** (over the interface endpoints).
- OpenSearch is reachable only from inside the VPC (SSM port forwarding, VPN, or Direct Connect).
- The internal ALB accepts port 80 from **the whole VPC CIDR** (`var.vpc_cidr`) **and** the allowed source `/32` (`var.allowed_alb_cidr`, for VPN/Direct Connect). This makes it reachable from an in-VPC client such as a **VPC CloudShell** environment without an SSM tunnel.

> ⚠️ **Security-group descriptions are immutable in AWS.** Never edit the `description` of an existing `aws_security_group` — Terraform would force a **destroy/replace**, which fails with `InvalidGroup.Duplicate` (name reuse + dependencies). Add/adjust **rules** only; leave the SG-level `description` unchanged.

## Design notes for a no-NAT / no-IGW VPC

- Amazon Linux package repos are hosted in regional S3, so the **S3 gateway endpoint** lets `dnf install` work without internet. You can also host your own RPMs/binaries in an S3 bucket and pull them via the same endpoint — no NAT needed.
- The `logs` interface endpoint is required for the CloudWatch Agent to ship logs in a no-internet VPC.
- The DevOps Agent trigger Lambda runs **outside** the VPC, so it can reach the webhook endpoint over HTTPS.
- `backup_retention_period` > 0 because a read replica requires backups on the source.

## Usage

```bash
terraform init
terraform plan
terraform apply
```

Adjust sizing, versions and feature flags in `terraform.tfvars`.

> ⚠️ **Before apply:** confirm `terraform plan` shows **no `-/+` on the RDS** (guarded by `storage_encrypted` + `prevent_destroy`). If it does, stop and investigate.
>
> ⚠️ **After apply:** run an **instance refresh** so existing instances pick up detailed monitoring, the CloudWatch Agent and the `/boom` endpoint (new instances already have them):
> ```bash
> aws autoscaling start-instance-refresh --region eu-west-1 --auto-scaling-group-name private-app-asg --preferences '{"MinHealthyPercentage":50,"InstanceWarmup":60}'
> ```

## DevOps Agent incident pipeline

```
load / fault  →  CloudWatch alarm (ALARM)  →  SNS  →  Lambda (HMAC sign)  →  DevOps Agent webhook  →  investigation
                                                                                                          │
                                       investigation lifecycle → EventBridge (eu-west-1) → SNS → email
```

Everything is now **eu-west-1**: infra, alarms, trigger Lambda, the DevOps Agent space, EventBridge events and the incident email are all co-located. No cross-region hop.

### Local DevOps Agent space (`enable_local_agent_space = true`)

Creates a DevOps Agent space in eu-west-1 via the `awscc` provider (agent space + operator app + `DevOpsAgentRole-AgentSpace-*` / `DevOpsAgentRole-WebappAdmin-*` roles + account association as `monitor`). A 30s `time_sleep` covers IAM propagation.

> Terraform creates the space and operator app, but **does not generate the HMAC webhook** — that is a console/CLI step. After `apply`, generate the webhook for the new eu-west-1 space, then set `devops_agent_webhook_url` (+ secret) in `terraform.tfvars` so the trigger Lambda posts to the local agent.

### Enabling the trigger (`enable_devops_agent_trigger = true`)

1. Generate a **generic HMAC webhook** in the DevOps Agent console (Agent Space → Capabilities → Webhook → Generate).
2. Put URL + secret in `terraform.tfvars` (demo) or via `TF_VAR_devops_agent_webhook_secret`.
3. `terraform apply` — creates the Secrets Manager webhook secret, SNS topic, Lambda, and wires `alarm_actions`.

### Incident email (`enable_incident_email = true`)

- Set `incident_notification_email` in `terraform.tfvars`.
- EventBridge rule matches investigation lifecycle events (`Investigation Created` / `In Progress` / `Completed` / `Failed` / `Timed Out`) from `aws.aidevops` and routes to SNS.
- The email body is formatted via an EventBridge **input transformer** (built with `jsonencode` so the `InputTemplate` is valid JSON) — status, priority, task/execution/space IDs, and the Operator Web App URL (`devops_agent_app_url`).
- After apply, **confirm the SNS subscription** from the email AWS sends (otherwise no notifications arrive).
- SNS email always appends an unsubscribe footer that cannot be removed; for a fully clean email, switch to SES via a notifier Lambda.

## Application logging & OpenSearch

End-to-end log flow from the EC2 instances to OpenSearch (and on to the DevOps Agent):

```
[httpd on EC2]  /var/log/httpd/{access,error}_log
      │  CloudWatch Agent (config from SSM param AmazonCloudWatch-private-app-cwagent)
      ▼
[CloudWatch Logs]  /private-app/httpd   (streams {instance_id}/access, {instance_id}/error)
      │  subscription filter "private-app-to-firehose" (role private-app-cwl-to-firehose)
      │  NOTE: CloudWatch Logs delivers records gzip-compressed, wrapped in a logEvents[] JSON envelope
      ▼
[Kinesis Firehose]  private-app-logs-to-opensearch   (DirectPut, in-VPC ENI, buffer 300s/5MB)
      │  _bulk over HTTPS/443, SigV4 (role private-app-firehose-role, es:ESHttp*)   ├──►  [S3 backup]  private-app-firehose-backup-<acct>  (FailedDocumentsOnly)
      ▼
[OpenSearch]  private-app-logs (VPC, private, encrypted)  →  index app-logs
      │  MCP tools: list_indices / search / get_index_mapping / get_cluster_health
      ▼
[DevOps Agent]  (via the opensearch-mcp AgentCore Gateway, SigV4 from the Runtime role)
```

**Hop by hop:**

1. **httpd → files** — Apache on the ASG instances writes `access_log`/`error_log`. `GET /boom` returns HTTP 503 (mod_rewrite in user_data); ELB health checks on `/` return 200.
2. **CloudWatch Agent → CloudWatch Logs** — installed via user_data, config from SSM param `AmazonCloudWatch-private-app-cwagent`, ships both files to log group `/private-app/httpd` (7-day retention). Instance role has `CloudWatchAgentServerPolicy`.
3. **Subscription filter → Firehose** — filter pattern `""` (all events) forwards to the Firehose stream via role `private-app-cwl-to-firehose` (`logs.eu-west-1.amazonaws.com`). CloudWatch Logs delivers records **gzip-compressed and wrapped in a `logEvents[]` JSON envelope**.
4. **Firehose → OpenSearch** — `private-app-logs-to-opensearch` (DirectPut) buffers 300s/5MB, then `_bulk`-indexes into `app-logs` over 443 in-VPC, SigV4-signed by `private-app-firehose-role`. Failed docs go to the S3 backup bucket (`FailedDocumentsOnly`). Delivery/backup errors are logged to `/aws/kinesisfirehose/private-app-logs-to-opensearch` (streams `OpenSearchDelivery`, `S3Backup`).
5. **OpenSearch** — VPC-private, encrypted, green cluster; index `app-logs` (`var.opensearch_index_name`) is auto-created on first document. Access gated by VPC + SG (permissive `es:ESHttp*` resource policy for the demo).
6. **DevOps Agent** — reads `app-logs` through the `opensearch-mcp` MCP server (AgentCore Runtime in-VPC → Gateway with Cognito OAuth). See `opensearch-mcp/README.md`.

OpenSearch Dashboards (built-in, no Grafana needed) is VPC-only. Open it from your laptop with the helper script (SSM port-forward tunnel through an app instance — auto-discovers the endpoint and instance, then opens the browser):

```bash
./open-opensearch-dashboards.sh          # tunnel + browser on https://localhost:8443/_dashboards/
```

Requires the Session Manager plugin (`brew install --cask session-manager-plugin`). In Dashboards, create an index pattern `app-logs*` (choose "I don't want to use the time filter"), then use **Discover**; the httpd line is under the nested field `logEvents.message`.

The DevOps Agent also reads the same logs natively from **CloudWatch Logs**; OpenSearch is not a built-in agent source, hence the MCP server.

> ⚠️ **Known pitfall (CloudWatch Logs → Firehose → OpenSearch):** because CloudWatch Logs pushes **gzip-compressed** records wrapped in a `logEvents[]` envelope, Firehose must **decompress and extract the message** before indexing — otherwise OpenSearch can't index the payload and delivery silently fails (records come in, `DeliveryToAmazonOpenSearchService.*` metrics stay empty, `DataFreshness` plateaus at the buffer interval). Fix with the Firehose native "Decompress source records from CloudWatch Logs" + message extraction, or a Lambda processor. Firehose error logging (enabled above) surfaces the exact rejection reason in `/aws/kinesisfirehose/private-app-logs-to-opensearch`.

## Updating the allowed ALB source IP

The internal ALB accepts inbound only from `allowed_alb_cidr` (your IP `/32`).

**Preferred (no drift):** update `terraform.tfvars` and re-apply.

**Quick, runtime-only (CloudShell):**
```bash
./update-alb-ingress.sh 213.39.48.34   # /32 added automatically
```
Resolves `private-app-alb-sg`, revokes existing port-80 ingress, authorizes only the given `/32`.

> ⚠️ In CloudShell `curl checkip.amazonaws.com` returns CloudShell's IP, not yours — get your client IP from a browser and pass it.
> ⚠️ The CLI change drifts from Terraform state; keep `allowed_alb_cidr` in sync.

## Testing / chaos (load generation)

Helper scripts run from **AWS CloudShell** after `terraform apply`. All use SSM Run Command (everything is private) and pass parameters as JSON.

### EC2 auto-scaling test — `test-ec2-scaling.sh`

Stresses EC2 CPU (one `yes` per vCPU inside a transient systemd unit) so the alarm fires and the ASG scales.

```bash
./test-ec2-scaling.sh start 900   # stress for 15 min
./test-ec2-scaling.sh verify      # real load average via SSM (proves the load runs)
./test-ec2-scaling.sh monitor     # watch desired/running climb toward max (6)
./test-ec2-scaling.sh stop        # STOP the stress
```

### RDS CPU test — `test-rds-cpu.sh`

Drives RDS CPU with a server-side time-bounded stored procedure (`cpu_burn`) called on N persistent connections from an app instance — continuous load, not bursty.

```bash
./test-rds-cpu.sh 4 300    # 4 workers for 5 minutes
./test-rds-cpu.sh monitor  # RDS CPUUtilization (last 15 min)
```
Self-terminates after the duration. To STOP early:
```bash
aws ssm send-command --region eu-west-1 --document-name AWS-RunShellScript \
  --targets "Key=tag:Name,Values=private-app-app" \
  --parameters '{"commands":["pkill -x mysql || pkill -x mariadb || true"]}'
```

### Application problem — `simulate-app-error.sh`

Hits `/boom` (returns HTTP 503) on the instances → 503s in the httpd logs → metric filter → `app-errors` alarm → DevOps Agent. Also lands in OpenSearch.

```bash
./simulate-app-error.sh 300      # generate 300 HTTP 503s
./simulate-app-error.sh monitor  # app-errors alarm state
```
Self-terminates after N requests (finite loop) — no stop needed.

> This is the **obvious** fault: `/boom` + `curl` from `::1` are trivially recognized as a synthetic test. For realistic root-cause exercises use the Tier-2 tools below.

## Realistic fault injection (Tier-2)

The scripts above are deliberately obvious. The Tier-2 tools make the fault emerge from an **organic internal cause**, so the DevOps Agent has to do real root-cause analysis instead of spotting a synthetic tell. They are kept **separate by domain**: one for infrastructure (EC2 resources), one for the application (5xx into OpenSearch).

### Infrastructure fault (EC2) — `simulate-ec2-fault.sh`

The fault is generated by an **internal process** consuming a resource (not an external config change). Confined to the EC2 tier.

```bash
./simulate-ec2-fault.sh cpu 600       # internal CPU-bound process ('metrics-aggregator') per vCPU
./simulate-ec2-fault.sh memory 300    # internal process allocating memory until OOM kills httpd
./simulate-ec2-fault.sh resident start  # STEALTH trigger of the resident systemd workload (see below)
./simulate-ec2-fault.sh stop          # kill the injected process
./simulate-ec2-fault.sh monitor       # EC2 CPU + unhealthy-hosts alarm state
```
- The SSM comment is neutral (`SSM_COMMENT`, default `Scheduled analytics checksum batch`) and the duration is jittered ±20% — the earlier version leaked `internal-process fault injection` into CloudTrail and used a round `600`, which the agent flagged instantly.
- `cpu`/`memory` still ship the workload via SSM, so CloudTrail records the command body. For a fault with **no correlated `ssm:SendCommand`**, use the resident workload below.

### Resident workload + HTTP trigger (baked into the launch template)

Gated by `enable_chaos_workload` (default `true`). Installed once at boot, so a CPU spike it causes looks like an organic scheduled job, not an on-demand injection.

- **`analytics-batch`** — `/usr/local/bin/analytics-batch`, a bounded CPU-intensive job, wired as a systemd unit `analytics-batch.service`.
- **`/api/reports/generate`** — a realistic Apache CGI endpoint. Hitting it **through the ALB** launches `analytics-batch` on the instance that serves the request. No SSM at all.

Three ways to trigger, from most to least stealthy:

1. **HTTP via ALB** (most realistic — looks like an expensive application endpoint under load). The ALB is internal, so run this from **inside the VPC** — a **VPC CloudShell** environment (attached to an app subnet + an SG allowed by the ALB SG) is the simplest option now that the ALB SG admits the whole VPC CIDR:
   ```bash
   # from a VPC CloudShell (or any in-VPC client)
   for i in $(seq 1 20); do curl -s -o /dev/null -X POST \
     http://internal-private-app-alb-317084179.eu-west-1.elb.amazonaws.com/api/reports/generate; done
   ```
   A single call returns `{"report":"queued"}` and spikes only the instance it lands on; the ALB round-robins, so call **several times** to hit both instances and push the ASG **average** CPU past 60%. The `POST /api/reports/generate` requests also flow into OpenSearch.

   No VPC CloudShell? Tunnel to the ALB with SSM port forwarding through an app instance (`AWS-StartPortForwardingSessionToRemoteHost`, remote host = ALB DNS, remote port 80) and curl `localhost`.

   **Monitor the spike:**
   ```bash
   # alarm state
   aws cloudwatch describe-alarms --region eu-west-1 --alarm-names private-app-ec2-high-cpu \
     --query 'MetricAlarms[0].{State:StateValue,Reason:StateReason}' --output json
   # ASG average/max CPU, last 10 min
   aws cloudwatch get-metric-statistics --region eu-west-1 --namespace AWS/EC2 \
     --metric-name CPUUtilization --dimensions Name=AutoScalingGroupName,Value=private-app-asg \
     --start-time $(date -u -d '-10 min' +%Y-%m-%dT%H:%M:%SZ) --end-time $(date -u +%Y-%m-%dT%H:%M:%SZ) \
     --period 60 --statistics Average Maximum --output table
   # confirm the process on the instances
   aws ssm send-command --region eu-west-1 --document-name AWS-RunShellScript \
     --targets "Key=tag:Name,Values=private-app-app" \
     --parameters '{"commands":["pgrep -af analytics-batch || echo no-proc"]}' --query 'Command.CommandId' --output text
   ```
   When `private-app-ec2-high-cpu` goes to `ALARM`, the incident pipeline auto-starts a DevOps Agent investigation.
2. **systemd timer** (zero SendCommand) — set `chaos_workload_oncalendar` (e.g. `"*-*-* 03:00:00"`) and apply; the spike fires on schedule.
3. **`simulate-ec2-fault.sh resident start`** — SSM payload is a benign `systemctl start analytics-batch.service` (no busy-loop in the command).

Related variables (`terraform.tfvars`): `enable_chaos_workload`, `chaos_workload_duration`, `chaos_workload_oncalendar`.

> ⚠️ Requires **apply + instance refresh** — existing instances don't have the resident workload/endpoint until refreshed (the ASG uses launch template `$Latest`).

### Application fault (5xx → OpenSearch) — `simulate-app-fault.sh`

Organic 503s with a real root cause, instead of the `/boom` synthetic. Apache reverse-proxies a realistic path `/api/orders` to an internal backend (`orders-api`); killing the backend produces genuine 503s that flow to OpenSearch. Traffic is driven through the ALB with a browser User-Agent (no `::1`, no `curl`-to-`/boom` tell).

```bash
./simulate-app-fault.sh setup         # install backend + proxy + realistic traffic
./simulate-app-fault.sh fault 300     # kill the backend -> organic 503s on /api/orders (auto-recovers)
./simulate-app-fault.sh recover       # restart the backend (back to 200)
./simulate-app-fault.sh stop          # cleanup backend, traffic, proxy conf
./simulate-app-fault.sh monitor       # app-errors / unhealthy-hosts alarm state
```
Root cause the agent should find: the `orders-api` backend process died → Apache returns 503 for `/api/orders`.

> Requires `mod_proxy`/`mod_proxy_http` (default on Amazon Linux 2023 httpd). Runtime-only via SSM — no Terraform change or instance refresh needed.

### Prerequisites

- Infrastructure applied and instances registered in SSM.
- CloudShell principal with: `ssm:SendCommand`, `ssm:ListCommandInvocations`, `secretsmanager:GetSecretValue`, `ec2:DescribeInstances`, `autoscaling:*Describe*` / `StartInstanceRefresh`, `cloudwatch:*`.

### Notes

- Alarms only fire with **1-minute metrics** (detailed monitoring) — run the instance refresh after apply.
- Alarms are tuned for a fast demo: **EC2 CPU** fires at `ec2_cpu_alarm_threshold` (default **60%**) after **1 datapoint**; **RDS CPU** fires at **60%** after **1 datapoint**.
- The RDS test does **not** trigger the ASG (scaling is tied to EC2 CPU).

## Cost awareness

No NAT, but the following incur cost: RDS primary + read replica, OpenSearch (`t3.small.search` ×2 + EBS), the internal ALB, interface endpoints (per AZ/hour), Firehose, and the Lambda. Review `terraform plan` before applying and run `terraform destroy` when done.

> Note: the RDS instances have `prevent_destroy = true`. To tear down, remove that lifecycle block first, then `terraform destroy`.
