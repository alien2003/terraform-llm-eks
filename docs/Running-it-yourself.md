# Running it yourself

The README has the short version. This page is the order I would do it in on a new account, with the parts
that took me a window or two to learn written down, so they do not take you one.

It costs real money. Windows 4 to 6, each with one or two GPU cold starts, cost $0.58 to $0.76 apiece in Cost
Explorer, in us-east-1 at the Spot prices of December 2026; [Windows and costs](Windows-and-costs.md) has
every one I ran.

## What you need

An AWS account you are willing to spend in. Mine is a personal account on the paid plan with Free Tier
credits, and every threshold in the guardrails assumes that: they are on gross spend with credits excluded. An
email address for the alerts. A phone number only if you will verify it out of the SNS SMS sandbox first.
[mise](https://mise.jdx.dev) for the toolchain, and a container runtime for the local test suite. A Docker Hub
account with a read-only access token, for the pull-through cache, from the second window on.

## 1. Locally, with no credentials

```console
mise install
mise run lint
mise run test
```

`lint` runs every static check CI runs; `test` brings up a kind cluster and tests the non-GPU components.
Neither needs AWS. If they are not green on your machine, nothing after this will go better.

## 2. Identities, by hand

Three identities exist outside Terraform, created once in the console or CloudShell:

| Identity | Name | What it may do |
| --- | --- | --- |
| Base IAM user | `llm-eks-human` | One access key; may assume the two roles and disable its own key, nothing else |
| Administrator role | `llm-eks-admin` | Apply and destroy `infra/guardrails`, raise the quota |
| Operator role | `llm-eks-operator` | Created by `infra/guardrails`; every other apply |

The base user's key is the only long-lived credential in the project. Your AWS CLI configuration gets two
assume-role profiles, `llm-eks-admin` and `llm-eks-operator`, on top of it. `mise run auth operator` prints
the assumed-role ARN or fails loudly, and is the first thing every window runs.

Keep the admin profile block commented out except in the two moments that need it: applying the guardrails and
destroying them. A commented-out block is not a control, but it does stop an accidental `--profile
llm-eks-admin`.

## 3. Guardrails, with the administrator role

This is the one apply that runs by hand. `infra/guardrails/README.md` has the commands and the variables; read
it before you run them. `alert_email` is required, and the email subscriptions must be confirmed from the
inbox before they deliver anything.

Then raise the one quota the project needs, `All G and VT Spot Instance Requests`, from 0 to 8 vCPU, under the
administrator profile. The target is published to SSM by the stack and the quota code is looked up at run time
rather than written down anywhere. Expect it to take a while: my first request was denied within the hour and
went through on appeal.

Check the result as the operator:

```console
mise run guard-status
mise run guard-drill
```

`guard-status` should be green. `guard-drill` runs the boundary through its cases with `--dry-run` and the
policy simulator; on my account the last run passed 77 of 77. [Money safety](Money-safety.md) explains what it
checks.

## 4. The first window, with the cache off

`infra/bootstrap` creates the Docker Hub secret for the ECR pull-through cache empty, and ECR refuses the
Docker Hub rule while the secret has no value. So the first window on a new account runs with both cache
switches off and pulls the vLLM image from Docker Hub directly:

```console
TF_VAR_enable_dockerhub_cache=false TF_VAR_vllm_image_from_cache=false \
  mise run up WINDOW_ID=1 WINDOW_HOURS=2 APPROVED_AT=<utc time you approved it>
```

During that window, put the Docker Hub credential into the secret by hand; `infra/bootstrap/README.md` has a
command that reads it from the keyboard, so the token never lands on a command line or in shell history. `mise
run up` checks the secret before it arms the timer and stops with that instruction while the secret is empty.

The model weights come from Hugging Face once, locally: `scripts/weights.sh fetch` needs no AWS and no window.
`mise run up` refuses to arm the timer unless the weights are either in the bucket already or in a verified
local copy, and uploads that copy during the apply.

Close with `mise run down`. It destroys the cluster, audits, and disarms the timer only if the audit is clean.
[Window protocol](Window-protocol.md) has what each step checks.

## 5. Every window after that

```console
mise run up WINDOW_ID=<n> WINDOW_HOURS=<h> APPROVED_AT=<utc>
# the work you planned
mise run down
```

Wake the model by scaling the vLLM deployment to one replica, and put it back to zero when you are done:
Karpenter removes the GPU node two minutes later. `mise run bench` scales it up and waits for Ready on its
own. Leave ten minutes between one GPU node terminating and the next wake, or the new node waits for the Spot
quota the old one is still holding.

## The switches worth knowing

All in `infra/cluster`, all with defaults that are what I measured last:

| Variable | Default | What it changes |
| --- | --- | --- |
| `weights_loader` | `stream` | `copy` puts an init container back that copies the weights to disk first |
| `weights_repo` | the FP8 checkpoint | Empty serves the model's own FP16 weights |
| `gpu_instance_store_policy` | `RAID0` | Empty keeps containerd and kubelet on the gp3 root |
| `vllm_image_from_cache` | `true` | `false` pulls from Docker Hub directly |
| `gpu_fast_image_pull` | `false` | `true` turns on SOCI parallel pull; measured, not worth it for this image |

## Tearing it all down

`mise run down` leaves the guardrails and the bootstrap stack standing: buckets, the cache rules, the secret
and any cached image. They cost about $0.06 a day between windows. To remove everything, once the last window
is closed and the audit is clean: delete the cached image's repository under `llm-eks-cache/` by hand,
because ECR created it and no Terraform state holds it. Then, as the operator in `infra/bootstrap`, run
`terraform apply` with `force_destroy_buckets` set to true, and only after that `terraform destroy` with the
same setting. The flag only takes effect once an apply has written it to the state; set on the destroy alone,
it does nothing and the destroy stops at the first bucket that still holds objects. Then destroy
`infra/guardrails` with the administrator role, last of all. Comment the admin profile back out afterwards and
check that `aws sts get-caller-identity --profile llm-eks-admin` fails.
