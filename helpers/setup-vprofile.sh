#!/usr/bin/env bash
set -euo pipefail
export AWS_PAGER='' AWS_CLI_AUTO_PROMPT=off

aws_region=''
cluster_name=''
nodegroup_name=''
iam_policy_name=''
argocd_chart_version=''
cert_manager_version=''
certificate_arn=''
argocd_domain=''
manifest_repo_dir=''
git_repo=''
ssh_key_path=''
secrets_file=''
argocd_server=''
alb_wait_seconds=600
auto_approve=false

readonly controller_raw_url=https://raw.githubusercontent.com/kubernetes-sigs
readonly controller_policy_path=aws-load-balancer-controller/main/docs/install/iam_policy.json
readonly cert_manager_releases_url=https://github.com/cert-manager/cert-manager/releases/download
readonly ecr_policy_arn=arn:aws:iam::aws:policy/AmazonEC2ContainerRegistryFullAccess

die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

need() {
  command -v "$1" >/dev/null 2>&1 || die "Required command not found: $1"
}

show_command() {
  printf '\n%s\n' "$1" >&2
  printf '  $' >&2
  shift
  printf ' %q' "$@" >&2
  printf '\n' >&2
}

run_local() {
  local description=$1
  shift
  show_command "$description" "$@"
  "$@"
}

run_change() {
  local description=$1
  local answer
  shift
  show_command "$description" "$@"
  if [[ $auto_approve == true ]]; then
    printf 'Approved by --yes.\n' >&2
  else
    [[ -r /dev/tty ]] || die 'Interactive confirmation requires a terminal.'
    read -r -p 'Run this command? [y/N] ' answer </dev/tty
    [[ $answer == [yY] || $answer == [yY][eE][sS] ]] || die 'Command was not approved.'
  fi
  "$@"
}

setup_vprofile_secret() (
  # Keep credential parsing and the Secret payload out of shell traces.
  set +x
  local secrets_file=$1
  local line key namespace
  local line_number=0
  local -a required_keys=(DB_USERNAME DB_PASSWORD RABBITMQ_USERNAME RABBITMQ_PASSWORD)
  local -A seen_keys=()

  [[ -f $secrets_file ]] || die "Secrets file not found or not a regular file: $secrets_file"
  [[ -r $secrets_file ]] || die "Secrets file is not readable: $secrets_file"
  while IFS= read -r line || [[ -n $line ]]; do
    line_number=$((line_number + 1))
    line=${line%$'\r'}
    [[ $line =~ ^[[:blank:]]*(#|$) ]] && continue
    [[ $line =~ ^[[:blank:]]*([a-zA-Z_][a-zA-Z0-9_]*)= ]] || \
      die "$secrets_file:$line_number: Expected KEY=value."
    key=${BASH_REMATCH[1]}
    [[ -z ${seen_keys[$key]:-} ]] || die "$secrets_file:$line_number: Duplicate key $key."
    if [[ ${line#*=} == *[![:space:]]* ]]; then
      seen_keys[$key]=present
    else
      seen_keys[$key]=empty
    fi
  done < "$secrets_file" || die "Could not read secrets file: $secrets_file"

  for key in "${required_keys[@]}"; do
    [[ ${seen_keys[$key]:-} == present ]] || die "$secrets_file: Missing or empty value for $key."
  done

  namespace=$(run_local 'Check API access and look up the vprofile namespace.' \
    kubectl get namespace vprofile --ignore-not-found --request-timeout=30s -o name) || \
    die 'Could not check the vprofile namespace. Check Kubernetes API access.'
  if [[ -z $namespace ]]; then
    run_local 'Create the vprofile namespace.' kubectl create namespace vprofile || \
      die 'Could not create the vprofile namespace.'
  fi

  # kubectl errors can include the submitted Secret, so report failures without the payload.
  if ! kubectl create secret generic vprofile-secrets --namespace vprofile \
    --from-env-file="$secrets_file" --dry-run=client -o yaml 2>/dev/null \
    | kubectl apply --server-side --field-manager=vprofile-setup --force-conflicts \
    -f - -o name 2>/dev/null; then
    die 'Could not create or update Secret vprofile-secrets in namespace vprofile. Check the file format and Kubernetes access.'
  fi
)

read_initial_admin_password() {
  kubectl -n argocd get secret argocd-initial-admin-secret --ignore-not-found \
    -o jsonpath='{.data.password}'
}

reset_admin_password() {
  local admin_enabled
  admin_enabled=$(kubectl -n argocd get configmap argocd-cm \
    -o jsonpath='{.data.admin\.enabled}')
  [[ $admin_enabled != false ]] || die 'The Argo CD admin account is disabled.'
  run_local 'Clear the stored admin password hash and modification time.' \
    kubectl -n argocd patch secret argocd-secret --type merge \
    -p '{"data":{"admin.password":null,"admin.passwordMtime":null}}'
  run_local 'Restart Argo CD so it generates a new admin password.' \
    kubectl -n argocd rollout restart deployment/argocd-server
  run_local 'Wait for the Argo CD server after resetting the password.' \
    kubectl -n argocd rollout status deployment/argocd-server --timeout=180s
}

usage() {
  cat <<'EOF'
Usage: bash helpers/setup-vprofile.sh [options]

Create the target EKS cluster with Terraform if it is missing, then install
the load balancer controller and Argo CD, expose Argo CD through an ALB, and
configure the vProfile Argo CD project/application.

Provide DB_USERNAME, DB_PASSWORD, RABBITMQ_USERNAME, and RABBITMQ_PASSWORD as
KEY=value lines in the configured secrets file. Setup loads all entries into
the vprofile-secrets Secret in the vprofile namespace before installing Argo CD.

Cluster creation requires Terraform, jq, and access to the repository's S3
state backend. The helper uses the selected Terraform workspace.

Set the ARGOCD_SETUP_ values in vprofile-helpers.conf beside this script.
Command-line options override their corresponding settings.

Required settings:
  --region REGION          ARGOCD_SETUP_REGION
  --cluster NAME           ARGOCD_SETUP_CLUSTER
  --iam-policy NAME        ARGOCD_SETUP_IAM_POLICY
  --argocd-chart VERSION   ARGOCD_SETUP_CHART_VERSION
  --cert-manager VERSION   ARGOCD_SETUP_CERT_MANAGER_VERSION
  --certificate-arn ARN    ARGOCD_SETUP_CERTIFICATE_ARN
  --domain HOST            ARGOCD_SETUP_DOMAIN
  --manifest-repo DIR      ARGOCD_SETUP_MANIFEST_REPO
  --ssh-key PATH           ARGOCD_SETUP_SSH_KEY
  --secrets-file PATH      ARGOCD_SETUP_SECRETS_FILE
  --git-repo URL           ARGOCD_SETUP_GIT_REPO

Optional settings and flags:
  --nodegroup NAME         ARGOCD_SETUP_NODEGROUP for an existing cluster
                           (Terraform-created node group: <cluster-name>-nodes)
  --argocd-server HOST     ARGOCD_SETUP_SERVER, CLI login host (defaults to --domain)
  --alb-wait-seconds N     ARGOCD_SETUP_ALB_WAIT_SECONDS (default 600)
  --yes, -y                Approve setup changes automatically
  --help, -h               Show this help

Run from the directory where you want argocd-ingress.yaml written.

The helper applies the ingress and writes and applies the project and app
manifests in the manifest repository. DNS setup and Argo CD login still require
an interactive terminal with --yes.
Rerunning setup resets the admin password and restarts the existing Argo CD
server before login. First-time setup uses the password Argo CD generates.

With the config filled in:
  bash helpers/setup-vprofile.sh
EOF
}

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
  usage
  exit 0
fi

# Read only Argo CD setup settings from the shared config.
config_file="$(dirname -- "${BASH_SOURCE[0]}")/vprofile-helpers.conf"
if [[ -e $config_file ]]; then
  line_number=0
  while IFS= read -r line || [[ -n $line ]]; do
    line_number=$((line_number + 1))
    line=${line%$'\r'}
    [[ $line =~ ^[[:blank:]]*(#|$) ]] && continue
    [[ $line == *=* ]] || die "$config_file:$line_number: Expected KEY=value."
    key=${line%%=*}
    value=${line#*=}
    case $key in
      ARGOCD_SETUP_REGION) aws_region=$value ;;
      ARGOCD_SETUP_CLUSTER) cluster_name=$value ;;
      ARGOCD_SETUP_NODEGROUP) nodegroup_name=$value ;;
      ARGOCD_SETUP_IAM_POLICY) iam_policy_name=$value ;;
      ARGOCD_SETUP_CHART_VERSION) argocd_chart_version=$value ;;
      ARGOCD_SETUP_CERT_MANAGER_VERSION) cert_manager_version=$value ;;
      ARGOCD_SETUP_CERTIFICATE_ARN) certificate_arn=$value ;;
      ARGOCD_SETUP_DOMAIN) argocd_domain=$value ;;
      ARGOCD_SETUP_MANIFEST_REPO) manifest_repo_dir=$value ;;
      ARGOCD_SETUP_GIT_REPO) git_repo=$value ;;
      ARGOCD_SETUP_SSH_KEY) ssh_key_path=$value ;;
      ARGOCD_SETUP_SECRETS_FILE) secrets_file=$value ;;
      ARGOCD_SETUP_SERVER) argocd_server=$value ;;
      ARGOCD_SETUP_ALB_WAIT_SECONDS) alb_wait_seconds=${value:-600} ;;
      ARGOCD_SETUP_*) die "$config_file:$line_number: Unknown Argo CD setting: $key" ;;
      *) continue ;;
    esac
  done < "$config_file"
fi

# Stage 1. Apply command-line overrides before running any setup commands.
while (( $# )); do
  case $1 in
    --help|-h)
      usage
      exit 0
      ;;
    --yes|-y)
      auto_approve=true
      shift
      continue
      ;;
  esac

  option=$1
  [[ $# -ge 2 && -n $2 && $2 != -* ]] || die "Expected a value for $option. See --help."
  case $option in
    --certificate-arn) certificate_arn=$2 ;;
    --domain) argocd_domain=$2 ;;
    --manifest-repo) manifest_repo_dir=$2 ;;
    --region) aws_region=$2 ;;
    --cluster) cluster_name=$2 ;;
    --nodegroup) nodegroup_name=$2 ;;
    --iam-policy) iam_policy_name=$2 ;;
    --argocd-chart) argocd_chart_version=$2 ;;
    --cert-manager) cert_manager_version=$2 ;;
    --git-repo) git_repo=$2 ;;
    --ssh-key) ssh_key_path=$2 ;;
    --secrets-file) secrets_file=$2 ;;
    --argocd-server) argocd_server=$2 ;;
    --alb-wait-seconds) alb_wait_seconds=$2 ;;
    *) die "Unknown option: $option. See --help." ;;
  esac
  shift 2
done
# Report missing settings before contacting AWS or Kubernetes.
missing=()
[[ -n $aws_region ]] || missing+=(ARGOCD_SETUP_REGION)
[[ -n $cluster_name ]] || missing+=(ARGOCD_SETUP_CLUSTER)
[[ -n $iam_policy_name ]] || missing+=(ARGOCD_SETUP_IAM_POLICY)
[[ -n $argocd_chart_version ]] || missing+=(ARGOCD_SETUP_CHART_VERSION)
[[ -n $cert_manager_version ]] || missing+=(ARGOCD_SETUP_CERT_MANAGER_VERSION)
[[ -n $certificate_arn ]] || missing+=(ARGOCD_SETUP_CERTIFICATE_ARN)
[[ -n $argocd_domain ]] || missing+=(ARGOCD_SETUP_DOMAIN)
[[ -n $manifest_repo_dir ]] || missing+=(ARGOCD_SETUP_MANIFEST_REPO)
[[ -n $ssh_key_path ]] || missing+=(ARGOCD_SETUP_SSH_KEY)
[[ -n $secrets_file ]] || missing+=(ARGOCD_SETUP_SECRETS_FILE)
[[ -n $git_repo ]] || missing+=(ARGOCD_SETUP_GIT_REPO)
if (( ${#missing[@]} )); then
  die "Missing settings: ${missing[*]}. Set them in $config_file or use --help for flags."
fi

default_nodegroup_name="${cluster_name}-nodes"
nodegroup_name=${nodegroup_name:-$default_nodegroup_name}
argocd_server=${argocd_server:-$argocd_domain}
if [[ $ssh_key_path == '~/'* ]]; then
  ssh_key_path="$HOME/${ssh_key_path:2}"
fi
if [[ $secrets_file == '~/'* ]]; then
  secrets_file="$HOME/${secrets_file:2}"
fi
[[ -d $manifest_repo_dir ]] || die "Manifest repository not found: $manifest_repo_dir"
[[ -f $ssh_key_path ]] || die "SSH key not found: $ssh_key_path"
[[ $alb_wait_seconds =~ ^[1-9][0-9]{0,4}$ ]] || die 'Use a positive ALB timeout in seconds.'

for cmd in aws eksctl kubectl helm curl argocd; do
  need "$cmd"
done
export AWS_REGION="$aws_region"

echo 'Checking AWS identity and EKS cluster...'
run_local 'Read the current AWS identity.' aws sts get-caller-identity >/dev/null

temp_dir=$(mktemp -d)
kubeconfig="$temp_dir/kubeconfig"
tmp_policy="$temp_dir/controller-policy.json"
describe_error="$temp_dir/describe-cluster.err"
tf_plan="$temp_dir/eks.tfplan"
trap 'rm -f -- "$kubeconfig" "$tmp_policy" "$describe_error" "$tf_plan"; rmdir -- "$temp_dir"' EXIT

describe_cluster=(aws eks describe-cluster --name "$cluster_name" --region "$aws_region"
  --query 'cluster.endpoint' --output text)
show_command 'Read the target EKS cluster endpoint.' "${describe_cluster[@]}"
if cluster_endpoint=$(AWS_CLI_ERROR_FORMAT=legacy "${describe_cluster[@]}" 2>"$describe_error"); then
  cat "$describe_error" >&2
  printf 'Using existing EKS cluster %s in %s.\n' "$cluster_name" "$aws_region"
elif grep -Eq \
  '^(aws: \[ERROR\]:[[:blank:]]+)?An error occurred \(ResourceNotFoundException\) when calling the DescribeCluster operation:' \
  "$describe_error"; then
  need terraform
  need jq
  nodegroup_name=$default_nodegroup_name
  terraform_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
  terraform_cmd=(terraform -chdir="$terraform_dir")
  run_local 'Initialize Terraform for EKS provisioning.' \
    "${terraform_cmd[@]}" init -input=false -lockfile=readonly
  run_local "Plan creation of EKS cluster $cluster_name with node group $nodegroup_name." \
    "${terraform_cmd[@]}" plan -input=false -out="$tf_plan" \
    -var="cluster_name=$cluster_name" -var="region=$aws_region"
  # A different cluster in the selected workspace could result in a replacement.
  if ! "${terraform_cmd[@]}" show -json "$tf_plan" | jq -e \
    'all(.resource_changes[]?; (.change.actions | index("delete")) == null)' >/dev/null; then
    die 'Could not verify a Terraform plan without resource deletions. Check the workspace and plan.'
  fi
  run_change 'Apply the Terraform plan to provision EKS.' \
    "${terraform_cmd[@]}" apply -input=false "$tf_plan"
  cluster_endpoint=$(run_local 'Read the provisioned EKS cluster endpoint.' "${describe_cluster[@]}")
else
  cat "$describe_error" >&2
  die 'Could not determine whether the EKS cluster exists.'
fi
[[ $cluster_endpoint == https://* ]] || die 'The EKS cluster did not return an API endpoint.'
run_local 'Wait for the target EKS cluster to become active.' \
  aws eks wait cluster-active --name "$cluster_name" --region "$aws_region"

# Bind Helm and kubectl to the verified EKS endpoint using a temporary kubeconfig.
export KUBECONFIG="$kubeconfig"
run_local 'Create a temporary kubeconfig for the target cluster.' \
  aws eks update-kubeconfig --name "$cluster_name" --region "$aws_region" \
  --kubeconfig "$kubeconfig"
kube_context=$(kubectl config current-context)
kube_endpoint=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
[[ $kube_endpoint == "$cluster_endpoint" ]] || die 'Kubeconfig points to a different API.'

# Prepare the application Secret before Argo CD can sync workloads.
run_change 'Create or update the vProfile application Secret.' \
  setup_vprofile_secret "$secrets_file"

# Helm connection environment variables can override the kubeconfig.
for override in "${!HELM_KUBE@}"; do
  unset "$override"
done
helm_cmd=(helm --kubeconfig "$kubeconfig" --kube-context "$kube_context")

# Configure the controller IAM service account.
run_local 'Download the controller IAM policy document.' \
  curl -fsSL \
  "$controller_raw_url/$controller_policy_path" \
  -o "$tmp_policy"
account_id=$(run_local 'Read the AWS account ID.' \
  aws sts get-caller-identity --query Account --output text)
policy_arn="arn:aws:iam::$account_id:policy/$iam_policy_name"
if run_local 'Check whether the controller IAM policy exists.' \
  aws iam get-policy --policy-arn "$policy_arn" --query Policy.Arn --output text; then
  :
else
  run_change 'Create the controller IAM policy.' \
    aws iam create-policy --policy-name "$iam_policy_name" \
    --policy-document "file://$tmp_policy" \
    --tags "Key=vprofile-setup-cluster,Value=arn:aws:eks:$aws_region:$account_id:cluster/$cluster_name" \
    >/dev/null
fi

if run_local 'Check for the controller IAM service account.' \
  eksctl get iamserviceaccount \
  --cluster "$cluster_name" \
  --namespace kube-system \
  --name aws-load-balancer-controller \
  --region "$aws_region" -o json 2>/dev/null \
  | grep -q 'aws-load-balancer-controller'; then
  :
else
  run_change 'Create the controller IAM service account.' \
    eksctl create iamserviceaccount \
    --cluster "$cluster_name" \
    --namespace kube-system \
    --name aws-load-balancer-controller \
    --attach-policy-arn "$policy_arn" \
    --approve \
    --region "$aws_region"
fi

# Install cert-manager, the load balancer controller, and Argo CD.
run_change 'Install or update cert-manager.' \
  kubectl apply --validate=false \
  -f "$cert_manager_releases_url/$cert_manager_version/cert-manager.yaml"
run_local 'Wait for cert-manager deployments to become available.' \
  kubectl wait --for=condition=available --timeout=180s \
  deployment/cert-manager deployment/cert-manager-cainjector \
  deployment/cert-manager-webhook -n cert-manager

run_local 'Register or refresh the AWS EKS Helm repository.' \
  helm repo add eks https://aws.github.io/eks-charts --force-update
run_local 'Register or refresh the Argo Helm repository.' \
  helm repo add argo https://argoproj.github.io/argo-helm --force-update
run_local 'Refresh the local Helm chart indexes.' helm repo update
vpc_id=$(run_local 'Read the cluster VPC ID.' \
  aws eks describe-cluster --name "$cluster_name" --region "$aws_region" \
  --query 'cluster.resourcesVpcConfig.vpcId' --output text)
run_change 'Install or upgrade the AWS Load Balancer Controller.' \
  "${helm_cmd[@]}" upgrade --install aws-load-balancer-controller \
  eks/aws-load-balancer-controller \
  -n kube-system --set "clusterName=$cluster_name" \
  --set "region=$aws_region" --set "vpcId=$vpc_id" \
  --set serviceAccount.create=false --set serviceAccount.name=aws-load-balancer-controller
run_local 'Verify that the controller deployment is ready.' \
  kubectl rollout status deployment/aws-load-balancer-controller \
  -n kube-system --timeout=180s
existing_argocd_secret=$(kubectl -n argocd get secret argocd-secret --ignore-not-found -o name)
run_change 'Install or upgrade Argo CD.' \
  "${helm_cmd[@]}" upgrade --install argocd argo/argo-cd --version "$argocd_chart_version" \
  --create-namespace -n argocd
run_local 'Wait for the Argo CD server deployment.' \
  kubectl rollout status deployment argocd-server -n argocd

# Stage 4. Set up the ingress, wait for DNS, and sign in to Argo CD.
show_command 'Generate the local Argo CD Ingress manifest.' 'write argocd-ingress.yaml'
cat > argocd-ingress.yaml <<EOF
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata:
  name: argocd-ingress
  namespace: argocd
  annotations:
    kubernetes.io/ingress.class: alb
    alb.ingress.kubernetes.io/scheme: internet-facing
    alb.ingress.kubernetes.io/target-type: ip
    alb.ingress.kubernetes.io/certificate-arn: $certificate_arn
    alb.ingress.kubernetes.io/listen-ports: '[{"HTTP":80},{"HTTPS":443}]'
    alb.ingress.kubernetes.io/ssl-redirect: '443'
    alb.ingress.kubernetes.io/backend-protocol: HTTPS
spec:
  rules:
  - host: $argocd_domain
    http:
      paths:
      - path: /
        pathType: Prefix
        backend:
          service:
            name: argocd-server
            port:
              number: 443
EOF
run_change 'Apply the Ingress so the controller provisions an ALB.' \
  kubectl apply -f argocd-ingress.yaml
echo 'Waiting for the Argo CD ingress ALB address...'
deadline=$((SECONDS + alb_wait_seconds))
ingress_address=''
while true; do
  seconds_left=$((deadline - SECONDS))
  (( seconds_left > 0 )) || break
  ingress_address=$(run_local 'Read the Argo CD Ingress hostname.' \
    kubectl get ingress argocd-ingress -n argocd --request-timeout="${seconds_left}s" \
    -o jsonpath='{.status.loadBalancer.ingress[0].hostname}') || \
    die 'Could not read the Argo CD Ingress. See the kubectl error above.'
  [[ -n $ingress_address ]] && break
  seconds_left=$((deadline - SECONDS))
  if (( seconds_left > 0 )); then
    sleep "$((seconds_left < 10 ? seconds_left : 10))"
  fi
done
if [[ -z $ingress_address ]]; then
  kubectl describe ingress argocd-ingress -n argocd --request-timeout=10s >&2 || true
  die "No ALB hostname after ${alb_wait_seconds}s. Check the Ingress events above."
fi
printf 'Create DNS CNAME: %s -> %s\n' "$argocd_domain" "$ingress_address"
read -r -p 'After confirming the CNAME resolves, press Enter to continue... '

previous_password=''
if [[ -n $existing_argocd_secret ]]; then
  previous_password=$(read_initial_admin_password)
  run_change 'Reset the existing Argo CD admin password and restart argocd-server.' \
    reset_admin_password
fi

initial_password=$(read_initial_admin_password)
[[ -n $initial_password ]] || die 'The Argo CD server did not create an initial admin password.'
[[ $initial_password != "$previous_password" ]] || \
  die 'The initial admin password did not change after reset. Check the argocd-server logs.'

# Send the password straight to the terminal so redirected setup logs omit it.
{
  printf 'Generated Argo CD admin password (enter it at the next prompt):\n'
  printf '%s' "$initial_password" | base64 -d
  printf '\n'
} >/dev/tty
unset previous_password initial_password
# Use gRPC-Web through the ALB's HTTP backend.
run_local 'Log in to the Argo CD server as admin.' \
  argocd login "$argocd_server" --username admin --grpc-web

# Stage 5. Register the application repository and configure ECR access.
run_change 'Register the vProfile Helm Git repository in Argo CD.' \
  argocd repo add "$git_repo" --ssh-private-key-path "$ssh_key_path" --grpc-web \
  || die 'Could not register Git repo; check SSH access and Argo CD login.'

run_local 'List managed node groups.' \
  aws eks list-nodegroups --cluster-name "$cluster_name" --region "$aws_region"
node_role_arn=$(run_local 'Read the node group IAM role ARN.' \
  aws eks describe-nodegroup --cluster-name "$cluster_name" \
  --nodegroup-name "$nodegroup_name" --region "$aws_region" \
  --query 'nodegroup.nodeRole' --output text)
[[ $node_role_arn == arn:*:iam::*:role/* ]] || \
  die "Could not determine node IAM role ARN: $node_role_arn"
node_role_name=${node_role_arn##*/}
run_change 'Attach ECR access policy to the EKS node role.' \
  aws iam attach-role-policy --role-name "$node_role_name" \
  --policy-arn "$ecr_policy_arn"
attached_ecr_policy=$(run_local 'Verify the ECR policy attachment.' \
  aws iam list-attached-role-policies --role-name "$node_role_name" \
  --query "AttachedPolicies[?PolicyArn=='$ecr_policy_arn'] | [0].PolicyArn" \
  --output text)
[[ $attached_ecr_policy == "$ecr_policy_arn" ]] || \
  die "ECR policy attachment was not verified on IAM role: $node_role_name"
printf 'Verified ECR policy attachment on role %s.\n' "$node_role_name"

# Stage 6. Write and apply the project and application manifests.
argocd_manifest_dir="${manifest_repo_dir%/}/argocd"
manifest_project_path="$argocd_manifest_dir/projects/vprofile-project.yaml"
manifest_app_path="$argocd_manifest_dir/apps/vprofile-app.yaml"
run_local 'Create the Argo CD manifest directories.' \
  mkdir -p "$argocd_manifest_dir/projects" "$argocd_manifest_dir/apps"
show_command 'Write the AppProject manifest.' 'write' "$manifest_project_path"
cat > "$manifest_project_path" <<EOF
apiVersion: argoproj.io/v1alpha1
kind: AppProject
metadata:
  name: vprofile
  namespace: argocd
spec:
  description: vProfile application project
  sourceRepos:
    - $git_repo
  destinations:
    - namespace: vprofile
      server: https://kubernetes.default.svc
  clusterResourceWhitelist:
    - group: ""
      kind: Namespace
  namespaceResourceWhitelist:
    - group: "*"
      kind: "*"
EOF
show_command 'Write the Application manifest.' 'write' "$manifest_app_path"
cat > "$manifest_app_path" <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: vprofile
  namespace: argocd
  finalizers:
    - resources-finalizer.argocd.argoproj.io
spec:
  project: vprofile
  source:
    repoURL: $git_repo
    targetRevision: main
    path: helm/vprofile
    helm:
      valueFiles:
        - values.yaml
  destination:
    server: https://kubernetes.default.svc
    namespace: vprofile
  syncPolicy:
    automated:
      prune: true
      selfHeal: true
    syncOptions:
      - CreateNamespace=true
      - ServerSideApply=true
EOF
run_change 'Apply the AppProject manifest to the cluster.' \
  kubectl apply -f "$manifest_project_path"
run_change 'Apply the Application manifest to the cluster.' \
  kubectl apply -f "$manifest_app_path"

printf '\n'
echo 'Setup complete. Argo CD URL:'
printf 'https://%s\n' "$argocd_domain"
echo 'For security, change the initial Argo CD admin password after signing in.'
