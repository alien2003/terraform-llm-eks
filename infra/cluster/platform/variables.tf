# ------------------------------------------------------------------ identity

variable "region" {
  description = "Region the cluster is in. Passed to the External Secrets store and to the weights sync."
  type        = string
}

variable "cluster_name" {
  description = "Name of the EKS cluster. Also the value of the karpenter.sh/discovery tag."
  type        = string
}

variable "cluster_endpoint" {
  description = "API server endpoint. Karpenter puts it in the generated node bootstrap userdata."
  type        = string
}

variable "boundary_policy_arn" {
  description = <<-EOT
    ARN of the operator permission boundary. Every role this module creates carries
    it, because the boundary denies iam:CreateRole for a role that does not.
  EOT
  type        = string
}

variable "window_id" {
  description = "Cloud window this apply belongs to. Empty outside a window. Becomes the Window tag."
  type        = string
  default     = ""
}

# ------------------------------------------------------------------ Karpenter

variable "karpenter_namespace" {
  description = "Namespace the Karpenter controller runs in. Must match the Pod Identity association the cluster stack created."
  type        = string
  default     = "kube-system"
}

variable "karpenter_service_account" {
  description = "Service account the Karpenter controller runs as. Must match the Pod Identity association the cluster stack created."
  type        = string
  default     = "karpenter"
}

variable "karpenter_queue_name" {
  description = "Name of the SQS interruption queue the cluster stack created. Karpenter drains a node when a Spot interruption notice arrives."
  type        = string
}

variable "karpenter_node_iam_role_name" {
  description = <<-EOT
    Name of the node IAM role the cluster stack created. Used as EC2NodeClass
    spec.role when `karpenter_node_instance_profile_name` is empty; the two are
    mutually exclusive and exactly one must be set.
  EOT
  type        = string
  default     = ""
}

variable "karpenter_node_instance_profile_name" {
  description = "Name of the node instance profile the cluster stack created. Used as EC2NodeClass spec.instanceProfile. Takes precedence over the role name."
  type        = string
  default     = ""

  validation {
    condition = (
      (var.karpenter_node_instance_profile_name == "") != (var.karpenter_node_iam_role_name == "")
    )
    error_message = "Set exactly one of karpenter_node_instance_profile_name or karpenter_node_iam_role_name. An EC2NodeClass rejects both together and cannot launch a node with neither."
  }
}

variable "karpenter_chart_version" {
  description = "Karpenter controller chart version, pulled from the OCI registry public.ecr.aws/karpenter."
  type        = string
  default     = "1.14.1"
}

variable "karpenter_discovery_tag_key" {
  description = "Tag key Karpenter selects subnets and security groups by."
  type        = string
  default     = "karpenter.sh/discovery"
}

# ------------------------------------------------------------------ node pools

variable "ami_alias" {
  description = <<-EOT
    EC2NodeClass amiSelectorTerms alias, as `family@version`. An alias resolves the
    EKS optimized AMI for the instance type, which is how the GPU pool gets the
    accelerated AL2023 variant without a second AMI selector. Pinned to a release
    tag rather than `latest`, because with `latest` a new AMI release drifts every
    node in the cluster. Release tags are the GitHub release tags of
    awslabs/amazon-eks-ami; confirm the tag exists for this Kubernetes version in
    window 0 before the first apply.
  EOT
  type        = string
  default     = "al2023@v20260903"

  validation {
    condition     = can(regex("^(al2|al2023|bottlerocket|windows2019|windows2022|windows2025)@", var.ami_alias))
    error_message = "ami_alias must be one of the documented families followed by @version."
  }
}

variable "gpu_instance_types" {
  description = <<-EOT
    Instance types the GPU NodePool may ask for. Must be a subset of the GPU half of
    the operator boundary whitelist; the boundary denies anything else and denies
    these on demand.
  EOT
  type        = list(string)
  default     = ["g6.xlarge", "g6.2xlarge"]

  validation {
    condition     = length(var.gpu_instance_types) > 0
    error_message = "gpu_instance_types must name at least one type."
  }
}

variable "general_instance_types" {
  description = "Instance types the general NodePool may ask for. The system half of the boundary whitelist."
  type        = list(string)
  default     = ["t3.medium", "m7i.large"]
}

variable "gpu_node_taint_key" {
  description = "Taint key on GPU nodes, so that nothing but the inference workload and the GPU DaemonSets lands on an accelerator."
  type        = string
  default     = "nvidia.com/gpu"
}

variable "gpu_nodepool_cpu_limit" {
  description = <<-EOT
    Upper bound on total vCPU the GPU NodePool may provision, as a NodePool
    spec.limits entry. This is the second brake after the permission boundary: the
    boundary stops the wrong instance type, this stops too many of the right one.
  EOT
  type        = number
  default     = 8
}

variable "general_nodepool_cpu_limit" {
  description = "Upper bound on total vCPU the general NodePool may provision."
  type        = number
  default     = 16
}

variable "gpu_node_volume_size" {
  description = <<-EOT
    Root EBS volume for a GPU node, as a Kubernetes quantity string in Gi. Empty, the
    default, sizes it from gpu_instance_store_policy: "40Gi" with RAID0, where the
    image and the weights live on the NVMe instance store and window 5 measured
    6.4 GiB used on the root; "120Gi" without it, where the root holds both and
    window 5 measured 40.8 GiB used. The AMI's own snapshot is 20 GiB, and the
    operator boundary allows up to 120 GiB. Billed per provisioned GiB-month.
    ADR 0079.
  EOT
  type        = string
  default     = ""

  validation {
    condition     = can(regex("^([0-9]+Gi)?$", var.gpu_node_volume_size))
    error_message = "gpu_node_volume_size is empty or a whole number of Gi, such as \"40Gi\"."
  }
}

variable "gpu_instance_store_policy" {
  description = <<-EOT
    EC2NodeClass instanceStorePolicy for GPU nodes. "RAID0" assembles the
    instance's NVMe instance store volumes into one array and moves
    /var/lib/kubelet, /var/lib/containerd and /var/log/pods onto it, so the
    weights emptyDir and the container image store stop sharing the gp3 root's
    125 MiB/s baseline. Every GPU type in the whitelist (g6.xlarge, g6.2xlarge)
    has one NVMe instance store volume. "" keeps the root volume only. ADR 0075.
  EOT
  type        = string
  default     = "RAID0"

  validation {
    condition     = contains(["", "RAID0"], var.gpu_instance_store_policy)
    error_message = "gpu_instance_store_policy must be \"RAID0\" or \"\"; RAID0 is the only value the EC2NodeClass API accepts."
  }
}

variable "gpu_fast_image_pull" {
  description = <<-EOT
    Turns on nodeadm's FastImagePull feature gate on GPU nodes: containerd pulls
    through the SOCI snapshotter in parallel pull and unpack mode, with the
    settings nodeadm itself writes for the AMI. nodeadm ignores the gate below
    4 vCPU or 7 GiB. Meant for gpu_instance_store_policy "RAID0", where the SOCI
    root is on the NVMe array; on the gp3 root nodeadm asks for 600 MiB/s, which
    this stack does not configure. ADR 0081.
  EOT
  type        = bool
  default     = false
}

variable "gpu_node_status_update_frequency" {
  description = <<-EOT
    How often the kubelet on a GPU node computes its node status, as a duration
    in seconds such as "2s". The pod waits for nvidia.com/gpu, which reaches the
    API server only at the first computation after the device plugin registers.
    Empty, the default, keeps the kubelet's 10 s. The report frequency is pinned
    at 5m alongside it, so an unchanged status is not posted more often. ADR 0087.
  EOT
  type        = string
  default     = ""

  validation {
    condition     = can(regex("^([1-9][0-9]?s)?$", var.gpu_node_status_update_frequency))
    error_message = "gpu_node_status_update_frequency must be empty or whole seconds from 1s to 99s, such as \"2s\"."
  }
}

variable "gpu_baked_ami_id" {
  description = <<-EOT
    ID of a GPU AMI baked with the vLLM image already in containerd's k8s.io
    namespace. Empty, the default, keeps the EKS optimized AMI from the alias.
    Set together with gpu_baked_snapshot_id. With it the GPU class drops RAID0 and
    FastImagePull, whatever those variables say: setup-local-disks copies
    /var/lib/containerd onto the array, so the baked image would cost a copy, and
    the SOCI snapshotter would not see an image unpacked by overlayfs. Window 8
    measured NodeClaim to Ready at 260 s against 347 s (ADR 0084).
  EOT
  type        = string
  default     = ""

  validation {
    condition     = var.gpu_baked_ami_id == "" || can(regex("^ami-[0-9a-f]{8,17}$", var.gpu_baked_ami_id))
    error_message = "gpu_baked_ami_id must be empty or an AMI ID."
  }
}

variable "gpu_baked_snapshot_id" {
  description = <<-EOT
    Root snapshot of gpu_baked_ami_id. The GPU root volume is created from it with
    volumeInitializationRate 300 MiB/s and 500 MiB/s throughput, so the image is
    read at full speed on first boot instead of lazily from S3 (ADR 0084).
  EOT
  type        = string
  default     = ""

  validation {
    condition     = var.gpu_baked_snapshot_id == "" || can(regex("^snap-[0-9a-f]{8,17}$", var.gpu_baked_snapshot_id))
    error_message = "gpu_baked_snapshot_id must be empty or a snapshot ID."
  }
}

variable "system_node_label_key" {
  description = "Label key the managed node group carries. Everything in the platform layer that must not sit on a GPU node selects on it."
  type        = string
  default     = "llm-eks.io/role"
}

variable "system_node_label_value" {
  description = "Label value for system nodes."
  type        = string
  default     = "system"
}

# ------------------------------------------------------------------ monitoring

variable "monitoring_namespace" {
  description = "Namespace for Prometheus, Grafana, the image renderer and the DCGM exporter."
  type        = string
  default     = "monitoring"
}

variable "kube_prometheus_stack_chart_version" {
  description = "kube-prometheus-stack chart version from the prometheus-community repository."
  type        = string
  default     = "90.0.0"
}

variable "dcgm_exporter_chart_version" {
  description = "dcgm-exporter chart version from NVIDIA's helm-charts repository."
  type        = string
  default     = "4.8.3"
}

variable "nvidia_device_plugin_chart_version" {
  description = <<-EOT
    NVIDIA device plugin chart version. Karpenter does not consider a GPU node
    initialized until a device plugin advertises nvidia.com/gpu, so this is not
    optional on a cluster with a GPU NodePool.
  EOT
  type        = string
  default     = "0.20.0"
}

variable "grafana_image_renderer_tag" {
  description = "Image tag for the Grafana image renderer. `mise run screenshot` renders every published dashboard through it, so it is part of the stack, not an extra."
  type        = string
  default     = "v5.12.3"
}

variable "prometheus_retention" {
  description = "How long Prometheus keeps samples. A window is measured in hours and the raw output is copied out to materials/measurements before teardown, so this is short on purpose."
  type        = string
  default     = "24h"
}

variable "prometheus_storage_size" {
  description = <<-EOT
    Size limit of the emptyDir Prometheus writes its TSDB to, as a Kubernetes
    quantity string. Not a PersistentVolumeClaim: the cluster stack installs no EBS
    CSI driver, so there is no StorageClass to provision one from and a
    volumeClaimTemplate would leave the pod Pending forever. The series live as long
    as the pod does, which for a window measured in hours is the whole story; the
    raw output is copied out to materials/measurements before teardown.
  EOT
  type        = string
  default     = "20Gi"
}

variable "grafana_admin_secret_arn" {
  description = <<-EOT
    ARN of the AWS Secrets Manager secret holding the Grafana administrator
    credentials, as a JSON object with `username` and `password` keys. Created
    inside a cloud window and referenced here by ARN only: the password never
    appears in this repository, in a chart value, or in Terraform state. External
    Secrets reads it and writes the in-cluster Secret the Grafana chart mounts.
  EOT
  type        = string
}

variable "external_secrets_namespace" {
  description = "Namespace for the External Secrets controller."
  type        = string
  default     = "external-secrets"
}

variable "external_secrets_chart_version" {
  description = "external-secrets chart version from charts.external-secrets.io."
  type        = string
  default     = "2.10.0"
}

# ------------------------------------------------------------------ autoscaling

variable "keda_namespace" {
  description = "Namespace for the KEDA operator and its metrics adapter."
  type        = string
  default     = "keda"
}

variable "keda_chart_version" {
  description = "KEDA chart version from kedacore.github.io/charts."
  type        = string
  default     = "2.20.2"
}

variable "inference_min_replicas" {
  description = <<-EOT
    Lower bound KEDA scales the inference deployment to. Zero is the point of the
    exercise: at zero the last GPU pod goes away, Karpenter consolidates the node
    and the Spot bill stops. Read ADR 0046 before changing it; at zero the vLLM
    queue metric does not exist, so waking up is not automatic.
  EOT
  type        = number
  default     = 0
}

variable "inference_max_replicas" {
  description = "Upper bound KEDA scales the inference deployment to. One replica per GPU node, so this and gpu_nodepool_cpu_limit have to agree."
  type        = number
  default     = 2
}

variable "inference_queue_threshold" {
  description = "Target value for the vLLM waiting-queue metric, in requests per replica. KEDA adds replicas while the queue is above it."
  type        = string
  default     = "4"
}

variable "inference_queue_activation_threshold" {
  description = "Value the vLLM waiting-queue metric must exceed before KEDA activates the deployment from zero."
  type        = string
  default     = "0"
}

variable "inference_cooldown_period" {
  description = "Seconds KEDA waits after the last activity before scaling back to inference_min_replicas."
  type        = number
  default     = 300
}

# ------------------------------------------------------------------ inference

variable "inference_namespace" {
  description = "Namespace for the vLLM deployment."
  type        = string
  default     = "inference"
}

variable "vllm_image" {
  description = "vLLM server image repository. The root passes the ECR cache repository here when vllm_image_from_cache is on, and null otherwise."
  type        = string
  default     = "vllm/vllm-openai"
  nullable    = false
}

variable "vllm_image_tag" {
  description = "vLLM server image tag."
  type        = string
  default     = "v0.28.0"
}

variable "vllm_image_digest" {
  description = <<-EOT
    Digest of the vLLM image, pinned alongside the tag so that a retagged image
    cannot change what runs. Empty falls back to the tag alone.
  EOT
  type        = string
  default     = "sha256:61fc8a896b0a4fbbbdc063bc4b0dbc25ce98e02b5050c24aeb7830ac02039b14"
  nullable    = false
}

variable "vllm_engine_start_method" {
  description = <<-EOT
    How vLLM's API server starts the EngineCore process, as
    VLLM_WORKER_MULTIPROC_METHOD: "fork" or "spawn". Empty, the default, sets
    nothing and `vllm serve` uses spawn, which imports vLLM and torch a second time
    in the new process before the engine starts. ADR 0087.
  EOT
  type        = string
  default     = ""
  nullable    = false

  validation {
    condition     = contains(["", "fork", "spawn"], var.vllm_engine_start_method)
    error_message = "vllm_engine_start_method must be \"\", \"fork\" or \"spawn\"."
  }
}

variable "vllm_model_info_cache" {
  description = <<-EOT
    Mounts vLLM's model registry cache, a JSON file per model class shipped in the
    chart, at VLLM_CACHE_ROOT/modelinfos. Without it every cold start inspects the
    model class in a separate Python process that imports vLLM and the model's
    module again. The files match the default vLLM image; a file that does not
    match is ignored. false, the default, mounts nothing. ADR 0087.
  EOT
  type        = bool
  default     = false
  nullable    = false
}

variable "vllm_compile_cache_seed_path" {
  description = <<-EOT
    Directory inside the vLLM image that holds a torch.compile cache
    (torch_compile_cache/ as vLLM wrote it). Set, the vLLM container links its
    files into VLLM_CACHE_ROOT before vLLM starts, copying nothing, so a cold start
    loads compiled artifacts instead of compiling. Empty, the default, compiles on
    every cold start. The image must have been built with the cache at that path
    (ADR 0085, 0087).
  EOT
  type        = string
  default     = ""
  nullable    = false

  validation {
    condition     = var.vllm_compile_cache_seed_path == "" || can(regex("^/[A-Za-z0-9._/-]+$", var.vllm_compile_cache_seed_path))
    error_message = "vllm_compile_cache_seed_path must be empty or an absolute path."
  }
}

variable "weights_sync_image" {
  description = "Image for the init container that stages model weights out of S3. The AWS CLI image at the version repo/mise.toml pins."
  type        = string
  default     = "amazon/aws-cli"
}

variable "weights_sync_image_tag" {
  description = "Tag for the weights sync image."
  type        = string
  default     = "2.36.41"
}

variable "weights_bucket_name" {
  description = "Name of the model weights bucket created by infra/bootstrap. The init container syncs one prefix out of it."
  type        = string
}

variable "weights_repo" {
  description = <<-EOT
    Hugging Face id of the weights to load, when they are not model_id's own: for
    example the FP8 checkpoint of the same model. Selects the bucket prefix
    models/<weights_repo>; model_id stays the served name and the metric label. Must
    be named by one of scripts/weights*.json. Empty means model_id. ADR 0077.
  EOT
  type        = string
  default     = ""
}

variable "model_id" {
  description = <<-EOT
    Hugging Face repository id of the model to serve. It names the prefix inside the
    weights bucket and is what vLLM reports in the model_name label on every metric.
    The default is Apache-2.0 licensed and ungated, so the weights can be mirrored
    into the bucket without a token.
  EOT
  type        = string
  default     = "Qwen/Qwen2.5-7B-Instruct"
}

variable "weights_loader" {
  description = <<-EOT
    How the weights reach vLLM. "copy": an init container syncs the bucket prefix into
    an emptyDir and vLLM loads from disk. "stream": vLLM reads the prefix straight from
    S3 with --load-format runai_streamer, no init container and no copy on disk. Both
    read with the inference role's s3:ListBucket and s3:GetObject. "stream" is the
    default since window 5 measured it (ADR 0076, ADR 0078).
  EOT
  type        = string
  default     = "stream"

  validation {
    condition     = contains(["copy", "stream"], var.weights_loader)
    error_message = "weights_loader must be \"copy\" or \"stream\"."
  }
}

variable "model_max_len" {
  description = <<-EOT
    Context length vLLM is started with. Weights plus KV cache have to fit in the
    accelerator's memory, and on the smallest whitelisted GPU type there is not much
    room left after the weights. Raise it once a window has measured what fits.
  EOT
  type        = number
  default     = 8192
}

variable "gpu_memory_utilization" {
  description = "Fraction of accelerator memory vLLM is allowed to reserve, passed as --gpu-memory-utilization."
  type        = string
  default     = "0.90"
}

variable "vllm_quantization" {
  description = "Online quantization method passed to vLLM as --quantization; empty for none. Validated by the root stack (ADR 0071)."
  type        = string
  default     = ""
}

variable "inference_service_port" {
  description = "Port the inference Service listens on. vLLM's OpenAI-compatible server serves both the API and /metrics on it."
  type        = number
  default     = 8000
}
