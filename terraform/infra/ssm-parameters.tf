# Cross-component interface (P13/P26): the iam and service modules read these instead of this module's state.
# SSM parameters cannot be empty, so "none" marks a value that does not apply to this deployment.
locals {
  published = {
    "s3/config_bucket_name"       = module.config_bucket.bucket_name
    "s3/config_bucket_arn"        = module.config_bucket.bucket_arn
    "rds/db_endpoint"             = aws_rds_cluster.this.endpoint
    "rds/db_name"                 = coalesce(var.db_name, "postgres")
    "rds/db_secret_arn"           = local.rds_managed_password ? aws_rds_cluster.this.master_user_secret[0].secret_arn : "none"
    "rds/db_security_group_id"    = local.db_security_group_id
    "ecs/master_key_secret_arn"   = aws_secretsmanager_secret.master_key.arn
    "ecs/salt_key_secret_arn"     = aws_secretsmanager_secret.salt_key.arn
    "ecs/database_url_secret_arn" = local.rds_managed_password ? "none" : data.aws_secretsmanager_secret.database_url[0].arn
  }
}

resource "aws_ssm_parameter" "published" {
  for_each = local.published

  name        = "${local.ssm_prefix}/${each.key}"
  type        = "String"
  value       = each.value
  description = "Published by the ${var.component} infra module."
}
