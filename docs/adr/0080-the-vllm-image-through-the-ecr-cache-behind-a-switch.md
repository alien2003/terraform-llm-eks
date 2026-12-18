# 0080. The vLLM image through the ECR pull-through cache, behind a switch

Date: 2026-12-18

## Status

Proposed. `vllm_image_from_cache` in `infra/cluster` is false by default. It becomes the default, or this
record is withdrawn, after a window has measured a cache miss and a cache hit. Amends ADR 0024, which says
every image goes through the cache; none does yet.

## Context

ADR 0024 set up the cache in `infra/bootstrap`: rules for ECR Public, the Kubernetes registry and Quay, a
Docker Hub rule held behind `enable_dockerhub_cache`, and an empty secret for the Docker Hub credential.
Nothing in `infra/cluster` reads the cache prefixes, so every image is pulled from its upstream.

The vLLM image is the one that matters. It is the largest phase of a cold start the project still controls:
3m13s onto gp3 and 2m17s onto the NVMe array in window 5. vLLM publishes release images on Docker Hub only,
so of the four rules only the Docker Hub one can carry it, and that rule needs a Docker Hub account and an
access token.

What the cache would buy:

- Money: nothing. I expected the image to cross the NAT gateway at $0.045/GB on every pull. Cost Explorer
  shows 0.647 GB of NAT processing on the day of window 4 (one pull of the 8.63 GB image) and 0.761 GB on
  the day of window 5 (two pulls). The image bytes already reach the node without the NAT, most likely
  because Docker Hub sends clients on AWS addresses to S3, which the S3 gateway endpoint carries. ECR adds
  storage at $0.10/GB-month.
- Speed: unknown. Window 5 pulled at about 63 MB/s onto NVMe, which looks like sequential download plus
  decompression rather than a registry limit. A cache hit may be no faster. Only a measurement settles it.
- Independence from Docker Hub's anonymous pull limits during a window, which has not bitten yet.

Two details decide the shape:

- The platform layer pins the vLLM image by the digest of its manifest list. AWS documents that pulling a
  multi-architecture image through a cache rule by the list caches the list and every image in it. For
  v0.28.0 that is 8,634,299,283 bytes for linux/amd64 and 9,701,458,533 bytes for linux/arm64, and no node
  in this project runs arm64.
- On a cache miss for a repository that does not exist yet, ECR creates it as the principal that pulled.
  That principal needs `ecr:CreateRepository` as well as `ecr:BatchImportUpstreamImage`. The Karpenter node
  role has the second through `AmazonEC2ContainerRegistryPullOnly`, not the first.

## Decision

- A root variable `vllm_image_from_cache`, default false. When true, the root reads the registry URL and
  the Docker Hub rule's repository prefix from the SSM parameters bootstrap publishes (ADR 0022) and passes
  `<registry>/<prefix>/vllm/vllm-openai` to the platform layer as `vllm_image`.
- With the switch on, the image is pinned to the linux/amd64 manifest digest of the same tag,
  `vllm_cache_image_digest`, so the cache holds one architecture. With it off nothing changes: the platform
  layer keeps Docker Hub and the manifest-list digest.
- An inline policy on the Karpenter node role allows `ecr:CreateRepository` on
  `repository/<prefix>/*` and nothing else. Only that role: vLLM schedules onto GPU nodes and Karpenter
  launches all of them. The system node group pulls nothing from the prefix. The policy exists only while
  the switch is on and goes with the cluster.
- An identity policy and not a registry policy in bootstrap, so the grant lives exactly as long as the role
  it is for.

Sources:
<https://docs.aws.amazon.com/AmazonECR/latest/userguide/pull-through-cache.html>,
<https://docs.aws.amazon.com/AmazonECR/latest/userguide/pull-through-cache-iam.html>,
<https://docs.aws.amazon.com/AmazonECR/latest/userguide/pull-through-cache-working-pulling.html>,
<https://docs.aws.amazon.com/aws-managed-policy/latest/reference/AmazonEC2ContainerRegistryPullOnly.html>.

## Consequences

- Turning it on is three steps in one window: the Docker Hub credential goes into the secret by hand,
  `infra/bootstrap` is applied with `enable_dockerhub_cache = true`, and `infra/cluster` with
  `vllm_image_from_cache = true`. `mise run up` applies bootstrap on every run, so both are passed as
  `TF_VAR_` variables for the whole window. A later `up` without `TF_VAR_enable_dockerhub_cache` plans to
  remove the Docker Hub rule again. The cached repository and its images stay.
- The cached repository is created by ECR, not by Terraform, and outlives the cluster. The repository
  creation template from ADR 0024 gives it a lifecycle policy, and `mise run audit` already reports storage
  under the cache prefix. About 8.63 GB at $0.10/GB-month while it stands.
- A cached tag is checked against Docker Hub at most once every 24 hours. If the token expires or is revoked,
  ECR keeps serving the last cached image, so an expired token shows up as a failed first pull of a new tag,
  not as a broken window.
- `KSV-0125` stays accepted in the platform layer: the chart's default still names Docker Hub, and so does the
  weights-staging init container.
