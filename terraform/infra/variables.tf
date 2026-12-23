variable "aws_region" {
  description = "AWS region to deploy into."
  type        = string
  default     = "us-west-2"
}

variable "aws_profile" {
  description = "Optional AWS CLI profile used by the aws provider. When null, the default credential chain is used."
  type        = string
  default     = null
}

variable "tenant" {
  description = "Owner discipline node (tag value)."
  type        = string
}

variable "venue" {
  description = "Full venue identifier, used as the resource name prefix and the venue tag (pds-cds-dev, pds-cds-test or pds-cds-prod)."
  type        = string
}

variable "component" {
  description = "Component name (tag value and SSM/Secrets Manager path segment). Matches the GitHub repository name."
  type        = string
  default     = "model-access-gateway"
}

variable "managedby" {
  description = "Email address of the person (or team distribution list when cicd is cd) managing the resources."
  type        = string
}

variable "cicd" {
  description = "Deployment method tag."
  type        = string
  default     = "iac"

  validation {
    condition     = contains(["con", "cli", "iac", "manual", "cd"], var.cicd)
    error_message = "cicd must be one of: con, cli, iac, manual, cd."
  }
}

variable "vpc_id" {
  description = "ID of the VPC that hosts the database."
  type        = string

  validation {
    condition     = can(regex("^vpc-[0-9a-f]+$", var.vpc_id))
    error_message = "vpc_id must be a valid VPC ID beginning with vpc-."
  }
}

variable "private_subnet_ids" {
  description = "Private subnet IDs (at least two, in different AZs) for the database subnet group."
  type        = list(string)

  validation {
    condition     = length(var.private_subnet_ids) >= 2 && alltrue([for id in var.private_subnet_ids : can(regex("^subnet-[0-9a-f]+$", id))])
    error_message = "private_subnet_ids must contain at least two subnet IDs beginning with subnet-."
  }
}

variable "db_engine_version" {
  description = "Aurora PostgreSQL engine version. For an adopted cluster, set the full live version (for example \"17.9\")."
  type        = string
  default     = "17"
}

variable "db_instance_class" {
  description = "Instance class of the Aurora writer instance."
  type        = string
  default     = "db.t4g.medium"
}

variable "db_name" {
  description = "Name of the initial database created in the cluster. Set to null for an adopted cluster that was created without one (Aurora then uses \"postgres\")."
  type        = string
  default     = "litellm"
  nullable    = true
}

variable "db_master_username" {
  description = "Master username of the Aurora cluster. Unless database_url_secret_name is set, the password is generated and rotated by RDS in Secrets Manager."
  type        = string
  default     = "litellm"
}

variable "db_backup_retention_days" {
  description = "Number of days automated Aurora backups are retained."
  type        = number
  default     = 7
}

variable "db_deletion_protection" {
  description = "Whether deletion protection is enabled on the Aurora cluster. Set to false before terraform destroy."
  type        = bool
  default     = true
}

variable "db_copy_tags_to_snapshot" {
  description = "Whether tags on the Aurora cluster are copied to its snapshots."
  type        = bool
  default     = true
}

# --- Adopting an existing gateway ---------------------------------------------------------------
# The defaults build a new stack. To bring a hand-built gateway under Terraform, set these to the
# live names and import the cluster, the writer instance and the secrets (see README.md, "Adopt an
# existing gateway"). Several of these attributes force replacement when they differ from AWS.

variable "db_cluster_identifier" {
  description = "Identifier of the Aurora cluster. Null uses <venue>-<component>."
  type        = string
  default     = null
}

variable "db_instance_identifier" {
  description = "Identifier of the Aurora writer instance. Null uses <venue>-<component>-writer."
  type        = string
  default     = null
}

variable "db_subnet_group_name" {
  description = "Existing DB subnet group to use. Null creates a subnet group from private_subnet_ids."
  type        = string
  default     = null
}

variable "db_security_group_id" {
  description = "Existing security group to attach to the cluster. Null creates one."
  type        = string
  default     = null
}

variable "master_key_secret_name" {
  description = "Name of the Secrets Manager secret holding LITELLM_MASTER_KEY. Null uses /pds/<component>/ecs/master_key."
  type        = string
  default     = null
}

variable "salt_key_secret_name" {
  description = "Name of the Secrets Manager secret holding LITELLM_SALT_KEY. Null uses /pds/<component>/ecs/salt_key. LiteLLM encrypts stored credentials with this key; it must never change once the database holds data."
  type        = string
  default     = null
}

variable "database_url_secret_name" {
  description = "Name of an existing Secrets Manager secret holding the full DATABASE_URL. Null means the cluster password is managed by RDS (manage_master_user_password) and the container builds DATABASE_URL from the RDS-managed secret. Set this for an adopted cluster whose password is not managed by RDS: switching an existing cluster to RDS-managed passwords rotates the password and breaks every client that uses the old one."
  type        = string
  default     = null
}

variable "secret_recovery_window_days" {
  description = "Recovery window, in days, applied when the master key secret is deleted (0 deletes immediately, otherwise 7 to 30)."
  type        = number
  default     = 7
}
