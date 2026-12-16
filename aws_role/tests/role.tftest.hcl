# Unit tests for the GitHub Actions OIDC deploy role. The AWS provider is mocked: no credentials
# needed, nothing is created. Run from aws_role/: tofu init -backend=false && tofu test

mock_provider "aws" {
  mock_resource "aws_iam_policy" {
    defaults = {
      arn = "arn:aws:iam::123456789012:policy/mock"
    }
  }

  mock_data "aws_caller_identity" {
    defaults = {
      account_id = "123456789012"
    }
  }

  mock_resource "aws_iam_openid_connect_provider" {
    defaults = {
      arn = "arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com"
    }
  }

  mock_data "aws_iam_openid_connect_provider" {
    defaults = {
      arn = "arn:aws:iam::123456789012:oidc-provider/existing"
    }
  }
}

variables {
  github_repository  = "acme/db"
  state_bucket_names = ["acme-tfstate"]
}

run "trust_policy_is_limited_to_repo_environments" {
  assert {
    condition = jsondecode(aws_iam_role.deploy.assume_role_policy).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:sub"] == [
      "repo:acme/db:environment:development",
      "repo:acme/db:environment:staging",
      "repo:acme/db:environment:production",
    ]
    error_message = "Only the repo's development/staging/production environments may assume the role."
  }

  assert {
    condition     = jsondecode(aws_iam_role.deploy.assume_role_policy).Statement[0].Condition.StringEquals["token.actions.githubusercontent.com:aud"] == "sts.amazonaws.com"
    error_message = "The token audience must be sts.amazonaws.com."
  }

  assert {
    condition     = length(aws_iam_openid_connect_provider.github) == 1 && jsondecode(aws_iam_role.deploy.assume_role_policy).Statement[0].Principal.Federated == aws_iam_openid_connect_provider.github[0].arn
    error_message = "By default the OIDC provider is created and trusted."
  }

  assert {
    condition     = aws_iam_role.deploy.name == "github-actions-rds-postgres-deploy" && aws_iam_role.deploy.max_session_duration == 7200
    error_message = "Role name and session length must use the defaults."
  }
}

run "reuses_existing_oidc_provider" {
  variables {
    create_oidc_provider = false
  }

  assert {
    condition     = length(aws_iam_openid_connect_provider.github) == 0
    error_message = "No provider may be created when create_oidc_provider = false."
  }

  assert {
    condition     = jsondecode(aws_iam_role.deploy.assume_role_policy).Statement[0].Principal.Federated == "arn:aws:iam::123456789012:oidc-provider/existing"
    error_message = "The existing provider must be trusted."
  }
}

run "deploy_policy_is_scoped" {
  assert {
    condition = one([for s in local.deploy_statements : s.Resource if s.Sid == "StateObjects"]) == [
      "arn:aws:s3:::acme-tfstate/env:/*",
      "arn:aws:s3:::acme-tfstate/rds-postgres/terraform.tfstate",
      "arn:aws:s3:::acme-tfstate/rds-postgres/terraform.tfstate.tflock",
    ]
    error_message = "State access must be limited to the infrastructure/ state keys."
  }

  assert {
    condition = alltrue([
      for r in one([for s in local.deploy_statements : s.Resource if s.Sid == "RdsManage"]) :
      can(regex("^arn:aws:rds:\\*:123456789012:(db|subgrp|pg|snapshot):marketplace-(development|staging|production)-postgres", r))
    ])
    error_message = "RDS changes must be limited to this project's per-stage resources."
  }

  assert {
    condition = alltrue([
      for s in local.deploy_statements :
      contains(["RdsCatalogRead", "Ec2Read", "KmsCreateProjectKey", "KmsListAliases", "LogsDescribe"], s.Sid) if s.Resource == "*"
    ])
    error_message = "Only actions without resource-level permissions (RDS catalog, EC2 Describe, KMS CreateKey/ListAliases, Logs DescribeLogGroups) may use Resource \"*\"."
  }

  assert {
    condition     = one([for s in local.deploy_statements : s.Resource if s.Sid == "MasterUserSecret"]) == "arn:aws:secretsmanager:*:123456789012:secret:rds!*"
    error_message = "Secrets Manager access must be limited to RDS-managed secrets."
  }

  assert {
    condition = contains(
      one([for s in local.deploy_statements : s.Action if s.Sid == "MasterUserSecret"]),
      "secretsmanager:RotateSecret",
    )
    error_message = "The role must be able to set the rotation schedule."
  }

  assert {
    condition = alltrue([
      for s in local.deploy_statements :
      !(contains(flatten([s.Action]), "s3:*") || contains(flatten([s.Action]), "rds:*"))
    ])
    error_message = "No wildcard s3:* or rds:* actions."
  }

  assert {
    condition = alltrue(flatten([
      for s in local.deploy_statements : [
        for a in flatten([s.Action]) : !startswith(a, "iam:") || (
          a == "iam:CreateServiceLinkedRole" ? s.Condition.StringEquals["iam:AWSServiceName"] == "rds.amazonaws.com" :
          alltrue([for r in flatten([s.Resource]) : can(regex("^arn:aws:iam::123456789012:role/(serverlessrepo-\\*|aws-serverless-repository-\\*|marketplace-(development|staging|production)-postgres-(monitoring|flow-logs|db-bootstrap))$", r))])
        )
      ]
    ]))
    error_message = "IAM actions are limited to RDS's service-linked role, the rotation function's role, the monitoring roles and the flow logs roles."
  }

  assert {
    condition     = one([for s in local.deploy_statements : s.Condition.StringEquals["iam:PassedToService"] if s.Sid == "RotationFunctionPassRole"]) == "lambda.amazonaws.com"
    error_message = "The rotation role may only be passed to Lambda."
  }

  assert {
    condition = one([for s in local.deploy_statements : s.Resource if s.Sid == "AppUserSecret"]) == [
      "arn:aws:secretsmanager:*:123456789012:secret:marketplace-development-postgres-*",
      "arn:aws:secretsmanager:*:123456789012:secret:marketplace-staging-postgres-*",
      "arn:aws:secretsmanager:*:123456789012:secret:marketplace-production-postgres-*",
    ]
    error_message = "App user secret access must be limited to this project's per-stage secrets."
  }

  assert {
    condition = one([for s in local.deploy_statements : s.Resource if s.Sid == "RotationFunction"]) == [
      "arn:aws:lambda:*:123456789012:function:marketplace-development-postgres-rotation",
      "arn:aws:lambda:*:123456789012:function:marketplace-staging-postgres-rotation",
      "arn:aws:lambda:*:123456789012:function:marketplace-production-postgres-rotation",
    ]
    error_message = "Lambda access must be limited to the per-stage rotation functions."
  }
}

run "immutable_subject_uses_numeric_ids" {
  variables {
    github_repository_owner_id = 111
    github_repository_id       = 222
  }

  assert {
    condition = output.allowed_subjects == [
      "repo:acme@111/db@222:environment:development",
      "repo:acme@111/db@222:environment:staging",
      "repo:acme@111/db@222:environment:production",
    ]
    error_message = "Immutable subjects must include the owner and repository IDs."
  }
}

run "rejects_only_one_repository_id" {
  command = plan

  variables {
    github_repository_id = 222
  }

  expect_failures = [var.github_repository_id]
}

run "rejects_invalid_repository" {
  command = plan

  variables {
    github_repository = "not-a-repo"
  }

  expect_failures = [var.github_repository]
}

run "rejects_missing_state_buckets" {
  command = plan

  variables {
    state_bucket_names = []
  }

  expect_failures = [var.state_bucket_names]
}

run "kms_and_monitoring_are_scoped" {
  assert {
    condition     = one([for s in local.deploy_statements : s.Condition.StringEquals["aws:ResourceTag/Project"] if s.Sid == "KmsManageProjectKeys"]) == "marketplace"
    error_message = "KMS key management is limited to keys tagged with this project."
  }

  assert {
    condition     = one([for s in local.deploy_statements : s.Condition.StringEquals["aws:RequestTag/Project"] if s.Sid == "KmsCreateProjectKey"]) == "marketplace"
    error_message = "New KMS keys must be tagged with this project."
  }

  assert {
    condition     = one([for s in local.deploy_statements : s.Condition.ArnEquals["iam:PolicyARN"] if s.Sid == "MonitoringRolePolicy"]) == "arn:aws:iam::aws:policy/service-role/AmazonRDSEnhancedMonitoringRole"
    error_message = "The monitoring role may only get AWS's RDS enhanced monitoring policy."
  }

  assert {
    condition     = one([for s in local.deploy_statements : s.Condition.StringEquals["iam:PassedToService"] if s.Sid == "MonitoringRolePassRole"]) == ["rds.amazonaws.com", "monitoring.rds.amazonaws.com"]
    error_message = "The monitoring role may only be passed to RDS (and RDS monitoring)."
  }
}

run "policies_fit_iam_limits" {
  command = plan

  variables {
    # Longest project_name infrastructure/ accepts: the policy text grows with it.
    project_name = "abcdefghijklmnopqrstuvwxyz012345"
  }

  assert {
    condition     = alltrue([for p in values(local.deploy_policies) : length(p) <= 6144])
    error_message = "Every managed policy must stay within IAM's 6,144-character limit."
  }

  assert {
    condition     = length(aws_iam_policy.deploy) <= 9
    error_message = "A role takes at most 10 managed policies by default; keep one slot free."
  }
}

run "every_statement_in_exactly_one_policy" {
  command = plan

  assert {
    condition = alltrue([
      for s in local.deploy_statements :
      length([for g, sids in local.deploy_policy_groups : g if contains(sids, s.Sid)]) == 1
    ])
    error_message = "Each statement must belong to exactly one policy group."
  }

  assert {
    condition     = length(flatten(values(local.deploy_policy_groups))) == length(local.deploy_statements)
    error_message = "Policy groups must not name statements that don't exist."
  }

  assert {
    condition     = length(aws_iam_role_policy_attachment.deploy) == length(local.deploy_policy_groups)
    error_message = "Every managed policy must be attached to the deploy role."
  }
}

run "network_permissions_are_scoped" {
  command = plan

  assert {
    condition     = one([for s in local.deploy_statements : s.Condition.StringEquals["aws:ResourceTag/Project"] if s.Sid == "VpcManageProjectResources"]) == "marketplace"
    error_message = "Only VPCs, subnets and flow logs tagged with this project may be changed or deleted."
  }

  assert {
    condition = alltrue([
      for s in local.deploy_statements : alltrue([for r in s.Resource : can(regex(":log-group:/aws/(vpc-flow-logs/marketplace-(development|staging|production)-postgres|lambda/marketplace-(development|staging|production)-postgres-db-bootstrap)(:[*])?$", r))])
      if s.Sid == "ProjectLogGroups"
    ])
    error_message = "Log group permissions are limited to the stages' flow logs and db-bootstrap log groups."
  }

  assert {
    condition = alltrue([
      for s in local.deploy_statements : alltrue([for r in s.Resource : can(regex(":role/marketplace-(development|staging|production)-postgres-flow-logs$", r))])
      if contains(["FlowLogsRole", "FlowLogsPassRole"], s.Sid)
    ])
    error_message = "IAM permissions for flow logs are limited to the stages' flow logs roles."
  }

  assert {
    condition     = one([for s in local.deploy_statements : s.Condition.StringEquals["iam:PassedToService"] if s.Sid == "FlowLogsPassRole"]) == "vpc-flow-logs.amazonaws.com"
    error_message = "The flow logs role may only be passed to VPC Flow Logs."
  }
}

run "bootstrap_function_permissions_are_scoped" {
  command = plan

  assert {
    condition = alltrue([
      for s in local.deploy_statements : alltrue([for r in s.Resource : can(regex(":function:marketplace-(development|staging|production)-postgres-db-bootstrap(:[*])?$", r))])
      if s.Sid == "DbBootstrapFunction"
    ])
    error_message = "Lambda permissions for the bootstrap function are limited to the stages' db-bootstrap functions."
  }

  assert {
    condition     = one([for s in local.deploy_statements : s.Condition.ArnEquals["iam:PolicyARN"] if s.Sid == "DbBootstrapRolePolicy"]) == "arn:aws:iam::aws:policy/service-role/AWSLambdaVPCAccessExecutionRole"
    error_message = "The bootstrap function's role may only get AWS's Lambda VPC access policy."
  }

  assert {
    condition     = one([for s in local.deploy_statements : s.Condition.StringEquals["iam:PassedToService"] if s.Sid == "DbBootstrapPassRole"]) == "lambda.amazonaws.com"
    error_message = "The bootstrap function's role may only be passed to Lambda."
  }
}

run "account_wide_rds_access_is_read_only" {
  command = plan

  assert {
    condition = alltrue([
      for s in local.deploy_statements : alltrue([for a in s.Action : startswith(a, "rds:Describe")])
      if anytrue([for r in flatten([s.Resource]) : endswith(r, ":db:*")])
    ])
    error_message = "Only Describe actions may cover every instance of the account."
  }
}

run "deploy_role_can_run_the_functions" {
  command = plan

  assert {
    condition = contains(
      flatten([for s in local.deploy_statements : s.Resource if s.Sid == "DbBootstrapFunction"]),
      "arn:aws:lambda:*:123456789012:function:marketplace-production-postgres-db-bootstrap:*"
    )
    error_message = "Invoking the bootstrap function is authorized against its qualified ARN (:$LATEST)."
  }

  assert {
    condition     = contains(flatten([for s in local.deploy_statements : s.Action if s.Sid == "RotationApplication"]), "serverlessrepo:CreateCloudFormationChangeSet")
    error_message = "Deploying the rotation function from SAR needs CreateCloudFormationChangeSet."
  }
}

run "rotation_function_role_only_through_cloudformation" {
  command = plan

  assert {
    condition = alltrue([
      for s in local.deploy_statements :
      s.Condition["ForAnyValue:StringEquals"]["aws:CalledVia"] == "cloudformation.amazonaws.com"
      if anytrue([for r in flatten([s.Resource]) : can(regex(":role/(serverlessrepo|aws-serverless-repository)-[*]$", r))])
    ])
    error_message = "The rotation function's role (named by CloudFormation) may only be managed through CloudFormation."
  }
}

run "rotation_logs_are_read_only_and_scoped" {
  command = plan

  assert {
    condition = alltrue([
      for s in local.deploy_statements :
      s.Action == ["logs:FilterLogEvents"] && alltrue([for r in s.Resource : can(regex(":log-group:/aws/lambda/marketplace-(development|staging|production)-postgres-rotation:[*]$", r))])
      if s.Sid == "RotationFunctionLogs"
    ])
    error_message = "The deploy role may only read the stages' rotation function logs."
  }
}

run "network_interfaces_can_only_be_deleted" {
  command = plan

  assert {
    condition = alltrue([
      for s in local.deploy_statements : s.Action == ["ec2:DeleteNetworkInterface"]
      if anytrue([for r in flatten([s.Resource]) : strcontains(r, ":network-interface/")])
    ])
    error_message = "The only network interface action is deleting detached ones (Lambda leftovers on destroy)."
  }

  assert {
    condition     = !contains(flatten([for s in local.deploy_statements : s.Action]), "ec2:DetachNetworkInterface")
    error_message = "The role must not be able to detach a network interface in use."
  }
}
