# The vLLM image through the ECR pull-through cache, behind a switch. ADR 0080.
#
# infra/bootstrap owns the cache: the Docker Hub rule, its credential secret and
# the repository creation template. This file owns the two things the cluster
# side needs to use it, and both exist only while vllm_image_from_cache is true,
# so with the switch off this file adds nothing to the plan.
#
# The image reference. Bootstrap publishes the registry URL and the Docker Hub
# rule's repository prefix as SSM parameters (ADR 0022); the reference is
# <registry>/<prefix>/vllm/vllm-openai. Docker Hub official images would need a
# library/ segment and vllm/vllm-openai is not one.
# https://docs.aws.amazon.com/AmazonECR/latest/userguide/pull-through-cache-working-pulling.html
#
# The permission. A cache miss on a repository that does not exist yet makes ECR
# create it as the principal that pulled, so the pulling role needs
# ecr:CreateRepository on top of ecr:BatchImportUpstreamImage. The Karpenter node
# role already has the second through AmazonEC2ContainerRegistryPullOnly; this
# adds the first, scoped to the Docker Hub rule's prefix. Only the Karpenter node
# role: the vLLM pod schedules onto GPU nodes and Karpenter launches all of them,
# and the system node group pulls nothing from this prefix.
# https://docs.aws.amazon.com/AmazonECR/latest/userguide/pull-through-cache-iam.html
locals {
  vllm_cache_enabled = var.platform_enabled && var.vllm_image_from_cache

  # nonsensitive() for the reason platform.tf gives for the weights bucket: the
  # provider marks every SSM value sensitive, and these are a registry host name
  # and a repository prefix that bootstrap publishes as plain String parameters.
  vllm_cache_registry = local.vllm_cache_enabled ? nonsensitive(data.aws_ssm_parameter.ecr_registry_url[0].value) : ""
  vllm_cache_prefix   = local.vllm_cache_enabled ? nonsensitive(data.aws_ssm_parameter.dockerhub_cache_prefix[0].value) : ""
  vllm_cache_image    = local.vllm_cache_enabled ? "${local.vllm_cache_registry}/${local.vllm_cache_prefix}/vllm/vllm-openai" : ""
}

data "aws_ssm_parameter" "ecr_registry_url" {
  count = local.vllm_cache_enabled ? 1 : 0

  name = "/llm-eks/bootstrap/ecr-registry-url"
}

data "aws_ssm_parameter" "dockerhub_cache_prefix" {
  count = local.vllm_cache_enabled ? 1 : 0

  name = "/llm-eks/bootstrap/ecr-cache-repository-prefix/docker-hub"
}

data "aws_iam_policy_document" "karpenter_node_ecr_cache" {
  count = local.vllm_cache_enabled ? 1 : 0

  statement {
    sid       = "CreateDockerHubCacheRepositories"
    effect    = "Allow"
    actions   = ["ecr:CreateRepository"]
    resources = ["arn:${local.partition}:ecr:${var.region}:${local.account_id}:repository/${local.vllm_cache_prefix}/*"]
  }
}

resource "aws_iam_role_policy" "karpenter_node_ecr_cache" {
  count = local.vllm_cache_enabled ? 1 : 0

  name   = "${var.cluster_name}-ecr-cache-create"
  role   = module.karpenter.node_iam_role_name
  policy = data.aws_iam_policy_document.karpenter_node_ecr_cache[0].json
}
