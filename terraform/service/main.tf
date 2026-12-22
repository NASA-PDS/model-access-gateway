locals {
  alb_port = var.enable_https ? 443 : 80

  name_prefix  = "${var.venue}-${var.component}"
  ssm_prefix   = "/pds/${var.component}"
  litellm_port = 4000

  # Values published by the infra and iam modules.
  upstream_names = toset([
    "s3/config_bucket_name",
    "rds/db_endpoint",
    "rds/db_name",
    "rds/db_secret_arn",
    "rds/db_security_group_id",
    "ecs/master_key_secret_arn",
    "ecs/salt_key_secret_arn",
    "ecs/database_url_secret_arn",
    "iam/ecs_task_role_arn",
    "iam/ecs_task_execution_role_arn",
  ])
  upstream = { for k, p in data.aws_ssm_parameter.upstream : k => p.insecure_value }

  # "none" (published by infra) means the cluster password is RDS-managed and the container builds
  # DATABASE_URL from the RDS secret; otherwise ECS injects DATABASE_URL from the existing secret.
  database_url_from_secret = local.upstream["ecs/database_url_secret_arn"] != "none"

  db_environment = local.database_url_from_secret ? [] : [
    { name = "DB_SECRET_ARN", value = local.upstream["rds/db_secret_arn"] },
    { name = "DB_HOST", value = local.upstream["rds/db_endpoint"] },
    { name = "DB_PORT", value = "5432" },
    { name = "DB_NAME", value = local.upstream["rds/db_name"] },
  ]

  db_secrets = local.database_url_from_secret ? [
    { name = "DATABASE_URL", valueFrom = local.upstream["ecs/database_url_secret_arn"] }
  ] : []

  # ALB and target group names are limited to 32 characters. Longer prefixes are truncated and
  # suffixed with a hash of the full prefix so that names stay unique and stable.
  lb_name = length(local.name_prefix) <= 32 ? local.name_prefix : "${substr(local.name_prefix, 0, 23)}-${substr(sha1(local.name_prefix), 0, 8)}"

  # Uvicorn accepts X-Forwarded-For only from the load balancer (addresses in the VPC) and takes the
  # right-most address that is not a trusted proxy, so client-supplied values cannot forge the client IP.
  trusted_proxy_cidrs = join(",", sort(distinct(concat(
    [data.aws_vpc.this.cidr_block],
    [for a in data.aws_vpc.this.cidr_block_associations : a.cidr_block],
  ))))
}

data "aws_vpc" "this" {
  id = var.vpc_id
}

data "aws_acm_certificate" "this" {
  count = var.enable_https ? 1 : 0

  domain      = var.certificate_domain
  statuses    = ["ISSUED"]
  most_recent = true
}

data "aws_ssm_parameter" "upstream" {
  for_each = local.upstream_names

  name = "${local.ssm_prefix}/${each.key}"
}

# Load balancer: HTTPS only (or plain HTTP on port 80 when enable_https is false), reachable only from the
# allowed CIDR blocks, forwards to the tasks on the LiteLLM port.
resource "aws_security_group" "alb" {
  name        = "${local.name_prefix}-alb"
  description = "${var.enable_https ? "HTTPS" : "HTTP"} access to the ${local.name_prefix} load balancer"
  vpc_id      = var.vpc_id

  lifecycle {
    ignore_changes = [tags]
  }
}

resource "aws_vpc_security_group_ingress_rule" "alb_client" {
  for_each = toset(var.alb_ingress_cidr_blocks)

  security_group_id = aws_security_group.alb.id
  description       = "${var.enable_https ? "HTTPS" : "HTTP"} from ${each.key}"
  cidr_ipv4         = each.key
  ip_protocol       = "tcp"
  from_port         = local.alb_port
  to_port           = local.alb_port
}

moved {
  from = aws_vpc_security_group_ingress_rule.alb_https
  to   = aws_vpc_security_group_ingress_rule.alb_client
}

resource "aws_vpc_security_group_egress_rule" "alb_to_tasks" {
  security_group_id            = aws_security_group.alb.id
  description                  = "To the ECS tasks"
  referenced_security_group_id = aws_security_group.ecs_task.id
  ip_protocol                  = "tcp"
  from_port                    = local.litellm_port
  to_port                      = local.litellm_port
}

resource "aws_security_group" "ecs_task" {
  name        = "${local.name_prefix}-ecs-task"
  description = "${local.name_prefix} ECS tasks"
  vpc_id      = var.vpc_id

  lifecycle {
    ignore_changes = [tags]
  }
}

resource "aws_vpc_security_group_ingress_rule" "ecs_task_from_alb" {
  security_group_id            = aws_security_group.ecs_task.id
  description                  = "LiteLLM port from the load balancer"
  referenced_security_group_id = aws_security_group.alb.id
  ip_protocol                  = "tcp"
  from_port                    = local.litellm_port
  to_port                      = local.litellm_port
}

# Tasks need outbound access to Bedrock, Secrets Manager, S3, the image registry and the database.
resource "aws_vpc_security_group_egress_rule" "ecs_task_all" {
  security_group_id = aws_security_group.ecs_task.id
  description       = "All outbound traffic"
  cidr_ipv4         = "0.0.0.0/0"
  ip_protocol       = "-1"
}

# Added to the database security group owned by the infra module.
resource "aws_vpc_security_group_ingress_rule" "db_from_ecs_task" {
  security_group_id            = local.upstream["rds/db_security_group_id"]
  description                  = "PostgreSQL from the ${local.name_prefix} ECS tasks"
  referenced_security_group_id = aws_security_group.ecs_task.id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
}

resource "aws_lb" "this" {
  name                       = local.lb_name
  internal                   = var.alb_internal
  load_balancer_type         = "application"
  security_groups            = [aws_security_group.alb.id]
  subnets                    = var.alb_subnet_ids
  idle_timeout               = var.alb_idle_timeout_seconds
  drop_invalid_header_fields = true
}

resource "aws_lb_target_group" "this" {
  name        = local.lb_name
  port        = local.litellm_port
  protocol    = "HTTP"
  vpc_id      = var.vpc_id
  target_type = "ip"

  # /health/readiness is unauthenticated and cheap. Do not point the health check at /health:
  # it calls every configured model and incurs Bedrock costs.
  health_check {
    path                = "/health/readiness"
    port                = "traffic-port"
    protocol            = "HTTP"
    healthy_threshold   = 2
    unhealthy_threshold = 3
    interval            = 30
    timeout             = 10
    matcher             = "200"
  }
}

# Default: no port 80 listener, so clients must use HTTPS and API keys never cross the network in clear text.
resource "aws_lb_listener" "https" {
  count = var.enable_https ? 1 : 0

  load_balancer_arn = aws_lb.this.arn
  port              = 443
  protocol          = "HTTPS"
  ssl_policy        = var.ssl_policy
  certificate_arn   = data.aws_acm_certificate.this[0].arn

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.this.arn
  }
}

# enable_https = false: no certificate and no DNS name, clients use http://<alb_dns_name>. API keys and
# prompts cross the network in clear text, so keep alb_ingress_cidr_blocks tight (or the ALB internal).
resource "aws_lb_listener" "http" {
  count = var.enable_https ? 0 : 1

  load_balancer_arn = aws_lb.this.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.this.arn
  }
}

# Off by default: turning it on is the DNS cutover. To take over an existing record, import it
# first (see README.md, "Adopt an existing gateway").
resource "aws_route53_record" "this" {
  count = var.dns_enabled ? 1 : 0

  zone_id = var.route53_zone_id
  name    = var.dns_name
  type    = "A"

  alias {
    name                   = aws_lb.this.dns_name
    zone_id                = aws_lb.this.zone_id
    evaluate_target_health = false
  }
}

resource "aws_cloudwatch_log_group" "this" {
  name              = "/ecs/${local.name_prefix}"
  retention_in_days = var.log_retention_days
}

resource "aws_ecs_cluster" "this" {
  name = local.name_prefix
}

resource "aws_ecs_task_definition" "this" {
  family                   = local.name_prefix
  network_mode             = "awsvpc"
  requires_compatibilities = ["FARGATE"]
  cpu                      = var.task_cpu
  memory                   = var.task_memory
  execution_role_arn       = local.upstream["iam/ecs_task_execution_role_arn"]
  task_role_arn            = local.upstream["iam/ecs_task_role_arn"]

  runtime_platform {
    operating_system_family = "LINUX"
    cpu_architecture        = var.cpu_architecture
  }

  container_definitions = jsonencode([
    {
      name      = "litellm"
      image     = var.container_image
      essential = true

      portMappings = [
        { containerPort = local.litellm_port, protocol = "tcp" }
      ]

      environment = concat(local.db_environment, [
        { name = "LITELLM_CONFIG_BUCKET_NAME", value = local.upstream["s3/config_bucket_name"] },
        { name = "LITELLM_CONFIG_BUCKET_OBJECT_KEY", value = "config.yaml" },
        # Bedrock calls use the deployment region; config.yaml does not set region_name.
        { name = "AWS_DEFAULT_REGION", value = var.aws_region },
        { name = "AWS_REGION_NAME", value = var.aws_region },
        { name = "FORWARDED_ALLOW_IPS", value = local.trusted_proxy_cidrs }
      ])

      secrets = concat([
        { name = "LITELLM_MASTER_KEY", valueFrom = local.upstream["ecs/master_key_secret_arn"] },
        { name = "LITELLM_SALT_KEY", valueFrom = local.upstream["ecs/salt_key_secret_arn"] },
      ], local.db_secrets)

      logConfiguration = {
        logDriver = "awslogs"
        options = {
          "awslogs-group"         = aws_cloudwatch_log_group.this.name
          "awslogs-region"        = var.aws_region
          "awslogs-stream-prefix" = "litellm"
        }
      }
    }
  ])
}

resource "aws_ecs_service" "this" {
  name                              = local.name_prefix
  cluster                           = aws_ecs_cluster.this.id
  task_definition                   = aws_ecs_task_definition.this.arn
  desired_count                     = var.desired_count
  launch_type                       = "FARGATE"
  health_check_grace_period_seconds = var.health_check_grace_period_seconds

  network_configuration {
    subnets          = var.private_subnet_ids
    security_groups  = [aws_security_group.ecs_task.id]
    assign_public_ip = false
  }

  load_balancer {
    target_group_arn = aws_lb_target_group.this.arn
    container_name   = "litellm"
    container_port   = local.litellm_port
  }

  deployment_circuit_breaker {
    enable   = true
    rollback = true
  }

  depends_on = [aws_lb_listener.https, aws_lb_listener.http, aws_vpc_security_group_ingress_rule.db_from_ecs_task]
}
