locals {
  name_prefix = "${var.venue}-${var.component}"
  ssm_prefix  = "/pds/${var.component}"

  cluster_identifier  = coalesce(var.db_cluster_identifier, local.name_prefix)
  instance_identifier = coalesce(var.db_instance_identifier, "${local.name_prefix}-writer")
  master_key_name     = coalesce(var.master_key_secret_name, "${local.ssm_prefix}/ecs/master_key")
  salt_key_name       = coalesce(var.salt_key_secret_name, "${local.ssm_prefix}/ecs/salt_key")

  # RDS manages the password unless an existing DATABASE_URL secret is given (adopted cluster).
  rds_managed_password = var.database_url_secret_name == null

  db_subnet_group_name = var.db_subnet_group_name != null ? var.db_subnet_group_name : aws_db_subnet_group.this[0].name
  db_security_group_id = var.db_security_group_id != null ? var.db_security_group_id : aws_security_group.rds[0].id
}

data "aws_partition" "current" {}

# HTTPS only on the config bucket.
data "aws_iam_policy_document" "config_bucket" {
  statement {
    sid     = "DenyInsecureTransport"
    effect  = "Deny"
    actions = ["s3:*"]
    resources = [
      "arn:${data.aws_partition.current.partition}:s3:::${local.name_prefix}-config",
      "arn:${data.aws_partition.current.partition}:s3:::${local.name_prefix}-config/*",
    ]

    principals {
      type        = "*"
      identifiers = ["*"]
    }

    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

# Bucket holding the LiteLLM config.yaml read by the container at startup.
# Server access logging is intentionally disabled (no log bucket is provisioned for this component).
module "config_bucket" {
  source = "git@github.com:NASA-PDS/pdc-tf-modules.git//terraform/modules/s3/bucket?ref=v1.1.0"

  bucket_name   = "${local.name_prefix}-config"
  versioning    = "Enabled"
  bucket_policy = data.aws_iam_policy_document.config_bucket.json # the module's default "" is rejected by S3

  required_tags = {
    tenant    = var.tenant
    venue     = var.venue
    component = var.component
    managedby = var.managedby
    cicd      = var.cicd
  }
}

# LiteLLM trusts X-Forwarded-For only from the load balancer, which has addresses in the VPC.
data "aws_vpc" "this" {
  id = var.vpc_id
}

# A plain resource, not the pdc-tf-modules s3/object module: that module uploads a file path
# only, and the config is rendered from a template.
resource "aws_s3_object" "config" {
  bucket = module.config_bucket.bucket_id
  key    = "config.yaml"
  content = templatefile("${path.module}/config.yaml.tftpl", {
    trusted_proxy_ranges = jsonencode(sort(distinct(concat(
      [data.aws_vpc.this.cidr_block],
      [for a in data.aws_vpc.this.cidr_block_associations : a.cidr_block],
    ))))
  })
}

moved {
  from = module.config_object.aws_s3_object.object
  to   = aws_s3_object.config
}

# Containers only: the values are set out-of-band so they never land in Terraform state.
# See README.md ("Set the master key") for the command.
# prevent_destroy: losing either key locks every user out (master key) or makes the stored
# credentials unreadable (salt key).
resource "aws_secretsmanager_secret" "master_key" {
  name                    = local.master_key_name
  description             = "LiteLLM master key (admin password and root API key) for ${local.name_prefix}."
  recovery_window_in_days = var.secret_recovery_window_days

  lifecycle {
    prevent_destroy = true
    ignore_changes  = [description]
  }
}

resource "aws_secretsmanager_secret" "salt_key" {
  name                    = local.salt_key_name
  description             = "LiteLLM salt key (encrypts credentials stored in the database) for ${local.name_prefix}. Never change it once the database holds data."
  recovery_window_in_days = var.secret_recovery_window_days

  lifecycle {
    prevent_destroy = true
    ignore_changes  = [description]
  }
}

# Adopted clusters only: the existing secret with the full DATABASE_URL. Managed out-of-band.
data "aws_secretsmanager_secret" "database_url" {
  count = local.rds_managed_password ? 0 : 1

  name = var.database_url_secret_name
}

# Ingress from the ECS tasks is added by the service module, which owns the tasks' security group.
resource "aws_security_group" "rds" {
  count = var.db_security_group_id == null ? 1 : 0

  name        = "${local.name_prefix}-rds"
  description = "Aurora PostgreSQL for ${local.name_prefix}"
  vpc_id      = var.vpc_id

  lifecycle {
    ignore_changes = [tags]
  }
}

resource "aws_db_subnet_group" "this" {
  count = var.db_subnet_group_name == null ? 1 : 0

  name       = local.name_prefix
  subnet_ids = var.private_subnet_ids
}

resource "aws_rds_cluster" "this" {
  cluster_identifier          = local.cluster_identifier
  engine                      = "aurora-postgresql"
  engine_version              = var.db_engine_version
  database_name               = var.db_name
  master_username             = var.db_master_username
  manage_master_user_password = local.rds_managed_password ? true : null
  storage_encrypted           = true
  backup_retention_period     = var.db_backup_retention_days
  deletion_protection         = var.db_deletion_protection
  copy_tags_to_snapshot       = var.db_copy_tags_to_snapshot
  db_subnet_group_name        = local.db_subnet_group_name
  vpc_security_group_ids      = [local.db_security_group_id]

  # A unique, creation-time snapshot name keeps destroy/recreate cycles from colliding with older final snapshots.
  skip_final_snapshot       = false
  final_snapshot_identifier = "${local.name_prefix}-final-${formatdate("YYYYMMDDhhmmss", timestamp())}"

  # master_password: an adopted cluster keeps its out-of-band password (held in DATABASE_URL).
  lifecycle {
    prevent_destroy = true
    ignore_changes  = [final_snapshot_identifier, master_password]
  }
}

resource "aws_rds_cluster_instance" "writer" {
  identifier           = local.instance_identifier
  cluster_identifier   = aws_rds_cluster.this.id
  instance_class       = var.db_instance_class
  engine               = aws_rds_cluster.this.engine
  engine_version       = aws_rds_cluster.this.engine_version
  db_subnet_group_name = local.db_subnet_group_name
  publicly_accessible  = false

  lifecycle {
    prevent_destroy = true
  }
}

# Keep existing deployments (created before these became optional) from planning a destroy.
moved {
  from = aws_security_group.rds
  to   = aws_security_group.rds[0]
}

moved {
  from = aws_db_subnet_group.this
  to   = aws_db_subnet_group.this[0]
}
