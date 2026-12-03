# vProfile EKS infrastructure

Terraform creates an Amazon EKS cluster with a public API, managed nodes in public
subnets, and the EBS CSI add-on. The setup helper installs Argo CD and deploys
vProfile from a Helm chart in Git.

## 1. Prerequisites

Run the helpers from the repository root in a terminal with Bash 4+.

| Tool | Setup guide |
| --- | --- |
| Terraform 1.5+ | [Install Terraform][terraform] |
| AWS CLI v2 | [Install AWS CLI][aws-cli] and [configure credentials][aws-auth] |
| kubectl and eksctl | [Install kubectl][kubectl] and [install eksctl][eksctl] |
| Helm and Argo CD CLI | [Install Helm][helm] and [install the Argo CD CLI][argocd] |
| jq and curl | [Install jq][jq] and [install curl][curl] |
| GitHub CLI (optional for CI) | [Install gh][gh] and [run gh auth login][gh-auth] |

1. Check that your active AWS credentials point to the intended deployment account.
   The credentials need access to Terraform state and permission to manage AWS
   resources, including IAM and CloudFormation.

   ```bash
   aws sts get-caller-identity
   ```

2. Create or reuse a private S3 bucket for Terraform state. Enable versioning
   for recovery and update [backend.tf](backend.tf) to match the bucket and state key.
3. Clone the Helm repository with `helm/vprofile` on `main` and have an SSH key
   with read access. Choose an Argo CD hostname you manage in DNS and get an
   issued ACM certificate for it in the EKS region. [ACM guide][acm]

## 2. Configure the helpers

Copy the [example config](helpers/vprofile-helpers.conf.example) to a local file.

```bash
if [ ! -e helpers/vprofile-helpers.conf ]; then
  cp helpers/vprofile-helpers.conf.example helpers/vprofile-helpers.conf
fi
```

Replace the placeholders in the sections you use, following the comments.

Review Terraform defaults in [variables.tf](variables.tf).
Use `terraform.tfvars` for local overrides.
Use the same backend and workspace for setup and teardown.

## 3. Set up EKS and vProfile

For an existing cluster, including one created by CI, verify that your AWS identity
has Kubernetes admin access. Check for ready managed nodes, an IAM OIDC provider,
and public subnets for the load balancer.
[EKS access guide][eks-access] · [Load balancer prerequisites][alb]

Set `ARGOCD_SETUP_SECRETS_FILE` in `helpers/vprofile-helpers.conf` to the path of
your secrets file, for example `~/.config/vprofile/secrets.env`. You can override
it with `--secrets-file PATH`. Relative paths are resolved from the directory
where you run setup. Keep the file outside the repository and readable by the
user running setup.

```dotenv
DB_USERNAME=<database-username>
DB_PASSWORD=<database-password>
RABBITMQ_USERNAME=<rabbitmq-username>
RABBITMQ_PASSWORD=<rabbitmq-password>
```

Include each required key once, with a non-empty, single-line value in
`KEY=value` format. You can add other `KEY=value` entries. Kubectl reads the file
directly and sends all entries to the same Secret, so include only values meant
for that Secret. Quotes, spaces, and dollar signs after the first `=` are part of
the value.

1. Run the setup helper and review the prompts. It provisions EKS if needed and
   waits for it to become active. After configuring kubeconfig and checking API
   access, setup ensures the `vprofile` namespace exists and creates or updates
   the `vprofile-secrets` Secret. It then installs cert-manager, the load balancer
   controller, and Argo CD before configuring the application for automatic sync.

   ```bash
   bash helpers/setup-vprofile.sh
   ```

2. Create the DNS CNAME printed by the helper. Wait for it to resolve, then continue.
3. At the login prompt, use the generated `admin` password. After setup completes,
   change the password and check sync and health with `argocd app get vprofile`.

Setup rewrites `argocd-ingress.yaml` in this repo and the vProfile manifests in the
Helm checkout. On reruns, it prompts before resetting the Argo CD admin password.

## 4. Tear down

1. **Remove DNS records first.** At your DNS provider, delete any CNAMEs you
   manually created for this deployment's vProfile and Argo CD load balancers.
2. Back up application data.
3. Run teardown while the cluster and controllers are still running.

   ```bash
   bash helpers/teardown-vprofile.sh
   ```

The helper removes the ingresses, vProfile application, and controller AWS resources
before Terraform destroys the entire workspace. It prompts before deleting app data
and lets you review the Terraform plan.

To approve application data deletion, Terraform destroy, and the other prompts
automatically, use the following command in step 3. Automatic IAM policy deletion
requires an unused controller policy that setup tagged for this cluster.

```bash
bash helpers/teardown-vprofile.sh --yes
```

Review retained volumes, ACM certificates, the state bucket, and CI roles separately.
Use the cost inventory helper to list resources that may incur charges.

```bash
bash helpers/check-aws-cost-resources.sh
```

## 5. GitHub Actions

1. In **Settings → Environments**, create `eks`. Under **Deployment branches and
   tags**, allow deployments from `main` only.
2. Fill in the Terraform CI section of the helper config. Match the checked-in
   backend and use the exact OIDC subjects for the PR and `eks` environment.
   [Check OIDC claims][github-oidc]
3. Run the CI setup helper with AWS permissions to manage the GitHub OIDC provider
   and IAM roles. It sets up the Plan and Apply roles and publishes their ARNs as
   GitHub Actions variables.

   ```bash
   bash helpers/setup-terraform-ci.sh
   ```

   Use `--no-gh` to print the ARNs and set the variables manually as described in
   the config.

[Terraform](.github/workflows/terraform.yml) validates PRs to `main` and runs a
read-only plan for same-repository PRs and pushes to `main`. Fork PRs validate
only. Keep **Send write tokens to workflows from pull requests** disabled.

Review PR plans under **Checks** and the `main` plan under **Actions → Terraform**.
To deploy, use **Actions → Terraform Apply → Run workflow** and select `main`.
[Terraform Apply](.github/workflows/terraform-apply.yml) creates and applies a
fresh plan. Both workflows use the checked-in Terraform settings and default workspace.

For optional Telegram reminders when a plan on `main` has changes, set
`TELEGRAM_BOT_TOKEN` and `TELEGRAM_CHAT_ID` as repository Actions secrets.
These also enable alerts when a plan or apply on `main` fails or times out.

[terraform]: https://developer.hashicorp.com/terraform/install
[aws-cli]: https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html
[aws-auth]:
  https://docs.aws.amazon.com/cli/latest/userguide/cli-chap-authentication.html
[kubectl]: https://kubernetes.io/docs/tasks/tools/
[eksctl]: https://docs.aws.amazon.com/eks/latest/eksctl/installation.html
[helm]: https://helm.sh/docs/intro/install/
[argocd]: https://argo-cd.readthedocs.io/en/stable/cli_installation/
[jq]: https://jqlang.org/download/
[curl]: https://curl.se/download.html
[gh]: https://github.com/cli/cli#installation
[gh-auth]: https://cli.github.com/manual/gh_auth_login
[acm]: https://docs.aws.amazon.com/acm/latest/userguide/gs-acm-describe.html
[eks-access]: https://docs.aws.amazon.com/eks/latest/userguide/grant-k8s-access.html
[alb]: https://docs.aws.amazon.com/eks/latest/userguide/alb-ingress.html#prerequisites
[github-oidc]:
  https://docs.github.com/en/actions/reference/security/oidc#debugging-your-oidc-claims
