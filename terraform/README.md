# model-access-gateway Terraform

Deploys the LiteLLM proxy ("model-access-gateway") that fronts Amazon Bedrock models for developer tools such as Claude Code.

Resources are named `<venue>-<component>[-<purpose>]`, for example `pds-cds-dev-model-access-gateway`. Shared values are published to SSM under `/pds/<component>/<service>/<parameter_name>`, and the LiteLLM master and salt keys live in Secrets Manager at `/pds/<component>/ecs/master_key` and `/pds/<component>/ecs/salt_key`. `<component>` is the GitHub repository name (`model-access-gateway`).

| Root module | Owns | State key |
|---|---|---|
| `infra/` | Config S3 bucket, Aurora PostgreSQL, master and salt key secret containers, database security group and subnet group | `model-access-gateway/infra.tfstate` |
| `iam/` | ECS task and task-execution roles (IAM is isolated per P19) | `model-access-gateway/iam.tfstate` |
| `service/` | ALB with an HTTPS-only listener, target group, ECS cluster/service/task definition, security groups, log group, optional Route 53 alias record | `model-access-gateway/service.tfstate` |

Apply order: `infra`, `iam`, then `service`. Modules exchange values through SSM, never through state.

## Deploy

All variable values live in the Terragrunt configuration in `cds-infra-deploy` (`venues/<venue>/model-access-gateway/`), not in this repository. The S3 backend settings come from that repository's `root.hcl`.

```bash
cd $CDS_INFRA_DEPLOY_DIR/venues/dev/model-access-gateway
terragrunt run --all plan
terragrunt run --all apply
```

To work on a single module, run `terragrunt plan` / `terragrunt apply` from `venues/dev/model-access-gateway/<module>`.

## Set the master and salt keys

Terraform creates the Secrets Manager secrets but not their values, so the keys never enter Terraform state. After applying `infra`, and before applying `service`:

```bash
aws secretsmanager put-secret-value \
  --secret-id /pds/model-access-gateway/ecs/master_key \
  --secret-string "sk-$(openssl rand -hex 24)"
aws secretsmanager put-secret-value \
  --secret-id /pds/model-access-gateway/ecs/salt_key \
  --secret-string "sk-$(openssl rand -hex 24)"
```

The master key is also the `admin` password for the LiteLLM UI. LiteLLM encrypts the model credentials it stores in the database with the salt key: never change the salt key once the database holds data, or LiteLLM can no longer read them.

## HTTPS and DNS

By default (`enable_https = true`) the load balancer listens on 443 only (no port 80), with the ACM certificate named by `certificate_domain` (it must exist and be `ISSUED`) and the TLS policy in `ssl_policy`. `alb_ingress_cidr_blocks` limits who can connect.

The Route 53 alias record is off by default (`dns_enabled = false`), so a new stack can be tested before it takes traffic. To test it, point the hostname at the new load balancer for one request only:

```bash
ip=$(dig +short <alb_dns_name> | head -1)
curl --resolve <hostname>:443:$ip https://<hostname>/health/readiness
```

Setting `dns_enabled = true` (with `route53_zone_id` and `dns_name`) is the cutover.

### Without a certificate or DNS name (HTTP)

When no certificate can be issued (for example in an account that may not create one), set `enable_https = false`. `certificate_domain` and the DNS variables are then not needed (leave `dns_enabled = false`). The load balancer serves plain HTTP on port 80, and `alb_ingress_cidr_blocks` opens port 80 instead of 443. Clients use `http://<alb_dns_name>` (from the `alb_dns_name` output or SSM `/pds/<component>/alb/dns_name`).

API keys and prompts then cross the network unencrypted. Keep `alb_ingress_cidr_blocks` as narrow as possible, prefer `alb_internal = true`, and use it for testing only. For HTTPS without your own domain, put a CloudFront distribution in front of the load balancer. Switching `enable_https` replaces the listener, so expect a short interruption.

`scripts/smoke-test.sh <venue>` (no hostname) tests this mode.

## Adopt an existing gateway

To bring a gateway that was built by hand under Terraform without losing its keys, users and spend history, keep its database and secrets and build the rest new next to it:

1. In the `infra` inputs, set the live values. Each of these forces replacement (or breaks the live gateway) if it differs from AWS: `db_cluster_identifier`, `db_instance_identifier`, `db_name` (`null` if the cluster has no initial database), `db_master_username`, `db_subnet_group_name`, `db_security_group_id`, `db_engine_version` (full version), and the secret names `master_key_secret_name`, `salt_key_secret_name` and `database_url_secret_name`. Set the same three secret names in the `iam` inputs.
2. Set `database_url_secret_name` if the cluster password is not managed by RDS. Without it, the module turns on RDS-managed passwords, which rotates the password and cuts off every client that still uses the old one.
3. Take a manual snapshot of the cluster.
4. Import the cluster, the writer instance and the master and salt key secrets into `infra` (`aws_rds_cluster.this`, `aws_rds_cluster_instance.writer`, `aws_secretsmanager_secret.master_key`, `aws_secretsmanager_secret.salt_key`). The subnet group and the security group are only referenced, not imported.
5. Plan `infra`. Do not apply unless the plan shows no replacement and no destroy for the cluster, the instance or the secrets.
6. Apply `infra`, `iam` and `service` with `dns_enabled = false`. The new service runs next to the old one on the same database. Both must run the same LiteLLM version, so that no migration runs.
7. Test the new load balancer (see "HTTPS and DNS").
8. Cutover: import the existing alias record into `aws_route53_record.this[0]` (ID `<zone_id>_<hostname>_A`), set `dns_enabled = true`, check that the plan changes only the alias target, and apply. To roll back, point the record at the old load balancer again.
9. Remove the old load balancer and ECS service when the new stack has run for a while.

## Smoke test

After `service` is applied (the first start applies database migrations and can take a few minutes):

```bash
bash scripts/smoke-test.sh dev <hostname>
```

The HTTPS checks connect to the venue's load balancer (from SSM) with `<hostname>`, so the certificate is verified and the test also works before the cutover.

## Destroy and recreate

`infra` enables Aurora deletion protection, takes a final snapshot on delete, and sets `prevent_destroy` on the cluster, the writer instance and the master and salt key secrets. To destroy, remove `prevent_destroy` from those resources, set `db_deletion_protection = false` and apply, then destroy. Secrets are deleted with a recovery window (`secret_recovery_window_days`, default 7); set it to `0` before destroying if the name must be reused immediately.
