# vProfile EKS infrastructure

Terraform provisions an Amazon EKS cluster, a managed node group, and an EBS
CSI add-on in a VPC with two public subnets. The Kubernetes API is public and
worker nodes receive public IPs. The setup helper provisions a missing EKS
cluster, installs Argo CD, and deploys vProfile from Git.

## Prerequisites

- Terraform 1.5 or later, AWS CLI v2, and `kubectl`.
- AWS credentials for the deployment account with access to the Terraform
  state and permission to manage the resources in [main.tf](main.tf).
- An existing private S3 bucket for Terraform state. Enable versioning for
  state recovery. [backend.tf](backend.tf) defaults to `gitops-tf` in
  `us-east-1` with the key `vprofile/eks/terraform.tfstate`.

Run the examples from the repository root. Use the same backend and workspace
throughout, and coordinate local and CI runs that share the state.

Before using the setup or CI helper, create the shared config from the
[example][helper-config] if it does not exist yet.

```bash
if [ ! -e helpers/vprofile-helpers.conf ]; then
  cp helpers/vprofile-helpers.conf.example helpers/vprofile-helpers.conf
fi
```

Fill in the section for the helper you plan to run. Git ignores the local copy.

## 1. Provision the cluster separately (optional)

For a separate local deployment, review the plan before confirming
`terraform apply`. See [Terraform settings](#terraform-settings) to change the defaults, or use
[manual apply in GitHub Actions](#apply-after-merging-to-main) to deploy from CI.

```bash
aws sts get-caller-identity
terraform init
terraform plan
terraform apply
```

If GitHub Actions created the cluster, grant the local operator's IAM principal
Kubernetes access before connecting. The cluster creator gets initial admin
access by default. [EKS access entries][eks-access]

Update your kubeconfig and check that the nodes are ready. Replace `us-east-1`
if you changed the Terraform `region` input.

```bash
cluster_name=$(terraform output -raw cluster_name)
aws eks update-kubeconfig --name "$cluster_name" --region us-east-1
kubectl get nodes
```

## 2. Set up Argo CD and vProfile

Run [the setup helper](helpers/setup-vprofile.sh) to use an existing
EKS cluster with ready nodes or to provision a new one. Install `eksctl`, Helm,
`curl`, and the Argo CD CLI (`argocd`). Cluster creation also requires
Terraform and `jq`. Use AWS credentials that can administer the cluster,
create the load balancer controller's IAM policy and service account stack, and grant the EKS worker
role access to ECR. The helper uses `eksctl` to create the stack in CloudFormation.

Open **AWS Certificate Manager** in the cluster's region (`us-east-1` by
default). Find an **Issued** certificate that covers your Argo CD hostname,
open it, and copy its **ARN**. Set `ARGOCD_SETUP_CERTIFICATE_ARN` to that value.
If you need a new certificate, request one for your hostname and complete ACM's
validation first. The load balancer uses the certificate to serve Argo CD
over HTTPS. [Find your certificate ARN][acm-details]

The checked-in [argocd-ingress.yaml](argocd-ingress.yaml) already references a
certificate for `argocd.kalister.biz`. Check ACM to see whether you can reuse
that certificate. After the load balancer is created, you'll need access to
your DNS provider to point the Argo CD hostname at it.

`ARGOCD_SETUP_MANIFEST_REPO` is the path to your local Helm repository checkout.
Relative paths start from the directory where you run the script. Use an
absolute path to reuse the same setting from any directory.
The helper writes or overwrites the vProfile project and application YAML
files in that folder's `argocd/` directory. Set `ARGOCD_SETUP_GIT_REPO` to the
SSH clone URL Argo CD uses to fetch `helm/vprofile` from `main`. Set
`ARGOCD_SETUP_SSH_KEY` to the path to a private key with read access to that
repository.

`ARGOCD_SETUP_SERVER` is an optional hostname override for `argocd login`.
The helper logs in to `ARGOCD_SETUP_DOMAIN` by default.

Fill in the Argo CD section in `helpers/vprofile-helpers.conf`.
Command-line options override the matching `ARGOCD_SETUP_` settings.
Terraform names the new node group `<cluster-name>-nodes`. For an existing
cluster with a custom node group name, set `ARGOCD_SETUP_NODEGROUP` or pass
`--nodegroup`.
Setup uses a temporary kubeconfig to point Helm and kubectl at the same EKS
cluster.

```bash
bash helpers/setup-vprofile.sh
```

1. The helper checks whether the cluster exists in the configured region for
   the current AWS account. If it is missing, the helper initializes
   Terraform from the infrastructure repository root and plans with the
   setup region and cluster name. The plan uses the configured S3 backend
   and selected workspace. Review it before applying
   unless you passed `--yes`. Plans that include deletions are rejected.
   If the cluster already exists, setup skips Terraform.
2. The helper sets up the controller's IAM policy and service account, then
   installs cert-manager, the AWS Load Balancer Controller, and Argo CD.
   It overwrites and applies [argocd-ingress.yaml](argocd-ingress.yaml).
3. The helper waits up to 600 seconds for the public load balancer hostname.
   Adjust this with `ARGOCD_SETUP_ALB_WAIT_SECONDS` or `--alb-wait-seconds`.
   When it prints the hostname, create the requested CNAME. Once it resolves,
   continue and log in as `admin` with the generated password printed in the
   terminal. On reruns against an existing installation, the helper prompts
   to reset the admin password and restart `argocd-server` before login.
   `--yes` approves the reset automatically. The new password replaces any
   password previously set in the UI.
4. The helper registers the Helm repository, grants the worker node role
   `AmazonEC2ContainerRegistryFullAccess`, and writes and applies the project
   and application manifests under `argocd/` in the local checkout. Argo CD
   syncs vProfile to the `vprofile` namespace.

Change the initial admin password and check health with `argocd app get vprofile`.
Use `--help` for the flags. The Git source must have the chart at
`helm/vprofile` on `main`.

## 3. Tear down the cluster

Back up any application data you need to keep. Run
[the teardown helper](helpers/teardown-vprofile.sh) while the cluster and
its controllers are still running. You need `eksctl` and `jq`, plus Helm for
full teardown. Use the deployment's Terraform backend, workspace, and inputs,
with AWS and Kubernetes permissions to remove the resources.

Teardown reads the same config as setup and reuses the region, cluster, and
Git repository. Full teardown also reuses the IAM policy name and cert-manager
version. The [shared config][helper-config] has two teardown-only settings for
the wait timeout and Terraform directory. Command-line options take precedence.

Choose one command. Both can end with `terraform destroy` for the whole
workspace.

```bash
# Clear ingress dependencies and review Terraform destroy.
bash helpers/teardown-vprofile.sh

# Also uninstall Argo CD, vProfile, and the setup add-ons.
bash helpers/teardown-vprofile.sh --full-destroy
```

The helper verifies the cluster against Terraform state, pauses vProfile
auto-sync, and deletes the vProfile and Argo CD ingresses in that order.
Remove each manual CNAME before confirming its ingress deletion. The helper
waits for the load balancers, target groups, and controller security groups
to clear before removing the controller IAM service account and its stack.

With `--full-destroy`, review the volumes before typing `delete vprofile data`.
Volumes with a `Delete` reclaim policy can lose their backing storage. Full mode
also removes the Argo CD project, repository credential, both Helm releases,
and unused cert-manager components. Approve removal of the controller IAM policy
only if setup created it for this deployment.

Type the cluster name to open the destroy plan, then review and confirm it
in Terraform. If you supplied setup values only through CLI flags, make sure
teardown uses those same values. See `--help`.

If you only ran Terraform and the cluster has no workloads or external
dependencies, run `terraform destroy` and review its plan.

### Check for remaining AWS resources

Review retained storage, the ACM certificate, the state bucket, and any
GitHub Actions IAM roles separately. The read-only
[cost inventory helper](helpers/check-aws-cost-resources.sh) lists common
resources that may incur charges. It needs AWS list and describe permissions.

```bash
bash helpers/check-aws-cost-resources.sh --region us-east-1
```

Omit the region to scan all enabled regions. Discovery uses the configured
AWS region or `us-east-1` when none is set. The helper lists any failed lookups
and exits with status 1 if the report is incomplete. Check AWS Billing and
Cost Management for actual charges.

## Terraform settings

Use a local `terraform.tfvars` file or `-var` to override the defaults in
[variables.tf](variables.tf). Git ignores local variable files. Keep
`.terraform.lock.hcl` under version control to share provider selections with CI.

| Input | Default | Purpose |
| --- | --- | --- |
| `region` | `us-east-1` | Region for the cluster and VPC. |
| `cluster_name` | `vprofile-eks-cluster` | Cluster name and resource prefix. |
| `vpc_cidr` | `10.0.0.0/16` | VPC address range. |
| `subnet_cidrs` | `["10.0.1.0/24", "10.0.2.0/24"]` | CIDR ranges for the two public subnets. |
| `instance_type` | `t3.large` | Worker node instance type. |
| `node_min_size` | `1` | Minimum node count. |
| `node_max_size` | `2` | Maximum node count. |
| `node_desired_size` | `1` | Desired node count. |

## GitHub Actions

The Plan and Apply workflows use the Terraform defaults and backend checked into the
repository. Review those settings before deploying with CI.

### Pull request and main plans

The [Terraform workflow](.github/workflows/terraform.yml) runs when a PR
targeting `main` opens, reopens, or receives new commits. It validates Terraform
without AWS credentials. For branches in the same repository, it also runs
`terraform plan` against S3 state. Find the plan under **Checks →
Terraform Validate and Plan → Plan**. Fork PRs run validation only. Keep
**Send write tokens to workflows from pull requests** disabled.

Each push to `main`, including a PR merge, validates the configuration and
runs a fresh read-only plan against the S3 state. Find the result in
**Actions → Terraform → Terraform Validate and Plan → Plan**.

To receive a Telegram reminder when that plan contains changes, set
`TELEGRAM_BOT_TOKEN` and `TELEGRAM_CHAT_ID` in **Settings → Secrets and
variables → Actions**. The message links to the plan and the manual Apply
workflow. An empty plan skips the reminder. A plan error fails the job.

The [Terraform Failure Notification workflow](.github/workflows/terraform-failure-notification.yml)
uses the same Telegram secrets. It sends a run link when **Terraform** fails
or times out after a push to `main`, or when a manual **Terraform Apply** from
`main` fails or times out. Pull request results stay in GitHub Checks.

The [CI setup helper](helpers/setup-terraform-ci.sh) configures the plan and
apply roles in one run. Use AWS credentials that can manage the GitHub OIDC
provider and both roles. To set the GitHub variables automatically, install
GitHub CLI (`gh`) and run `gh auth login` before running the helper.
The [IAM policy templates](helpers/policies) define the Plan and Apply
permissions and the GitHub OIDC trust policy.

Fill in the Terraform CI section of `helpers/vprofile-helpers.conf`. Set
`TF_CI_PLAN_ROLE_NAME` and `TF_CI_APPLY_ROLE_NAME` to different role names,
and copy the bucket and full key from [backend.tf](backend.tf).
Use the exact `sub` claim from a pull request run as `TF_CI_PLAN_OIDC_SUBJECT`.
GitHub supports both the legacy format `repo:OWNER/REPO:pull_request` and the
immutable format `repo:OWNER@OWNER_ID/REPO@REPO_ID:pull_request`. Use the
GitHub OIDC debugger to check the claim. [GitHub OIDC debugging][github-oidc-debug]

Command-line options override the file. Run the helper with `--help` for the flags.

Use an IAM role dedicated to Terraform plans. The helper checks
existing role policies and installs the read-only policy before granting
GitHub trust. It uses the configured PR subject and derives the exact main
branch subject from the repository identity in `TF_CI_APPLY_OIDC_SUBJECT`.
The role can read the configured S3 state and AWS resource metadata.

If you set up the roles before this workflow started planning on `main`,
rerun the updated helper before merging it so IAM accepts main runs. Use
`bash helpers/setup-terraform-ci.sh --no-gh` if both ARN variables are
already set.

### Apply after merging to main

Set up the [Terraform Apply workflow](.github/workflows/terraform-apply.yml)
once before the first run.

1. Create a GitHub environment named `eks` and restrict it to `main` under
   **Deployment branches and tags**.
2. Set `TF_CI_GITHUB_REPO`, `TF_CI_APPLY_ROLE_NAME`,
   `TF_CI_APPLY_OIDC_SUBJECT`, `TF_CI_APPLY_REGION`, and
   `TF_CI_APPLY_CLUSTER_NAME` in `helpers/vprofile-helpers.conf`.
   Copy the exact `sub` claim for the `eks` environment. The immutable
   subject for this repository is shown below. [GitHub OIDC reference][github-oidc]

   ```text
   repo:MrKalister@90730760/vprofile-infra@1460704839:environment:eks
   ```
3. Run the helper to configure both roles.

   ```bash
   bash helpers/setup-terraform-ci.sh
   ```

   With `TF_CI_APPLY_POLICY_ARN` unset, the helper adds the inline policy
   `TerraformApply` to a new Apply role or an existing role without permissions
   policies. The policy covers the EKS cluster, its VPC and IAM resources,
   and read/write access to the configured S3 state. Set the helper's region
   and cluster name to match the deployment. You can also supply them with
   `--apply-region` and `--apply-cluster`. These settings scope the generated
   policy and do not change Terraform inputs.
   The helper keeps a role's existing permissions. Set
   `TF_CI_APPLY_POLICY_ARN` to attach a customer-managed policy from the
   same AWS account.

   The helper sets OIDC trust to the configured subject with audience
   `sts.amazonaws.com` and ensures a maximum session duration of at least two
   hours. With `gh`, it sets both variables without printing their ARN values.
   Pass `--no-gh` or set `TF_CI_SET_GITHUB_VARIABLES=false` to print the ARNs
   for manual entry.

   - Set `TERRAFORM_PLAN_ROLE_ARN` under **Settings → Secrets and variables →
     Actions → Variables**.
   - Set `TERRAFORM_APPLY_ROLE_ARN` under **Settings → Environments → eks →
     Environment variables**.

After merging a pull request into `main`, check the plan in
**Actions → Terraform**. To deploy, go to **Actions → Terraform Apply →
Run workflow**, select `main`, and click **Run workflow** in the dropdown.
The manual run checks that its commit is still at the tip of `main`, then
creates and applies a fresh plan. If `main` has advanced, start a new run.

[acm-details]: https://docs.aws.amazon.com/acm/latest/userguide/gs-acm-describe.html
[eks-access]: https://docs.aws.amazon.com/eks/latest/userguide/access-entries.html
[github-oidc]: https://docs.github.com/en/actions/reference/security/oidc
[github-oidc-debug]:
  https://docs.github.com/en/actions/reference/security/oidc#debugging-your-oidc-claims
[helper-config]: helpers/vprofile-helpers.conf.example
