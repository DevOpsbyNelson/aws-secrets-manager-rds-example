# GitHub Actions deploy role (OIDC)

This OpenTofu folder creates the IAM role that `.github/workflows/deploy.yml` and `destroy.yml` assume through GitHub OIDC. The role gets short-lived credentials; no AWS keys are stored anywhere.

- **Trust:** only this repository's jobs running in the listed GitHub environments can assume it:
  - with GitHub's immutable subject: `repo:<owner>@<owner_id>/<repo>@<repo_id>:environment:<name>`;
  - otherwise: `repo:<owner>/<repo>:environment:<name>`.
- **Permissions:** least privilege for `infrastructure/`:
  - its state keys only (other keys in the bucket, including this folder's own state, stay out of reach);
  - RDS changes only on `<project>-<stage>-postgres*` instances, subnet groups, parameter groups and snapshots;
  - security groups and their rules; `ec2:Describe*` for the VPC/subnet lookup;
  - the RDS-managed master secrets (`rds!*`): created by RDS, and the role sets their **rotation schedule**;
  - the app user secrets (`<project>-<stage>-postgres-*`), including their rotation;
  - the app user's rotation function: AWS's `SecretsManagerRDSPostgreSQLRotationMultiUser` application, its CloudFormation stack `serverlessrepo-<project>-<stage>-postgres-rotation`, the Lambda function of the same name and the Secrets Manager VPC endpoint;
  - each stage's customer-managed KMS key: created only with the tag `Project=<project_name>`, managed only while it carries that tag, aliases only `alias/<project>-<stage>-postgres`;
  - the AWS-managed KMS keys, only through RDS and Secrets Manager;
  - the enhanced monitoring role `<project>-<stage>-postgres-monitoring`: it can only get AWS's `AmazonRDSEnhancedMonitoringRole` policy and only be passed to RDS monitoring;
  - IAM, only for: creating RDS's service-linked role (first use of RDS in an account), and the execution role the rotation stack creates for its function (`serverlessrepo-<project>-<stage>-postgres-rotation-*`, passable to Lambda only).
- **Policies:** the permissions are split into three managed policies attached to the role, `<role_name>-state-rds`, `<role_name>-network-kms` and `<role_name>-secrets-rotation`, because IAM limits a role's inline policies to 10,240 bytes in total. A test keeps each one under IAM's 6,144-character limit.
- **Session:** up to 2 hours, because creating or deleting a Multi-AZ instance can take a while.
- **OIDC provider:** `create_oidc_provider = true` creates it, `false` reuses the account's existing one (only one is allowed per account).

## How it is run: `.github/workflows/create_role.yml`

Manual: **Actions → Create Deploy Role → Run workflow**. It runs in the `aws-bootstrap` GitHub environment with the bootstrap role from its `AWS_BOOTSTRAP_ROLE_ARN` secret.

| Input | Default | Meaning |
|---|---|---|
| `action` | `plan` | `plan`, `apply` or `destroy` |
| `github_repository` | this repo | Repository allowed to deploy (`owner/repo`) |
| `role_name` | `github-actions-rds-postgres-deploy` | Name of the role |
| `project_name` | `app` | Must match `infrastructure/`'s `project_name` |
| `state_bucket` | `<project_name>-tfstate-<account id>` | Bucket for state, shared by this folder and `infrastructure/`; created if missing |
| `immutable_subject` | `true` | Use GitHub's immutable subject; the IDs are read from GitHub at run time |
| `create_oidc_provider` | `false` | Create the GitHub OIDC provider (only if the account has none) |
| `aws_region` | `us-east-1` | Region of the state bucket |

State keys in the bucket:
- `aws-role/terraform.tfstate` for this folder;
- `env:/<stage>/rds-postgres/terraform.tfstate` for `infrastructure/`, one per workspace.

`destroy` deletes the role and its policy without a preview. It leaves the OIDC provider (when reused), the bootstrap role, the state bucket and the databases alone.

## One-time setup in a new AWS account

1. **AWS console:** if the account has no GitHub provider yet, add it under **IAM → Identity providers → Add provider**: type **OpenID Connect**, URL `https://token.actions.githubusercontent.com`, audience `sts.amazonaws.com`.
2. **AWS console:** create the role **`github-actions-bootstrap`** under **IAM → Roles → Create role → Web identity** with that provider and audience, and the permissions `IAMFullAccess` and `AmazonS3FullAccess`. Then edit its trust policy so `token.actions.githubusercontent.com:sub` is `repo:<owner>/<repo>:environment:aws-bootstrap` (with the immutable subject: `repo:<owner>@<owner_id>/<repo>@<repo_id>:environment:aws-bootstrap`; check with `gh api repos/<owner>/<repo>/actions/oidc/customization/sub`).
3. **GitHub:** create the environment **`aws-bootstrap`** with required reviewers, deployment branch `main`, and the secret `AWS_BOOTSTRAP_ROLE_ARN`.
4. **GitHub:** run **Create Deploy Role** with `action = plan`, review, then again with `action = apply`.
5. **GitHub:** copy the values from the job summary: repository secret `AWS_DEPLOY_ROLE_ARN`, and `REMOTE_STORAGE_AWS_S3_BUCKET` / `_REGION` / `_S3_KEY` in each of `development`, `staging` and `production`.

## Running it locally (optional)

```bash
export AWS_PROFILE=<profile>   # credentials that can manage IAM
tofu init \
  -backend-config="bucket=<state bucket>" \
  -backend-config="key=aws-role/terraform.tfstate" \
  -backend-config="region=us-east-1"
tofu plan \
  -var 'github_repository=<owner>/<repo>' \
  -var 'state_bucket_names=["<state bucket>"]' \
  -var 'create_oidc_provider=false'
```

## Tests

```bash
tofu init -backend=false
tofu test   # mocked AWS provider: no credentials needed, nothing is created
```

They cover the trust policy (subjects, audience, immutable IDs, reused provider), the permission scoping (state keys, per-stage RDS ARNs, `rds!*` secrets with `RotateSecret`, per-stage app user secrets and rotation functions, no wildcard actions, IAM limited to RDS's service-linked role and the rotation function's role) and input validation.
