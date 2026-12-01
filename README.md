# vProfile EKS infrastructure

Terraform provisions an Amazon EKS cluster, a managed node group, and an EBS
CSI add-on in a VPC with two public subnets. The Kubernetes API is public and
worker nodes receive public IPs. The setup helper installs Argo CD and deploys
vProfile from Git.

## Prerequisites

- Terraform 1.5 or later, AWS CLI v2, and `kubectl`.
- AWS credentials for the deployment account with access to the Terraform
  state and permission to manage the resources in [main.tf](main.tf).
- An existing private S3 bucket for Terraform state. Enable versioning for
  state recovery. [backend.tf](backend.tf) defaults to `gitops-tf` in
  `us-east-1` with the key `vprofile/eks/terraform.tfstate`.

Run the examples from the repository root. Use the same backend and workspace
throughout, and coordinate local and CI runs that share the state.

## GitHub Actions

The [Terraform workflow](.github/workflows/terraform.yml) runs when a pull
request targeting `main` opens, reopens, or receives new commits. It runs
`terraform validate` without AWS credentials. For PRs from branches in this
repository, it then runs `terraform plan` against the S3 state. View the plan
under **Checks → Terraform Validate and Plan → Plan**. Deployments use the
local procedure below.

Fork PRs run validation only. Keep **Send write tokens to workflows from pull
requests** disabled so fork PRs cannot obtain AWS credentials.

### One-time setup

1. In AWS IAM, configure the GitHub OIDC provider and create a read-only plan
   role. In the role's trust policy, match the audience `sts.amazonaws.com`
   and this repository's pull request subject
   `repo:MrKalister@90730760/vprofile-infra@1460704839:pull_request`.
   [GitHub OIDC setup for AWS](https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-aws)
2. Grant the role read access to the EC2, EKS, and IAM resources Terraform
   manages, `s3:ListBucket` on `gitops-tf`, and `s3:GetObject` on
   `gitops-tf/vprofile/eks/terraform.tfstate`.
3. In the GitHub repository, open **Settings → Secrets and variables →
   Actions → Variables → New repository variable**. Enter
   `TERRAFORM_PLAN_ROLE_ARN` as the name and the full IAM role ARN as the value,
   then click **Add variable**.

The CI plan uses the input defaults in `variables.tf` and the backend in
`backend.tf`.

## Deploy locally
## 1. Provision the cluster

For a local deployment, review the plan before confirming `terraform apply`.
See [Terraform settings](#terraform-settings) to change the defaults, or use
[manual apply in GitHub Actions](#manual-apply) to deploy from CI.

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

Run [the setup helper](helpers/setup-argocd-vprofile.sh) once the EKS nodes are
ready. Install `eksctl`, Helm, `curl`, and the Argo CD CLI (`argocd`). Use AWS
credentials that can administer the cluster, create the load balancer
controller's IAM policy and service account stack, and grant the EKS worker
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

`ARGOCD_SETUP_MANIFEST_REPO` is the path to your local `vprofile-helm` checkout.
Relative paths start from the directory where you run the script. From the
repo root, use `../vprofile-helm` if the repos are next to each other. Use an
absolute path to reuse the same setting from any directory.
The helper writes or overwrites the vProfile project and application YAML
files in that folder's `argocd/` directory. Set `ARGOCD_SETUP_GIT_REPO` to the
SSH clone URL and `ARGOCD_SETUP_SSH_KEY` to the path to your private deploy key.

Fill in the Argo CD section in `helpers/vprofile-helpers.conf`. If you need
to create the shared config, copy the [example][helper-config] once.
Command-line options override the matching `ARGOCD_SETUP_` settings.
Setup uses a temporary kubeconfig to point Helm and kubectl at the same EKS
cluster.

```bash
bash helpers/setup-argocd-vprofile.sh
```

1. The helper sets up the controller's IAM policy and service account, then
   installs cert-manager, the AWS Load Balancer Controller, and Argo CD.
   It overwrites and applies [argocd-ingress.yaml](argocd-ingress.yaml).
2. The helper waits up to 600 seconds for the public load balancer hostname.
   Adjust this with `ARGOCD_SETUP_ALB_WAIT_SECONDS` or `--alb-wait-seconds`.
   When it prints the hostname, create the requested CNAME. Once it resolves,
   continue and log in as `admin` with the initial password printed in the
   terminal.
3. The helper registers the Helm repository, grants the worker node role
   `AmazonEC2ContainerRegistryFullAccess`, and writes and applies the project
   and application manifests under `argocd/` in the local checkout. Argo CD
   syncs vProfile to the `vprofile` namespace.

Change the initial admin password and check health with `argocd app get vprofile`.
Use `--help` for the flags. The Git source must have the chart at
`helm/vprofile` on `main`.

## 3. Tear down the cluster

Back up any application data you need to keep. Run
[the teardown helper](helpers/teardown-argocd-vprofile.sh) while the cluster and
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
bash helpers/teardown-argocd-vprofile.sh

# Also uninstall Argo CD, vProfile, and the setup add-ons.
bash helpers/teardown-argocd-vprofile.sh --full-destroy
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

Both workflows use the Terraform defaults and backend checked into the
repository. Review those settings before deploying with CI.

### Pull request plans

The [Terraform workflow](.github/workflows/terraform.yml) validates PRs
targeting `main` and plans for same-repository branches. Find the plan under
**Checks → Terraform Validate and Plan → Plan**. Keep **Send write tokens to
workflows from pull requests** disabled for fork PRs.

Use [the CI setup helper](helpers/setup-terraform-ci.sh) with active AWS
credentials that can manage the GitHub OIDC provider and plan role. To have
the helper set the repository variable, log in with `gh auth login` first.

To keep your settings in one place, copy the
[example config][helper-config] if you haven't created the shared file yet.

```bash
cp helpers/vprofile-helpers.conf.example helpers/vprofile-helpers.conf
```

Fill in the five required settings. The example shows where to find each value
and how to format it. The `TF_CI_` prefix marks settings for this helper.
Use the exact `sub` claim from a pull request run as `TF_CI_OIDC_SUBJECT`.
GitHub supports both the legacy format `repo:OWNER/REPO:pull_request` and the
immutable format `repo:OWNER@OWNER_ID/REPO@REPO_ID:pull_request`. Use the
GitHub OIDC debugger to check the claim. [GitHub OIDC debugging][github-oidc-debug]

```bash
bash helpers/setup-terraform-ci.sh
```

Command-line options override the file. You can also supply all five settings
on the command line. Run the helper with `--help` for the flags.

Use an IAM role dedicated to Terraform pull request plans. The helper checks
existing role policies and installs the read-only policy before granting
GitHub trust. It then sets the repository variable `TERRAFORM_PLAN_ROLE_ARN`.
To enter the ARN manually, set
`TF_CI_SET_GITHUB_VARIABLE=false` or pass `--no-gh`. Set the variable under
**Settings → Secrets and variables → Actions → Variables**.

### Manual apply

Set up the [Terraform Apply workflow](.github/workflows/terraform-apply.yml)
once before the first run.

1. Create a GitHub environment named `eks` and restrict it to `main` under
   **Deployment branches and tags**.
2. Create a dedicated IAM role that trusts the GitHub OIDC provider. Set its
   maximum session duration to at least two hours. Require the audience
   `sts.amazonaws.com` and this exact subject. [GitHub OIDC reference][github-oidc]

   ```text
   repo:MrKalister@90730760/vprofile-infra@1460704839:environment:eks
   ```
3. Grant the role permissions to manage the Terraform resources, including
   `iam:PassRole` for the EKS service roles. Grant `s3:ListBucket` on the state
   bucket and `s3:GetObject` and `s3:PutObject` on the state key.
4. Set `TERRAFORM_APPLY_ROLE_ARN` to the role ARN in the `eks` environment.

After merging, select `main` under **Actions → Terraform Apply → Run workflow**.
The workflow creates and applies a fresh plan. If the run reports that `main`
has advanced, start a new run.

[acm-details]: https://docs.aws.amazon.com/acm/latest/userguide/gs-acm-describe.html
[eks-access]: https://docs.aws.amazon.com/eks/latest/userguide/access-entries.html
[github-oidc]: https://docs.github.com/en/actions/reference/security/oidc
[github-oidc-debug]:
  https://docs.github.com/en/actions/reference/security/oidc#debugging-your-oidc-claims
[helper-config]: helpers/vprofile-helpers.conf.example
