variable "region" {
  description = "AWS region for all resources."
  type        = string
  default     = "eu-west-1"
}

variable "project_name" {
  description = "Name prefix applied to all resources."
  type        = string
  default     = "private-app"
}

variable "vpc_cidr" {
  description = "CIDR block for the VPC."
  type        = string
  default     = "10.20.0.0/16"
}

variable "app_subnet_cidrs" {
  description = "CIDR blocks for the private application subnets (one per AZ)."
  type        = list(string)
  default     = ["10.20.1.0/24", "10.20.2.0/24"]
}

variable "data_subnet_cidrs" {
  description = "CIDR blocks for the private data subnets (one per AZ)."
  type        = list(string)
  default     = ["10.20.11.0/24", "10.20.12.0/24"]
}

variable "allowed_alb_cidr" {
  description = "Source CIDR allowed to reach the internal ALB on port 80. The ALB stays internal (no public endpoint); this /32 only matches traffic whose source IP is preserved as this address (e.g. VPN/Direct Connect)."
  type        = string
  default     = "213.39.48.34/32"
}

# ---------------------------------------------------------------------------
# Compute / Auto Scaling
# ---------------------------------------------------------------------------
variable "instance_type" {
  description = "EC2 instance type for the Auto Scaling Group (t3 family)."
  type        = string
  default     = "t3.micro"
}

variable "asg_min_size" {
  description = "Minimum number of instances in the ASG."
  type        = number
  default     = 2
}

variable "asg_desired_capacity" {
  description = "Desired number of instances in the ASG."
  type        = number
  default     = 2
}

variable "asg_max_size" {
  description = "Maximum number of instances in the ASG."
  type        = number
  default     = 6
}

variable "cpu_target_value" {
  description = "Target average CPU utilization (%) for the ASG scaling policy."
  type        = number
  default     = 60
}

# ---------------------------------------------------------------------------
# Resident chaos/QA workload (systemd) — realistic, non-attributable fault
# ---------------------------------------------------------------------------
variable "enable_chaos_workload" {
  description = "Install the resident 'analytics-batch' systemd workload on each instance (bounded CPU-intensive job). A CPU spike it causes has no correlated ssm:SendCommand, so it looks like an organic scheduled job rather than an on-demand fault injection."
  type        = bool
  default     = true
}

variable "chaos_workload_duration" {
  description = "Seconds a single analytics-batch run pins the vCPUs (jittered +/-15% at runtime)."
  type        = number
  default     = 600
}

variable "chaos_workload_oncalendar" {
  description = "systemd OnCalendar expression to auto-trigger analytics-batch on a schedule (e.g. '*-*-* 03:00:00'). Empty string = no timer; trigger manually with 'systemctl start analytics-batch.service'."
  type        = string
  default     = ""
}

variable "ec2_cpu_alarm_threshold" {
  description = "Threshold (%) for the EC2 high-CPU alarm. Fires as soon as ASG average CPU exceeds this."
  type        = number
  default     = 60
}

# ---------------------------------------------------------------------------
# RDS MySQL
# ---------------------------------------------------------------------------
variable "db_instance_class" {
  description = "RDS instance class for primary and read replica (t3 family)."
  type        = string
  default     = "db.t3.medium"
}

variable "db_engine_version" {
  description = "MySQL engine version."
  type        = string
  default     = "8.0"
}

variable "db_allocated_storage" {
  description = "Allocated storage in GiB for the RDS primary."
  type        = number
  default     = 20
}

variable "db_name" {
  description = "Initial database name."
  type        = string
  default     = "appdb"
}

variable "db_username" {
  description = "Master username for the RDS instance."
  type        = string
  default     = "admin"
}

variable "db_backup_retention_days" {
  description = "Backup retention in days. Must be > 0 to allow a read replica."
  type        = number
  default     = 7
}

# ---------------------------------------------------------------------------
# DevOps Agent trigger (CloudWatch Alarm -> SNS -> Lambda -> webhook)
# ---------------------------------------------------------------------------
variable "enable_devops_agent_trigger" {
  description = "Create the SNS + Lambda pipeline that calls the DevOps Agent webhook on alarm. Requires the webhook URL and secret below."
  type        = bool
  default     = false
}

variable "devops_agent_webhook_url" {
  description = "DevOps Agent generic webhook URL (from Agent Space -> Capabilities -> Webhook -> Generate). Required when enable_devops_agent_trigger = true."
  type        = string
  default     = ""
}

variable "devops_agent_webhook_secret" {
  description = "DevOps Agent webhook HMAC signing secret. Required when enable_devops_agent_trigger = true. Provide via TF_VAR_devops_agent_webhook_secret or a non-committed .tfvars."
  type        = string
  default     = ""
  sensitive   = true
}

# ---------------------------------------------------------------------------
# Logging + OpenSearch
# ---------------------------------------------------------------------------
variable "log_retention_days" {
  description = "Retention (days) for the application CloudWatch log group."
  type        = number
  default     = 7
}

variable "opensearch_engine_version" {
  description = "OpenSearch engine version. Verify it is a supported version in your region."
  type        = string
  default     = "OpenSearch_2.11"
}

variable "opensearch_instance_type" {
  description = "OpenSearch data node instance type."
  type        = string
  default     = "t3.small.search"
}

variable "opensearch_instance_count" {
  description = "Number of OpenSearch data nodes."
  type        = number
  default     = 2
}

variable "opensearch_volume_size" {
  description = "EBS volume size (GiB) per OpenSearch data node."
  type        = number
  default     = 20
}

variable "opensearch_index_name" {
  description = "Firehose destination index in OpenSearch."
  type        = string
  default     = "app-logs"
}

# ---------------------------------------------------------------------------
# Incident completion email (EventBridge -> SNS -> email, in us-east-1)
# ---------------------------------------------------------------------------
variable "enable_incident_email" {
  description = "Create the EventBridge->SNS->email notification for completed DevOps Agent investigations (us-east-1)."
  type        = bool
  default     = false
}

variable "incident_notification_email" {
  description = "Email address that receives investigation completion notifications."
  type        = string
  default     = ""
}

variable "agent_space_id" {
  description = "DevOps Agent space ID to filter EventBridge investigation events."
  type        = string
  default     = "7ec3c392-e5c7-49e0-a442-a8cbb4dc7fa6"
}

variable "devops_agent_app_url" {
  description = "Base URL of your DevOps Agent Operator Web App, included in the notification email so you can open the investigation (append/locate the task ID)."
  type        = string
  default     = ""
}

# ---------------------------------------------------------------------------
# Local (eu-west-1) DevOps Agent space
# ---------------------------------------------------------------------------
variable "enable_local_agent_space" {
  description = "Create a DevOps Agent space in eu-west-1 (co-located with the infra) via the awscc provider."
  type        = bool
  default     = false
}

variable "agent_space_name" {
  description = "Name of the eu-west-1 DevOps Agent space."
  type        = string
  default     = "private-app-eu"
}

variable "agent_space_description" {
  description = "Description of the eu-west-1 DevOps Agent space."
  type        = string
  default     = "DevOps Agent space co-located with the private-app infrastructure in eu-west-1"
}
