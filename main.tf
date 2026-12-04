locals {
  context_subject_prefix = var.context == null ? null : {
    environment = "environment:"
    branch      = "ref:refs/heads/"
    tag         = "ref:refs/tags/"
  }

  contexts = (
    var.context == null
    ? ["*"]
    : var.context.type == "pull_request" ? ["pull_request"]
    : [for v in var.context.values : "${local.context_subject_prefix[var.context.type]}${v}"]
  )

  # GitHub embeds immutable numeric owner and repository IDs in the `sub` claim —
  # `repo:OWNER@OWNER_ID/NAME@REPO_ID` instead of `repo:OWNER/NAME` — for repositories created
  # after 2026-07-15 and for older repositories which opted in. This module only ever trusts the
  # immutable form.
  #
  # https://github.blog/changelog/2026-04-23-immutable-subject-claims-for-github-actions-oidc-tokens/
  repository_owner = split("/", var.github_repository.full_name)[0]
  repository_name  = split("/", var.github_repository.full_name)[1]

  immutable_repository = (
    var.github_owner_id == null || var.github_repository.repo_id == null
    ? null
    : "${local.repository_owner}@${var.github_owner_id}/${local.repository_name}@${var.github_repository.repo_id}"
  )

  repositories = compact([local.immutable_repository])

  # null when the name is null (no lookup) or the account doesn't publish it.
  permissions_boundary = try(
    contains(data.aws_ssm_parameters_by_path.permissions-boundary[0].names, "/iam/permissions-boundaries/${var.iam_role_permissions_boundary_name}")
    ? "arn:${data.aws_partition.this[0].partition}:iam::${data.aws_caller_identity.this[0].account_id}:policy/${var.iam_role_permissions_boundary_name}"
    : null,
    null,
  )
}

data "aws_caller_identity" "this" {
  count = var.iam_role_permissions_boundary_name != null ? 1 : 0
}

data "aws_partition" "this" {
  count = var.iam_role_permissions_boundary_name != null ? 1 : 0
}

# An account that publishes the boundary does so under this path; elsewhere the path is empty
# and the role gets no boundary.
data "aws_ssm_parameters_by_path" "permissions-boundary" {
  count = var.iam_role_permissions_boundary_name != null ? 1 : 0

  path = "/iam/permissions-boundaries"
}

resource "aws_iam_role" "this" {
  name        = var.iam_role_name_prefix == null ? coalesce(var.iam_role_name, "github-actions-${md5(data.aws_iam_policy_document.this.json)}") : null
  name_prefix = var.iam_role_name_prefix

  assume_role_policy   = data.aws_iam_policy_document.this.json
  max_session_duration = var.max_session_duration
  permissions_boundary = local.permissions_boundary

  tags = merge(var.default_tags, var.iam_role_tags)

  lifecycle {
    # The permissions boundary is only set when the role is created, so that setting
    # `var.iam_role_permissions_boundary_name` never changes an existing role.
    ignore_changes = [permissions_boundary]

    precondition {
      condition     = length(local.repositories) > 0
      error_message = "The IAM role would trust no subject at all. Set `github_owner_id` and `github_repository.repo_id` to trust the immutable subject claim."
    }
  }
}

data "aws_iam_policy_document" "this" {
  statement {
    principals {
      type        = "Federated"
      identifiers = [var.iam_openid_connect_provider.arn]
    }

    actions = ["sts:AssumeRoleWithWebIdentity"]

    condition {
      variable = "token.actions.githubusercontent.com:aud"
      test     = "StringEquals"
      values   = [var.openid_audience]
    }

    condition {
      variable = "token.actions.githubusercontent.com:sub"
      test     = "StringLike"
      values = flatten([
        for repository in local.repositories : [
          for c in local.contexts : "repo:${repository}:${c}"
        ]
      ])
    }
  }
}
