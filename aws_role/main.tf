data "aws_caller_identity" "current" {}

locals {
  github_oidc_host = "token.actions.githubusercontent.com"
  account_id       = data.aws_caller_identity.current.account_id

  oidc_provider_arn = var.create_oidc_provider ? aws_iam_openid_connect_provider.github[0].arn : data.aws_iam_openid_connect_provider.github[0].arn

  # GitHub puts "repo:<repository>:environment:<name>" in the token's sub claim for jobs that use
  # `environment:`, so only those deploy jobs can assume the role. With GitHub's immutable subject
  # the repository part also carries the numeric IDs: "<owner>@<owner_id>/<repo>@<repo_id>".
  subject_repository = var.github_repository_id == null ? var.github_repository : format(
    "%s@%d/%s@%d",
    split("/", var.github_repository)[0], var.github_repository_owner_id,
    split("/", var.github_repository)[1], var.github_repository_id,
  )
  allowed_subjects = [for env in var.github_environments : "repo:${local.subject_repository}:environment:${env}"]

  state_bucket_arns = [for b in var.state_bucket_names : "arn:aws:s3:::${b}"]

  # infrastructure/ names everything <project>-<stage>-postgres...
  name_prefixes = [for env in var.github_environments : "${var.project_name}-${env}-postgres"]
  rds_arn       = "arn:aws:rds:*:${local.account_id}"

  # The app user's rotation function: SAR deploys it as a CloudFormation stack named
  # "<SAR prefix><prefix>-rotation", which creates the Lambda function and its IAM role. SAR uses
  # "aws-serverless-repository-" (seen in AWS); "serverlessrepo-" is what the provider documents.
  sar_stack_prefixes    = ["aws-serverless-repository-", "serverlessrepo-"]
  rotation_names        = [for p in local.name_prefixes : "${p}-rotation"]
  rotation_function_arn = [for n in local.rotation_names : "arn:aws:lambda:*:${local.account_id}:function:${n}"]
  rotation_stack_arns = flatten([for n in local.rotation_names : [
    for sp in local.sar_stack_prefixes : "arn:aws:cloudformation:*:${local.account_id}:stack/${sp}${n}/*"
  ]])
  # CloudFormation names the function's role <stack name>-<logical id>-<random>, truncated to 64
  # characters, so only the SAR prefix is predictable. The statements using it also require the
  # call to come through CloudFormation (aws:CalledVia), i.e. from the rotation stacks.
  rotation_role_arns   = [for sp in local.sar_stack_prefixes : "arn:aws:iam::${local.account_id}:role/${sp}*"]
  rotation_application = "arn:aws:serverlessrepo:us-east-1:297356227824:applications/SecretsManagerRDSPostgreSQLRotationMultiUser"

  monitoring_role_arns = [for p in local.name_prefixes : "arn:aws:iam::${local.account_id}:role/${p}-monitoring"]
  flow_logs_role_arns  = [for p in local.name_prefixes : "arn:aws:iam::${local.account_id}:role/${p}-flow-logs"]

  bootstrap_names = [for p in local.name_prefixes : "${p}-db-bootstrap"]
  # Invoke is authorized against the qualified ARN (function:<name>:$LATEST), hence the :* entry.
  bootstrap_function_arns = flatten([for n in local.bootstrap_names : ["arn:aws:lambda:*:${local.account_id}:function:${n}", "arn:aws:lambda:*:${local.account_id}:function:${n}:*"]])
  bootstrap_role_arns     = [for n in local.bootstrap_names : "arn:aws:iam::${local.account_id}:role/${n}"]
}

# One GitHub OIDC provider per AWS account. With create_oidc_provider = false the existing one is used.
resource "aws_iam_openid_connect_provider" "github" {
  count = var.create_oidc_provider ? 1 : 0

  url            = "https://${local.github_oidc_host}"
  client_id_list = ["sts.amazonaws.com"]
}

data "aws_iam_openid_connect_provider" "github" {
  count = var.create_oidc_provider ? 0 : 1

  url = "https://${local.github_oidc_host}"
}

resource "aws_iam_role" "deploy" {
  name                 = var.role_name
  description          = "Assumed by GitHub Actions (${var.github_repository}) via OIDC to deploy ${var.project_name} RDS PostgreSQL."
  max_session_duration = var.max_session_duration

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "GitHubActionsOIDC"
      Effect    = "Allow"
      Principal = { Federated = local.oidc_provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "${local.github_oidc_host}:aud" = "sts.amazonaws.com"
          "${local.github_oidc_host}:sub" = local.allowed_subjects
        }
      }
    }]
  })
}

# Least privilege for infrastructure/: its state, the stages' RDS resources, network, KMS key,
# secrets and the app user's rotation function.
#
# IAM caps inline policies at 10,240 bytes per role in total, so the statements are split into
# managed policies (6,144 characters each, up to 10 per role) by area. tests/role.tftest.hcl
# checks every statement lands in exactly one policy and that each stays under the limit.
locals {
  deploy_statements = [
    {
      Sid      = "StateList"
      Effect   = "Allow"
      Action   = ["s3:ListBucket"]
      Resource = local.state_bucket_arns
    },
    {
      # Workspace states (env:/<stage>/<key>), the default-workspace key and their .tflock lock files.
      # Other keys in the bucket (e.g. this role's own state) stay out of reach.
      Sid    = "StateObjects"
      Effect = "Allow"
      Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
      Resource = flatten([for arn in local.state_bucket_arns : [
        "${arn}/env:/*",
        "${arn}/${var.deploy_state_key}",
        "${arn}/${var.deploy_state_key}.tflock",
      ]])
    },
    {
      # Engine catalog lookups: these actions don't support resource-level permissions.
      Sid      = "RdsCatalogRead"
      Effect   = "Allow"
      Action   = ["rds:DescribeDBEngineVersions", "rds:DescribeOrderableDBInstanceOptions"]
      Resource = "*"
    },
    {
      # The provider reads an instance by its resource ID (dbi-resource-id filter), which IAM
      # authorizes against every instance ARN of the account. Read-only.
      Sid      = "RdsDescribeInstances"
      Effect   = "Allow"
      Action   = ["rds:DescribeDBInstances"]
      Resource = "${local.rds_arn}:db:*"
    },
    {
      # Reads of this project's own resources only.
      Sid    = "RdsRead"
      Effect = "Allow"
      Action = [
        "rds:DescribeDBInstances",
        "rds:DescribeDBSubnetGroups",
        "rds:DescribeDBParameterGroups",
        "rds:DescribeDBParameters",
        "rds:DescribeDBSnapshots",
        "rds:ListTagsForResource",
      ]
      Resource = flatten([for p in local.name_prefixes : [
        "${local.rds_arn}:db:${p}",
        "${local.rds_arn}:subgrp:${p}",
        "${local.rds_arn}:pg:${p}*",
        "${local.rds_arn}:snapshot:${p}*",
      ]])
    },
    {
      # Only this project's per-stage instances, subnet groups, parameter groups and final snapshots.
      Sid    = "RdsManage"
      Effect = "Allow"
      Action = [
        "rds:CreateDBInstance",
        "rds:ModifyDBInstance",
        "rds:DeleteDBInstance",
        "rds:RebootDBInstance",
        "rds:CreateDBSnapshot",
        "rds:CreateDBSubnetGroup",
        "rds:ModifyDBSubnetGroup",
        "rds:DeleteDBSubnetGroup",
        "rds:CreateDBParameterGroup",
        "rds:ModifyDBParameterGroup",
        "rds:DeleteDBParameterGroup",
        "rds:AddTagsToResource",
        "rds:RemoveTagsFromResource",
      ]
      Resource = flatten([for p in local.name_prefixes : [
        "${local.rds_arn}:db:${p}",
        "${local.rds_arn}:subgrp:${p}",
        "${local.rds_arn}:pg:${p}*",
        "${local.rds_arn}:snapshot:${p}*",
      ]])
    },
    {
      # CreateDBInstance is also authorized against the default option group it attaches.
      Sid      = "RdsDefaultOptionGroup"
      Effect   = "Allow"
      Action   = ["rds:CreateDBInstance", "rds:ModifyDBInstance"]
      Resource = "${local.rds_arn}:og:default:postgres-*"
    },
    {
      # RDS creates the master secret (rds!db-...) on the role's behalf; the role sets its rotation schedule.
      Sid    = "MasterUserSecret"
      Effect = "Allow"
      Action = [
        "secretsmanager:CreateSecret",
        "secretsmanager:TagResource",
        "secretsmanager:DescribeSecret",
        "secretsmanager:RotateSecret",
        "secretsmanager:CancelRotateSecret",
        "secretsmanager:DeleteSecret",
      ]
      Resource = "arn:aws:secretsmanager:*:${local.account_id}:secret:rds!*"
    },
    {
      # Each stage's customer-managed key is created tagged Project=<project_name> (provider default_tags).
      Sid       = "KmsCreateProjectKey"
      Effect    = "Allow"
      Action    = ["kms:CreateKey"]
      Resource  = "*" # CreateKey has no resource to scope to; the tag condition limits it
      Condition = { StringEquals = { "aws:RequestTag/Project" = var.project_name } }
    },
    {
      Sid       = "KmsTagProjectKey"
      Effect    = "Allow"
      Action    = ["kms:TagResource"]
      Resource  = "arn:aws:kms:*:${local.account_id}:key/*"
      Condition = { StringEquals = { "aws:RequestTag/Project" = var.project_name } }
    },
    {
      # Manage only keys carrying this project's tag.
      Sid    = "KmsManageProjectKeys"
      Effect = "Allow"
      Action = [
        "kms:DescribeKey",
        "kms:GetKeyPolicy",
        "kms:PutKeyPolicy",
        "kms:GetKeyRotationStatus",
        "kms:EnableKeyRotation",
        "kms:ListResourceTags",
        "kms:UntagResource",
        "kms:ScheduleKeyDeletion",
        "kms:CreateAlias",
        "kms:DeleteAlias",
        "kms:UpdateAlias",
        "kms:CreateGrant",
        "kms:Encrypt",
        "kms:Decrypt",
        "kms:GenerateDataKey",
      ]
      Resource  = "arn:aws:kms:*:${local.account_id}:key/*"
      Condition = { StringEquals = { "aws:ResourceTag/Project" = var.project_name } }
    },
    {
      Sid    = "KmsProjectAliases"
      Effect = "Allow"
      Action = ["kms:CreateAlias", "kms:DeleteAlias", "kms:UpdateAlias"]
      # alias/<prefix> (database key) and alias/<prefix>-flow-logs (network key)
      Resource = flatten([for p in local.name_prefixes : ["arn:aws:kms:*:${local.account_id}:alias/${p}", "arn:aws:kms:*:${local.account_id}:alias/${p}-*"]])
    },
    {
      Sid      = "KmsListAliases"
      Effect   = "Allow"
      Action   = ["kms:ListAliases"]
      Resource = "*" # no resource-level permissions
    },
    {
      # Encrypted storage and the master secret use the AWS-managed KMS keys, only through RDS/Secrets Manager.
      Sid      = "KmsViaServices"
      Effect   = "Allow"
      Action   = ["kms:DescribeKey", "kms:CreateGrant", "kms:Decrypt", "kms:GenerateDataKey"]
      Resource = "arn:aws:kms:*:${local.account_id}:key/*"
      Condition = {
        StringLike = {
          "kms:ViaService" = ["rds.*.amazonaws.com", "secretsmanager.*.amazonaws.com"]
        }
      }
    },
    {
      # EC2 Describe actions don't support resource-level permissions.
      Sid    = "Ec2Read"
      Effect = "Allow"
      Action = [
        "ec2:DescribeAccountAttributes",
        "ec2:DescribeAvailabilityZones",
        "ec2:DescribeVpcs",
        "ec2:DescribeVpcAttribute",
        "ec2:DescribeSubnets",
        "ec2:DescribeSecurityGroups",
        "ec2:DescribeSecurityGroupRules",
        "ec2:DescribeNetworkInterfaces",
        "ec2:DescribeVpcEndpoints",
        "ec2:DescribeVpcEndpointServices",
        "ec2:DescribePrefixLists",
        "ec2:DescribeRouteTables", # a VPC reads its main route table, network ACL and flow logs
        "ec2:DescribeNetworkAcls",
        "ec2:DescribeFlowLogs",
      ]
      Resource = "*"
    },
    {
      Sid    = "SecurityGroups"
      Effect = "Allow"
      Action = [
        "ec2:CreateSecurityGroup",
        "ec2:DeleteSecurityGroup",
        "ec2:AuthorizeSecurityGroupIngress",
        "ec2:AuthorizeSecurityGroupEgress",
        "ec2:RevokeSecurityGroupIngress",
        "ec2:RevokeSecurityGroupEgress",
        "ec2:ModifySecurityGroupRules",
        "ec2:UpdateSecurityGroupRuleDescriptionsIngress",
        "ec2:UpdateSecurityGroupRuleDescriptionsEgress",
        "ec2:CreateTags",
        "ec2:DeleteTags",
      ]
      Resource = [
        "arn:aws:ec2:*:${local.account_id}:security-group/*",
        "arn:aws:ec2:*:${local.account_id}:security-group-rule/*",
        "arn:aws:ec2:*:${local.account_id}:vpc/*",
      ]
    },
    {
      # The app user's own secret (<prefix>-<app_username>): created with the initial password,
      # then rotated by the function. GetSecretValue is needed because the provider reads the version back.
      Sid    = "AppUserSecret"
      Effect = "Allow"
      Action = [
        "secretsmanager:CreateSecret",
        "secretsmanager:DeleteSecret",
        "secretsmanager:DescribeSecret",
        "secretsmanager:UpdateSecret",
        "secretsmanager:PutSecretValue",
        "secretsmanager:GetSecretValue",
        "secretsmanager:ListSecretVersionIds",
        "secretsmanager:GetResourcePolicy",
        "secretsmanager:TagResource",
        "secretsmanager:UntagResource",
        "secretsmanager:RotateSecret",
        "secretsmanager:CancelRotateSecret",
      ]
      Resource = [for p in local.name_prefixes : "arn:aws:secretsmanager:*:${local.account_id}:secret:${p}-*"]
    },
    {
      Sid      = "RotationApplication"
      Effect   = "Allow"
      Action   = ["serverlessrepo:GetApplication", "serverlessrepo:CreateCloudFormationChangeSet", "serverlessrepo:CreateCloudFormationTemplate", "serverlessrepo:GetCloudFormationTemplate"]
      Resource = local.rotation_application
    },
    {
      # SAR hands CloudFormation a template and code from its own bucket.
      Sid      = "RotationApplicationArtifacts"
      Effect   = "Allow"
      Action   = ["s3:GetObject"]
      Resource = "arn:aws:s3:::awsserverlessrepo-changesets*/*"
    },
    {
      Sid    = "RotationStack"
      Effect = "Allow"
      Action = [
        "cloudformation:CreateChangeSet",
        "cloudformation:DescribeChangeSet",
        "cloudformation:ExecuteChangeSet",
        "cloudformation:DeleteChangeSet",
        "cloudformation:DescribeStacks",
        "cloudformation:DescribeStackEvents",
        "cloudformation:DescribeStackResources",
        "cloudformation:ListStackResources",
        "cloudformation:GetTemplate",
        "cloudformation:GetTemplateSummary",
        "cloudformation:DeleteStack",
        "cloudformation:TagResource",
      ]
      Resource = concat(local.rotation_stack_arns, ["arn:aws:cloudformation:*:aws:transform/Serverless-2016-10-31"])
    },
    {
      # The stack creates the function with the caller's permissions.
      Sid    = "RotationFunction"
      Effect = "Allow"
      Action = [
        "lambda:CreateFunction",
        "lambda:DeleteFunction",
        "lambda:GetFunction",
        "lambda:GetFunctionConfiguration",
        "lambda:UpdateFunctionCode",
        "lambda:UpdateFunctionConfiguration",
        "lambda:AddPermission",
        "lambda:RemovePermission",
        "lambda:GetPolicy",
        "lambda:InvokeFunction", # turning rotation on test-runs the function
        "lambda:TagResource",
        "lambda:UntagResource",
        "lambda:ListTags",
      ]
      Resource = local.rotation_function_arn
    },
    {
      # Read-only: the Rotate Secret workflow shows the rotation function's logs (steps and ARNs, no passwords).
      Sid      = "RotationFunctionLogs"
      Effect   = "Allow"
      Action   = ["logs:FilterLogEvents"]
      Resource = [for n in local.rotation_names : "arn:aws:logs:*:${local.account_id}:log-group:/aws/lambda/${n}:*"]
    },
    {
      Sid      = "RotationFunctionLayers"
      Effect   = "Allow"
      Action   = ["lambda:GetLayerVersion"]
      Resource = "arn:aws:lambda:*:*:layer:*"
    },
    {
      # Only the execution role the rotation stack creates for its function.
      Sid    = "RotationFunctionRole"
      Effect = "Allow"
      Action = [
        "iam:CreateRole",
        "iam:DeleteRole",
        "iam:GetRole",
        "iam:TagRole",
        "iam:UntagRole",
        "iam:PutRolePolicy",
        "iam:GetRolePolicy",
        "iam:DeleteRolePolicy",
        "iam:AttachRolePolicy",
        "iam:DetachRolePolicy",
      ]
      Resource = local.rotation_role_arns
      Condition = {
        "ForAnyValue:StringEquals" = { "aws:CalledVia" = "cloudformation.amazonaws.com" }
      }
    },
    {
      Sid      = "RotationFunctionPassRole"
      Effect   = "Allow"
      Action   = ["iam:PassRole"]
      Resource = local.rotation_role_arns
      Condition = {
        StringEquals               = { "iam:PassedToService" = "lambda.amazonaws.com" }
        "ForAnyValue:StringEquals" = { "aws:CalledVia" = "cloudformation.amazonaws.com" }
      }
    },
    {
      # Enhanced monitoring role (<prefix>-monitoring), limited to AWS's RDS monitoring policy.
      Sid    = "MonitoringRole"
      Effect = "Allow"
      Action = [
        "iam:CreateRole",
        "iam:DeleteRole",
        "iam:GetRole",
        "iam:TagRole",
        "iam:UntagRole",
        "iam:ListRolePolicies",
        "iam:ListAttachedRolePolicies",
        "iam:ListInstanceProfilesForRole",
      ]
      Resource = local.monitoring_role_arns
    },
    {
      Sid      = "MonitoringRolePolicy"
      Effect   = "Allow"
      Action   = ["iam:AttachRolePolicy", "iam:DetachRolePolicy"]
      Resource = local.monitoring_role_arns
      Condition = {
        ArnEquals = { "iam:PolicyARN" = "arn:aws:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole" }
      }
    },
    {
      # CreateDBInstance/ModifyDBInstance pass the role as rds.amazonaws.com; RDS monitoring then assumes it.
      Sid       = "MonitoringRolePassRole"
      Effect    = "Allow"
      Action    = ["iam:PassRole"]
      Resource  = local.monitoring_role_arns
      Condition = { StringEquals = { "iam:PassedToService" = ["rds.amazonaws.com", "monitoring.rds.amazonaws.com"] } }
    },
    {
      # Destroy: Lambda leaves its VPC network interfaces behind for a while after its functions
      # are deleted, and the provider removes them before deleting the subnets and security
      # groups. ENIs have no tags to scope by; only detached (unused) ones can be deleted, and
      # the role has no permission to detach one.
      Sid      = "LambdaLeftoverEnis"
      Effect   = "Allow"
      Action   = ["ec2:DeleteNetworkInterface"]
      Resource = "arn:aws:ec2:*:${local.account_id}:network-interface/*"
    },
    {
      # Private Secrets Manager endpoint for the function.
      Sid    = "SecretsManagerVpcEndpoint"
      Effect = "Allow"
      Action = [
        "ec2:CreateVpcEndpoint",
        "ec2:ModifyVpcEndpoint",
        "ec2:DeleteVpcEndpoints",
        "ec2:CreateTags",
      ]
      Resource = [
        "arn:aws:ec2:*:${local.account_id}:vpc-endpoint/*",
        "arn:aws:ec2:*:${local.account_id}:vpc/*",
        "arn:aws:ec2:*:${local.account_id}:subnet/*",
        "arn:aws:ec2:*:${local.account_id}:security-group/*",
      ]
    },
    {
      # Per-stage VPC (infrastructure/modules/network): created tagged Project=<project_name>.
      # Create actions are also authorized against the parent VPC and the role passed to flow logs.
      Sid    = "VpcCreate"
      Effect = "Allow"
      Action = ["ec2:CreateVpc", "ec2:CreateSubnet", "ec2:CreateFlowLogs", "ec2:CreateTags"]
      Resource = [
        "arn:aws:ec2:*:${local.account_id}:vpc/*",
        "arn:aws:ec2:*:${local.account_id}:subnet/*",
        "arn:aws:ec2:*:${local.account_id}:vpc-flow-log/*",
      ]
    },
    {
      # Change or delete only network resources carrying this project's tag.
      Sid    = "VpcManageProjectResources"
      Effect = "Allow"
      Action = [
        "ec2:ModifyVpcAttribute",
        "ec2:DeleteVpc",
        "ec2:ModifySubnetAttribute",
        "ec2:DeleteSubnet",
        "ec2:DeleteFlowLogs",
        "ec2:DeleteTags",
      ]
      Resource = [
        "arn:aws:ec2:*:${local.account_id}:vpc/*",
        "arn:aws:ec2:*:${local.account_id}:subnet/*",
        "arn:aws:ec2:*:${local.account_id}:vpc-flow-log/*",
      ]
      Condition = { StringEquals = { "aws:ResourceTag/Project" = var.project_name } }
    },
    {
      # Log groups of the VPC flow logs and of the db-bootstrap function, encrypted with project KMS keys.
      Sid    = "ProjectLogGroups"
      Effect = "Allow"
      Action = [
        "logs:CreateLogGroup",
        "logs:DeleteLogGroup",
        "logs:PutRetentionPolicy",
        "logs:DeleteRetentionPolicy",
        "logs:AssociateKmsKey",
        "logs:DisassociateKmsKey",
        "logs:TagResource",
        "logs:UntagResource",
        "logs:ListTagsForResource",
        "logs:TagLogGroup",
        "logs:UntagLogGroup",
        "logs:ListTagsLogGroup",
      ]
      Resource = flatten([for p in local.name_prefixes : [
        "arn:aws:logs:*:${local.account_id}:log-group:/aws/vpc-flow-logs/${p}",
        "arn:aws:logs:*:${local.account_id}:log-group:/aws/vpc-flow-logs/${p}:*",
        "arn:aws:logs:*:${local.account_id}:log-group:/aws/lambda/${p}-db-bootstrap",
        "arn:aws:logs:*:${local.account_id}:log-group:/aws/lambda/${p}-db-bootstrap:*",
      ]])
    },
    {
      Sid      = "LogsDescribe"
      Effect   = "Allow"
      Action   = ["logs:DescribeLogGroups"]
      Resource = "*" # no resource-level permissions
    },
    {
      # Role VPC Flow Logs uses to write to the log group (<prefix>-flow-logs).
      Sid    = "FlowLogsRole"
      Effect = "Allow"
      Action = [
        "iam:CreateRole",
        "iam:DeleteRole",
        "iam:GetRole",
        "iam:TagRole",
        "iam:UntagRole",
        "iam:PutRolePolicy",
        "iam:GetRolePolicy",
        "iam:DeleteRolePolicy",
        "iam:ListRolePolicies",
        "iam:ListAttachedRolePolicies",
        "iam:ListInstanceProfilesForRole",
      ]
      Resource = local.flow_logs_role_arns
    },
    {
      Sid       = "FlowLogsPassRole"
      Effect    = "Allow"
      Action    = ["iam:PassRole"]
      Resource  = local.flow_logs_role_arns
      Condition = { StringEquals = { "iam:PassedToService" = "vpc-flow-logs.amazonaws.com" } }
    },
    {
      # The function that creates the app user in PostgreSQL during apply (<prefix>-db-bootstrap).
      Sid    = "DbBootstrapFunction"
      Effect = "Allow"
      Action = [
        "lambda:CreateFunction",
        "lambda:DeleteFunction",
        "lambda:GetFunction",
        "lambda:GetFunctionConfiguration",
        "lambda:GetFunctionCodeSigningConfig",
        "lambda:GetFunctionRecursionConfig",
        "lambda:ListVersionsByFunction",
        "lambda:UpdateFunctionCode",
        "lambda:UpdateFunctionConfiguration",
        "lambda:InvokeFunction",
        "lambda:TagResource",
        "lambda:UntagResource",
        "lambda:ListTags",
      ]
      Resource = local.bootstrap_function_arns
    },
    {
      Sid    = "DbBootstrapRole"
      Effect = "Allow"
      Action = [
        "iam:CreateRole",
        "iam:DeleteRole",
        "iam:GetRole",
        "iam:TagRole",
        "iam:UntagRole",
        "iam:PutRolePolicy",
        "iam:GetRolePolicy",
        "iam:DeleteRolePolicy",
        "iam:ListRolePolicies",
        "iam:ListAttachedRolePolicies",
        "iam:ListInstanceProfilesForRole",
      ]
      Resource = local.bootstrap_role_arns
    },
    {
      Sid      = "DbBootstrapRolePolicy"
      Effect   = "Allow"
      Action   = ["iam:AttachRolePolicy", "iam:DetachRolePolicy"]
      Resource = local.bootstrap_role_arns
      Condition = {
        ArnEquals = { "iam:PolicyARN" = "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole" }
      }
    },
    {
      Sid       = "DbBootstrapPassRole"
      Effect    = "Allow"
      Action    = ["iam:PassRole"]
      Resource  = local.bootstrap_role_arns
      Condition = { StringEquals = { "iam:PassedToService" = "lambda.amazonaws.com" } }
    },
    {
      # Needed once per account, the first time RDS is used. Limited to RDS's own service-linked role.
      Sid      = "RdsServiceLinkedRole"
      Effect   = "Allow"
      Action   = ["iam:CreateServiceLinkedRole"]
      Resource = "arn:aws:iam::${local.account_id}:role/aws-service-role/rds.amazonaws.com/AWSServiceRoleForRDS"
      Condition = {
        StringEquals = { "iam:AWSServiceName" = "rds.amazonaws.com" }
      }
    },
  ]

  # Which statements go into which managed policy.
  deploy_policy_groups = {
    "state-rds" = [
      "StateList", "StateObjects",
      "RdsCatalogRead", "RdsDescribeInstances", "RdsRead", "RdsManage", "RdsDefaultOptionGroup", "RdsServiceLinkedRole",
      "MonitoringRole", "MonitoringRolePolicy", "MonitoringRolePassRole",
    ]
    "network-kms" = [
      "KmsCreateProjectKey", "KmsTagProjectKey", "KmsManageProjectKeys", "KmsProjectAliases",
      "KmsListAliases", "KmsViaServices",
      "Ec2Read", "SecurityGroups", "LambdaLeftoverEnis", "SecretsManagerVpcEndpoint",
    ]
    "vpc-logs" = [
      "VpcCreate", "VpcManageProjectResources",
      "ProjectLogGroups", "LogsDescribe", "FlowLogsRole", "FlowLogsPassRole",
    ]
    "app-user-bootstrap" = [
      "DbBootstrapFunction", "DbBootstrapRole", "DbBootstrapRolePolicy", "DbBootstrapPassRole",
    ]
    "secrets-rotation" = [
      "MasterUserSecret", "AppUserSecret",
      "RotationApplication", "RotationApplicationArtifacts", "RotationStack",
      "RotationFunction", "RotationFunctionLogs", "RotationFunctionLayers", "RotationFunctionRole", "RotationFunctionPassRole",
    ]
  }

  deploy_policies = {
    for group, sids in local.deploy_policy_groups : group => jsonencode({
      Version   = "2012-10-17"
      Statement = [for s in local.deploy_statements : s if contains(sids, s.Sid)]
    })
  }
}

resource "aws_iam_policy" "deploy" {
  for_each = local.deploy_policies

  name        = "${var.role_name}-${each.key}"
  description = "Deploy permissions (${each.key}) for ${var.project_name} RDS PostgreSQL."
  policy      = each.value

  lifecycle {
    precondition {
      condition     = length(each.value) <= 6144
      error_message = "Managed policy ${each.key} is ${length(each.value)} characters; IAM allows 6,144. Move statements to another group."
    }
  }
}

resource "aws_iam_role_policy_attachment" "deploy" {
  for_each = aws_iam_policy.deploy

  role       = aws_iam_role.deploy.name
  policy_arn = each.value.arn
}
