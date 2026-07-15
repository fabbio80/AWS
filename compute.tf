# ---------------------------------------------------------------------------
# Latest Amazon Linux 2023 AMI (via public SSM parameter)
# ---------------------------------------------------------------------------
data "aws_ssm_parameter" "al2023" {
  name = "/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"
}

locals {
  # Resident "analytics-batch" workload — a bounded CPU-intensive integrity job.
  # Installed once at boot. When run, it pins all vCPUs for a jittered duration.
  # Because it is a resident systemd unit, a CPU spike it causes has NO correlated
  # ssm:SendCommand in CloudTrail — it looks like a real scheduled job overloading
  # the box, not an on-demand fault injection.
  analytics_batch_sh = <<-BATCH
    #!/bin/bash
    # Bounded CPU-intensive checksum/integrity pass across all cores.
    DUR="$1"; [ -z "$DUR" ] && DUR=600
    J=$(( (RANDOM % (DUR * 3 / 10 + 1)) - DUR * 3 / 20 ))
    DUR=$(( DUR + J ))
    CORES=$(nproc)
    for c in $(seq 1 "$CORES"); do
      timeout "$DUR" bash -c 'while :; do sha256sum /dev/zero >/dev/null 2>&1 || true; done' &
    done
    wait
  BATCH

  analytics_batch_service = <<-SVC
    [Unit]
    Description=Analytics checksum batch
    [Service]
    Type=oneshot
    ExecStart=/usr/local/bin/analytics-batch ${var.chaos_workload_duration}
  SVC

  analytics_batch_timer = <<-TIMER
    [Unit]
    Description=Periodic analytics checksum batch
    [Timer]
    OnCalendar=${var.chaos_workload_oncalendar}
    Persistent=true
    [Install]
    WantedBy=timers.target
  TIMER

  # HTTP trigger: a realistic-looking endpoint served via Apache CGI. Hitting it
  # through the ALB launches the resident analytics-batch (CPU spike). No SSM at
  # all — the root cause looks like an expensive application endpoint under load.
  reports_cgi = <<-CGI
    #!/bin/bash
    echo "Status: 202 Accepted"
    echo "Content-Type: application/json"
    echo ""
    echo "{\"report\":\"queued\"}"
    setsid /usr/local/bin/analytics-batch </dev/null >/dev/null 2>&1 &
  CGI

  reports_conf = <<-CONF
    ScriptAlias "/api/reports/generate" "/var/www/cgi-bin/reports-generate"
    <Directory "/var/www/cgi-bin">
      Require all granted
      Options +ExecCGI
    </Directory>
  CONF

  user_data = <<-EOF
    #!/bin/bash
    set -euxo pipefail
    dnf -y install httpd amazon-cloudwatch-agent
    echo "<h1>${var.project_name} - private instance $(hostname -f)</h1>" > /var/www/html/index.html
    # Simulated failing application endpoint: GET /boom returns HTTP 503
    printf 'RewriteEngine On\nRewriteRule "^/boom$" - [R=503,L]\n' > /etc/httpd/conf.d/boom.conf
    systemctl enable --now httpd
    /opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl -a fetch-config -m ec2 -s -c ssm:${aws_ssm_parameter.cwagent.name}

    # --- Resident chaos/QA workload (systemd), gated by var.enable_chaos_workload ---
    CHAOS_ENABLED="${var.enable_chaos_workload}"
    if [ "$CHAOS_ENABLED" = "true" ]; then
      echo "${base64encode(local.analytics_batch_sh)}" | base64 -d > /usr/local/bin/analytics-batch
      chmod +x /usr/local/bin/analytics-batch
      echo "${base64encode(local.analytics_batch_service)}" | base64 -d > /etc/systemd/system/analytics-batch.service
      systemctl daemon-reload
      CHAOS_ONCALENDAR="${var.chaos_workload_oncalendar}"
      if [ -n "$CHAOS_ONCALENDAR" ]; then
        echo "${base64encode(local.analytics_batch_timer)}" | base64 -d > /etc/systemd/system/analytics-batch.timer
        systemctl daemon-reload
        systemctl enable --now analytics-batch.timer
      fi
      # HTTP trigger via ALB: expensive-looking report endpoint spawns the batch
      mkdir -p /var/www/cgi-bin
      echo "${base64encode(local.reports_cgi)}" | base64 -d > /var/www/cgi-bin/reports-generate
      chmod +x /var/www/cgi-bin/reports-generate
      echo "${base64encode(local.reports_conf)}" | base64 -d > /etc/httpd/conf.d/reports.conf
      systemctl reload httpd || systemctl restart httpd
    fi
  EOF
}

# ---------------------------------------------------------------------------
# Launch Template
# ---------------------------------------------------------------------------
resource "aws_launch_template" "app" {
  name_prefix   = "${var.project_name}-lt-"
  image_id      = data.aws_ssm_parameter.al2023.value
  instance_type = var.instance_type

  iam_instance_profile {
    arn = aws_iam_instance_profile.app.arn
  }

  vpc_security_group_ids = [aws_security_group.app.id]

  # Detailed monitoring => 1-minute EC2 metrics, so the 60s-period CPU alarm
  # (and target tracking) get enough datapoints to transition to ALARM.
  monitoring {
    enabled = true
  }

  # Unlimited credits so t3 CPU can sustain 100% during stress tests
  # (in "standard" mode, depleted credits cap CPU at baseline and it won't rise).
  credit_specification {
    cpu_credits = "unlimited"
  }

  # Enforce IMDSv2
  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  user_data = base64encode(local.user_data)

  tag_specifications {
    resource_type = "instance"
    tags = {
      Name = "${var.project_name}-app"
    }
  }

  lifecycle {
    create_before_destroy = true
    # Keep the current AMI pinned; the SSM param resolves to newer AL2023
    # images over time and we don't want an unrequested LT version bump.
    ignore_changes = [image_id]
  }
}

# ---------------------------------------------------------------------------
# Internal Application Load Balancer
# ---------------------------------------------------------------------------
resource "aws_lb" "app" {
  name               = "${var.project_name}-alb"
  internal           = true
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb.id]
  subnets            = aws_subnet.app[*].id

  tags = {
    Name = "${var.project_name}-alb"
  }
}

resource "aws_lb_target_group" "app" {
  name     = "${var.project_name}-tg"
  port     = 80
  protocol = "HTTP"
  vpc_id   = aws_vpc.this.id

  health_check {
    path                = "/"
    protocol            = "HTTP"
    matcher             = "200"
    interval            = 30
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }

  tags = {
    Name = "${var.project_name}-tg"
  }
}

resource "aws_lb_listener" "http" {
  load_balancer_arn = aws_lb.app.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.app.arn
  }
}

# ---------------------------------------------------------------------------
# Auto Scaling Group + target tracking on CPU
# ---------------------------------------------------------------------------
resource "aws_autoscaling_group" "app" {
  name                      = "${var.project_name}-asg"
  vpc_zone_identifier       = aws_subnet.app[*].id
  min_size                  = var.asg_min_size
  desired_capacity          = var.asg_desired_capacity
  max_size                  = var.asg_max_size
  target_group_arns         = [aws_lb_target_group.app.arn]
  health_check_type         = "ELB"
  health_check_grace_period = 120

  launch_template {
    id      = aws_launch_template.app.id
    version = "$Latest"
  }

  tag {
    key                 = "Name"
    value               = "${var.project_name}-app"
    propagate_at_launch = true
  }

  # default_tags does NOT apply to ASGs or ASG-launched instances, so set the
  # protection tag here and propagate it to launched instances.
  tag {
    key                 = "auto-delete"
    value               = "no"
    propagate_at_launch = true
  }

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_autoscaling_policy" "cpu_target_tracking" {
  name                   = "${var.project_name}-cpu-target-tracking"
  autoscaling_group_name = aws_autoscaling_group.app.name
  policy_type            = "TargetTrackingScaling"

  target_tracking_configuration {
    predefined_metric_specification {
      predefined_metric_type = "ASGAverageCPUUtilization"
    }
    target_value = var.cpu_target_value
  }
}

# ---------------------------------------------------------------------------
# Fast scale-in policy (kept). Removes one instance per invocation.
# NOTE: the private-app-ec2-low-cpu alarm that used to auto-trigger this was
# removed; invoke manually (aws autoscaling execute-policy) or wire another
# trigger to it.
# ---------------------------------------------------------------------------
resource "aws_autoscaling_policy" "scale_in" {
  name                   = "${var.project_name}-scale-in"
  autoscaling_group_name = aws_autoscaling_group.app.name
  policy_type            = "SimpleScaling"
  adjustment_type        = "ChangeInCapacity"
  scaling_adjustment     = -1
  cooldown               = 60
}
