# 0080. The vLLM image through the ECR pull-through cache, behind a switch

Date: 2026-12-18

## Status

Accepted 2026-12-18, after window 6 measured a cache miss and a cache hit. Both switches are on by default:
`enable_dockerhub_cache` in `infra/bootstrap` and `vllm_image_from_cache` in `infra/cluster`. The reason is
independence from Docker Hub during a window, not speed and not money; the measurement below shows neither
moved. Amends ADR 0024, which says every image goes through the cache; the vLLM image now does.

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
- Independence from Docker Hub during a window. The nodes pull anonymously, and Docker Hub limits anonymous
  pulls to 100 per 6 hours per IPv4 address. Every node in the private subnets leaves through the one NAT
  gateway address. Through the cache, Docker Hub is asked only on a miss or on ECR's daily check, with the
  account's token (200 pulls per 6 hours for a free personal account), and if Docker Hub cannot answer, ECR
  serves the last cached image. The limit has not bitten yet.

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
<https://docs.aws.amazon.com/aws-managed-policy/latest/reference/AmazonEC2ContainerRegistryPullOnly.html>,
<https://docs.docker.com/docker-hub/usage/pulls/>.

## Measurement

Window 6, 2026-12-18. Same configuration in every column: g6.2xlarge Spot, NVMe RAID0, S3 streamer, FP8
checkpoint, vLLM v0.28.0. The first column is the second cold start of window 5, from Docker Hub directly.
Each run is on a fresh node.

| Phase | Docker Hub | ECR, miss | ECR, hit |
| --- | --- | --- | --- |
| Image pull and container start | 139 s | 140 s | 145 s |
| kubelet `Pulled` | 2m17.522s | 2m17.8s | 2m23.657s |
| From the node request to Ready | 354 s | 338 s | 356 s |

The three pulls are the same within the spread of one run each. On the miss, ECR created the repository
81 s after the wake and finished importing 69 s before the kubelet finished pulling, so the miss costs
nothing over Docker Hub directly. The hit gains nothing either: about 63 MB/s whatever the registry, which
puts the limit on the node, in decompressing and unpacking the layers. That is the lever left, and it is a
separate question from the registry.

ECR holds one image, the linux/amd64 manifest, 8,634,297,206 bytes. CloudTrail shows `CreateRepository`
made by `AWSServiceRoleForECRTemplate`, as the pull-through cache page says the service-linked role does.
Whether ECR also checks the pulling principal's `ecr:CreateRepository` is not visible in the trail. The node
role policy stays, because the IAM page for pull-through cache asks for it, and a window spent removing it
to find out would buy nothing.

## Consequences

- The Docker Hub credential goes into the secret by hand, once, inside a window. On a new account the secret
  does not exist before the first bootstrap apply, so the first window runs with
  `TF_VAR_enable_dockerhub_cache=false TF_VAR_vllm_image_from_cache=false`. `mise run up` checks the
  secret's version list (never its value) before it arms the timer and stops with that instruction when
  there is no current version. `mise run down` reads from the state whether the window used the cache and
  destroys with the same value.
- Turning the cache off is both variables false for the whole window. One without the other is refused by
  `up`: the cluster reads the rule's prefix, which exists only with the rule.
- The cached repository is created by ECR, not by Terraform, and outlives the cluster. The repository
  creation template from ADR 0024 gives it a lifecycle policy, and `mise run audit` already reports storage
  under the cache prefix. The image is 8,634,297,206 bytes (8.04 GiB), and Cost Explorer bills it at
  $0.026 a day while it stands (2026-12-19 and 12-20).
- A cached tag is checked against Docker Hub at most once every 24 hours. If the token expires or is revoked,
  ECR keeps serving the last cached image, so an expired token shows up as a failed first pull of a new tag,
  not as a broken window.
- Money is neutral to slightly worse: no NAT bytes saved, about $0.80 a month of ECR storage while the
  cached image stands, and a token to renew every 90 days. An expired token breaks only the first pull of a
  new tag.
- `KSV-0125` stays accepted in the platform layer: the chart's default still names Docker Hub, and so does the
  weights-staging init container.
