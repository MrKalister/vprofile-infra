# vProfile EKS Infrastructure

Terraform configuration for the AWS infrastructure used by the vProfile GitOps example. It creates an EKS cluster and managed node group in a new VPC, along with the IAM roles and EBS CSI add-on required by the cluster.

## What Terraform creates

- A VPC with two public subnets across two available Availability Zones, an internet gateway, and a public route table.
- The `vprofile-eks-cluster` EKS control plane and its IAM role.
- A managed EKS node group and its IAM role.
- The EKS OpenID Connect provider, an IAM role for the EBS CSI driver, and the `aws-ebs-csi-driver` add-on.

The Kubernetes API endpoint is public. The worker nodes use public subnets and receive public IP addresses on launch. The default node group has one `t3.large` node and can scale to two nodes.

## Prerequisites

- Terraform 1.5 or later.
- AWS CLI credentials with permissions to manage the resources in `main.tf`.
- An S3 bucket named `gitops-tf` in `us-east-1` for the remote Terraform state. The bucket must exist before Terraform initializes the backend.

The Kubernetes and Argo CD setup also uses `kubectl`, `eksctl`, and Helm. Those tools are not required just to create or destroy the Terraform resources.

## Deploy

Run these commands from this directory:

```bash
terraform init
terraform plan
terraform apply
```

Review the plan before applying it. Terraform asks for confirmation before making changes.

After the cluster is ready, configure `kubectl` to use it:

```bash
aws eks update-kubeconfig --name vprofile-eks-cluster --region us-east-1
kubectl get nodes
```

The Terraform outputs are the cluster endpoint, name, and ARN:

```bash
terraform output
```

## Configuration

Defaults are declared in `variables.tf`. Override them with CLI options or a local `terraform.tfvars` file. Terraform variable files are ignored by Git because they may contain environment-specific values or secrets.

| Variable | Default | Purpose |
| --- | --- | --- |
| `region` | `us-east-1` | AWS Region for the cluster and network. |
| `cluster_name` | `vprofile-eks-cluster` | EKS cluster and related resource name prefix. |
| `vpc_cidr` | `10.0.0.0/16` | VPC address range. |
| `subnet_cidrs` | `10.0.1.0/24`, `10.0.2.0/24` | Address ranges for the two public subnets. |
| `instance_type` | `t3.large` | EC2 instance type used by the managed node group. |
| `node_min_size` | `1` | Minimum number of worker nodes. |
| `node_max_size` | `2` | Maximum number of worker nodes. |
| `node_desired_size` | `1` | Desired number of worker nodes. |

The S3 backend is configured in `backend.tf`: bucket `gitops-tf`, key `vprofile/eks/terraform.tfstate`, Region `us-east-1`. Terraform backend settings are initialized separately from normal input variables.

## Argo CD ingress manifest

`argocd-ingress.yaml` defines an internet-facing ALB Ingress for Argo CD. Terraform does not apply this Kubernetes manifest. Apply it after installing the AWS Load Balancer Controller and Argo CD, and ensure the ACM certificate ARN and hostname in the manifest match your environment:

```bash
kubectl apply -f argocd-ingress.yaml
kubectl get ingress argocd-ingress -n argocd
```

The ALB is created by the controller in response to the Ingress, not directly by Terraform.

## Teardown

Delete Kubernetes Ingresses and Services that provision load balancers before destroying the cluster. For the Argo CD ingress in this repository:

```bash
kubectl delete ingress argocd-ingress -n argocd
```

Then review and destroy the Terraform-managed infrastructure:

```bash
terraform plan -destroy
terraform destroy
```

This removes the EKS control plane, node group, VPC, subnets, IAM roles, and EBS CSI add-on managed by this Terraform configuration. It does not delete the S3 backend bucket or resources created outside Terraform, such as the Load Balancer Controller IAM policy/service account, Helm releases, manually created storage, or DNS records. Review AWS for remaining billable resources after teardown.

## Repository hygiene

`.gitignore` excludes Terraform state, local plans, variable files, credentials, and IDE artifacts. Keep `.terraform.lock.hcl` under version control so provider selections remain consistent.
