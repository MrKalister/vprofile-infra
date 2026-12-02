#!/usr/bin/env bash
# Parse the whole teardown before running it. Edits during prompts can shift Bash's reads.
{
set -euo pipefail
export AWS_PAGER='' AWS_CLI_AUTO_PROMPT=off

readonly controller=aws-load-balancer-controller
readonly cert_manager_releases=https://github.com/cert-manager/cert-manager/releases
readonly app_type=applications.argoproj.io
readonly app_name=vprofile

usage() {
  cat <<'EOF'
Usage: bash helpers/teardown-argocd-vprofile.sh [options]

Delete the vProfile ingress first and the Argo CD ingress second, verify
AWS load balancer cleanup, remove the controller IAM service account, then
offer a Terraform destroy. Uses the active AWS credentials.

The helper reuses ARGOCD_SETUP_ settings from vprofile-helpers.conf.
Command-line options override the file for the current run.

Options:
  --region REGION          ARGOCD_SETUP_REGION
  --cluster NAME           ARGOCD_SETUP_CLUSTER
  --git-repo URL           ARGOCD_SETUP_GIT_REPO
  --iam-policy NAME        ARGOCD_SETUP_IAM_POLICY (full teardown)
  --cert-manager VERSION   ARGOCD_SETUP_CERT_MANAGER_VERSION (full teardown)
  --wait-seconds SECONDS   ARGOCD_TEARDOWN_WAIT_SECONDS (default 600)
  --terraform-dir DIR      ARGOCD_TEARDOWN_TERRAFORM_DIR (default repository root)
  --full-destroy           Also remove the app, Helm releases, and setup add-ons
  --destroy-cluster        Alias for the default teardown
  --help, -h               Show this help

Requires AWS CLI, kubectl, eksctl, jq, and Terraform. Full teardown also
requires Helm and typed approval before deleting the app and its data.
Both modes verify Terraform state and require confirmation before destroy.

Remove manually created CNAMEs at your DNS provider before deleting the ingresses.
The helper uses a temporary kubeconfig. Local manifests, ACM certificates,
the state bucket, and retained storage are left for separate review.

Examples:
  # Delete both ingresses and the IAM service account, then review Terraform destroy.
  bash helpers/teardown-argocd-vprofile.sh

  # Remove the remaining Argo CD setup resources before Terraform destroy.
  bash helpers/teardown-argocd-vprofile.sh --full-destroy
EOF
}

die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

approve() {
  local answer
  printf '\n%s [y/N] ' "$1" >/dev/tty
  read -r answer </dev/tty || die 'Interactive confirmation requires a terminal.'
  [[ $answer == [yY] || $answer == [yY][eE][sS] ]]
}

confirm() {
  approve "$1" || die 'Stopped at your request. Rerun after reviewing this stage.'
}

# Skip absent CRDs on reruns, while propagating Kubernetes API errors.
get_custom() {
  local resource=$1
  local crd
  shift
  crd=$(kubectl get crd "$resource" --ignore-not-found -o name) || return
  if [[ -n $crd ]]; then
    kubectl get "$resource" "$@"
  fi
}

check_kubernetes_networking() {
  local remaining
  remaining=$(kubectl get ingress,service --all-namespaces -o json | jq -r '
    .items[]
    | select(.kind == "Ingress" or .spec.type == "LoadBalancer")
    | "\(.kind) \(.metadata.namespace)/\(.metadata.name)"
  ')
  local bindings gateways
  bindings=$(get_custom targetgroupbindings.elbv2.k8s.aws --all-namespaces -o name)
  gateways=$(get_custom gateways.gateway.networking.k8s.io --all-namespaces -o name)
  if [[ -n $remaining || -n $bindings || -n $gateways ]]; then
    printf 'Remaining Kubernetes networking resources:\n%s\n%s\n%s\n' \
      "$remaining" "$bindings" "$gateways" >&2
    die 'Clean up these resources while their controllers are still running.'
  fi
}

list_aws_networking() {
  aws elbv2 describe-load-balancers --region "$aws_region" \
    --query "LoadBalancers[?VpcId=='$vpc_id'].LoadBalancerArn" --output text || return
  aws elbv2 describe-target-groups --region "$aws_region" \
    --query "TargetGroups[?VpcId=='$vpc_id'].TargetGroupArn" --output text || return
  aws elb describe-load-balancers --region "$aws_region" \
    --query "LoadBalancerDescriptions[?VPCId=='$vpc_id'].LoadBalancerName" \
    --output text || return
  aws ec2 describe-security-groups --region "$aws_region" \
    --filters "Name=vpc-id,Values=$vpc_id" \
    "Name=tag:elbv2.k8s.aws/cluster,Values=$cluster_name" \
    --query 'SecurityGroups[].GroupId' --output text
}

wait_for_aws_networking() {
  local deadline=$((SECONDS + wait_seconds))
  local remaining seconds_left
  printf 'Waiting for load balancers, target groups, and controller security groups.\n'
  while true; do
    remaining=$(list_aws_networking)
    if [[ -z $remaining ]]; then
      return
    fi
    seconds_left=$((deadline - SECONDS))
    if (( seconds_left <= 0 )); then
      printf 'Resources still present in VPC %s:\n%s\n' "$vpc_id" "$remaining" >&2
      die 'AWS networking cleanup is incomplete. Check the controller and rerun.'
    fi
    sleep "$((seconds_left < 10 ? seconds_left : 10))"
  done
}

read_eks_cluster() {
  aws eks describe-cluster --name "$cluster_name" --region "$aws_region" \
    --query cluster --output json
}

check_terraform_target() {
  # Read stored state without refreshing it. A recreated cluster can reuse the ARN.
  if ! terraform -chdir="$terraform_dir" show -json | jq -e \
    --arg arn "$cluster_arn" --arg endpoint "$cluster_endpoint" --arg vpc "$vpc_id" '
      (.values.root_module.resources // []) as $resources
      | any($resources[];
          .address == "aws_eks_cluster.main"
          and .values.arn == $arn
          and .values.endpoint == $endpoint
          and .values.vpc_config[0].vpc_id == $vpc)
      and any($resources[]; .address == "aws_vpc.main" and .values.id == $vpc)
    ' >/dev/null; then
    die 'Terraform state does not match the live cluster ARN, endpoint, and VPC.'
  fi
}

require_clear_networking() {
  local remaining
  check_kubernetes_networking
  remaining=$(list_aws_networking)
  [[ -z $remaining ]] || die "AWS networking dependencies still exist: $remaining"
}

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
  usage
  exit 0
fi

# Reuse the deployment values from setup. Only timeout and directory are
# specific to teardown.
helper_dir="$(dirname -- "${BASH_SOURCE[0]}")"
config_file="$helper_dir/vprofile-helpers.conf"
aws_region=''
cluster_name=''
git_repo=''
github_account=''
iam_policy_name=''
cert_manager_version=''
wait_seconds=600
terraform_dir=''
full_destroy=false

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
      ARGOCD_SETUP_GIT_REPO) git_repo=$value ;;
      ARGOCD_SETUP_GITHUB_ACCOUNT) github_account=$value ;;
      ARGOCD_SETUP_IAM_POLICY) iam_policy_name=$value ;;
      ARGOCD_SETUP_CERT_MANAGER_VERSION) cert_manager_version=$value ;;
      ARGOCD_TEARDOWN_WAIT_SECONDS) wait_seconds=${value:-600} ;;
      ARGOCD_TEARDOWN_TERRAFORM_DIR) terraform_dir=$value ;;
      ARGOCD_TEARDOWN_*) die "$config_file:$line_number: Unknown teardown setting: $key" ;;
    esac
  done < "$config_file"
fi

# Apply CLI overrides before checking the target.
while (( $# )); do
  case $1 in
    --help|-h)
      usage
      exit 0
      ;;
    --full-destroy)
      full_destroy=true
      shift
      continue
      ;;
    --destroy-cluster)
      shift
      continue
      ;;
  esac

  option=$1
  [[ $# -ge 2 && -n $2 && $2 != -* ]] || die "Expected a value for $option. See --help."
  case $option in
    --region) aws_region=$2 ;;
    --cluster) cluster_name=$2 ;;
    --iam-policy) iam_policy_name=$2 ;;
    --git-repo) git_repo=$2 ;;
    --cert-manager) cert_manager_version=$2 ;;
    --wait-seconds) wait_seconds=$2 ;;
    --terraform-dir) terraform_dir=$2 ;;
    *) die "Unknown option: $option. See --help." ;;
  esac
  shift 2
done

if [[ -z $git_repo && -n $github_account ]]; then
  git_repo="git@github.com:$github_account/vprofile-helm.git"
fi

missing=()
[[ -n $aws_region ]] || missing+=(ARGOCD_SETUP_REGION)
[[ -n $cluster_name ]] || missing+=(ARGOCD_SETUP_CLUSTER)
[[ -n $git_repo ]] || missing+=(ARGOCD_SETUP_GIT_REPO)
if [[ $full_destroy == true ]]; then
  [[ -n $iam_policy_name ]] || missing+=(ARGOCD_SETUP_IAM_POLICY)
  [[ -n $cert_manager_version ]] || missing+=(ARGOCD_SETUP_CERT_MANAGER_VERSION)
fi
if (( ${#missing[@]} )); then
  die "Missing settings: ${missing[*]}. Set them in $config_file or use --help for flags."
fi
if [[ -z $terraform_dir ]]; then
  terraform_dir="$(cd -- "$helper_dir/.." && pwd)"
fi
[[ $wait_seconds =~ ^[1-9][0-9]{0,4}$ ]] || die 'Use a positive timeout in seconds.'
[[ $cluster_name =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]] || die 'Invalid EKS cluster name.'
timeout="${wait_seconds}s"
for tool in aws kubectl eksctl jq terraform; do
  command -v "$tool" >/dev/null || die "Required command not found: $tool"
done
if [[ $full_destroy == true ]]; then
  command -v helm >/dev/null || die 'Helm is required with --full-destroy.'
fi

printf '\nStage 1. Verify the AWS and Kubernetes target\n'
cluster=$(read_eks_cluster)
cluster_arn=$(jq -er '.arn' <<< "$cluster")
cluster_endpoint=$(jq -er '.endpoint' <<< "$cluster")
vpc_id=$(jq -er '.resourcesVpcConfig.vpcId' <<< "$cluster")
[[ $vpc_id =~ ^vpc-[0-9a-f]+$ ]] || die 'Could not identify the EKS VPC.'
partition=$(cut -d : -f 2 <<< "$cluster_arn")
account_id=$(cut -d : -f 5 <<< "$cluster_arn")
printf 'Target: %s\nVPC: %s\n' "$cluster_arn" "$vpc_id"

kubeconfig=$(mktemp)
trap 'rm -f -- "$kubeconfig"' EXIT
export KUBECONFIG="$kubeconfig" AWS_REGION="$aws_region"
aws eks update-kubeconfig --name "$cluster_name" --region "$aws_region" \
  --kubeconfig "$KUBECONFIG" >/dev/null
kube_context=$(kubectl config current-context)
kube_endpoint=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
[[ $kube_endpoint == "$cluster_endpoint" ]] || die 'Kubeconfig points to a different API.'
kubectl get namespaces -o name >/dev/null

if [[ $full_destroy == true ]]; then
  # Helm connection environment variables can override the kubeconfig.
  for override in "${!HELM_KUBE@}"; do
    unset "$override"
  done
  helm_cmd=(helm --kubeconfig "$kubeconfig" --kube-context "$kube_context")
fi
terraform -chdir="$terraform_dir" init -input=false -lockfile=readonly
printf 'Terraform workspace: '
terraform -chdir="$terraform_dir" workspace show
check_terraform_target

# Stage 2. Stop Argo CD from recreating the vProfile ingress after deletion.
printf '\nStage 2. Remove the vProfile ingress\n'
app_sets=$(get_custom applicationsets.argoproj.io --all-namespaces -o name)
if [[ -n $app_sets ]]; then
  printf 'Existing Argo CD ApplicationSets:\n%s\n' "$app_sets" >&2
  die 'Review ApplicationSets that may recreate workloads before running teardown.'
fi
app=$(get_custom "$app_type" "$app_name" -n argocd --ignore-not-found -o json)
if [[ -n $app ]]; then
  jq -e --arg repo "$git_repo" '
    .spec.project == "vprofile"
    and .spec.destination.namespace == "vprofile"
    and .spec.destination.server == "https://kubernetes.default.svc"
    and .spec.source.repoURL == $repo
    and .spec.source.path == "helm/vprofile"
    and (.spec.source.chart // "") == ""
    and ((.spec.sources // []) | length == 0)
  ' <<< "$app" >/dev/null || die 'The vProfile app source or destination changed.'
  if [[ $full_destroy == true ]] && ! jq -e '
    (.metadata.finalizers // []) | index("resources-finalizer.argocd.argoproj.io") != null
  ' <<< "$app" >/dev/null; then
    die 'The vProfile app is missing its cascade finalizer.'
  fi
  if jq -e '.operation != null or .status.operationState.phase == "Running"' \
    <<< "$app" >/dev/null; then
    die 'Wait for the vProfile application sync to finish and rerun.'
  fi
fi

vprofile_ingresses=$(kubectl get ingress -n vprofile -o json)
vprofile_ingress=$(jq -r '.items[].metadata.name' <<< "$vprofile_ingresses")
[[ $vprofile_ingress != *$'\n'* ]] || die 'Multiple vProfile ingresses found.'
if [[ -n $app ]] && jq -e '
  .spec.syncPolicy.automated != null and .spec.syncPolicy.automated.enabled != false
' <<< "$app" >/dev/null; then
  confirm "Pause automated sync for $app_name so the ingress stays deleted?"
  kubectl patch "$app_type" "$app_name" -n argocd --type merge \
    -p '{"spec":{"syncPolicy":{"automated":null}}}'
fi
if [[ -n $vprofile_ingress ]]; then
  jq -r '
    .items[].spec.rules[]?.host | select(. != null) | "vProfile ingress host: \(.)"
  ' <<< "$vprofile_ingresses"
  confirm "Delete vProfile ingress $vprofile_ingress after removing any manual CNAME?"
  kubectl delete ingress "$vprofile_ingress" -n vprofile \
    --ignore-not-found --wait=true --timeout="$timeout"
else
  printf 'vProfile ingress is already absent.\n'
fi
remaining_vprofile_ingress=$(kubectl get ingress -n vprofile -o name)
[[ -z $remaining_vprofile_ingress ]] || die 'The vProfile ingress still exists.'

# Stage 3. Delete the Argo CD ingress while the controller can still reconcile it.
printf '\nStage 3. Remove the Argo CD ingress\n'
ingress=$(kubectl get ingress argocd-ingress -n argocd --ignore-not-found -o json)
if [[ -n $ingress ]]; then
  jq -r '.spec.rules[]?.host | "Remove the Argo CD CNAME at your DNS provider: \(.)"' \
    <<< "$ingress"
  confirm 'Have you removed the CNAME and are you ready to delete argocd-ingress?'
  kubectl delete ingress argocd-ingress -n argocd \
    --ignore-not-found --wait=true --timeout="$timeout"
else
  printf 'Argo CD ingress is already absent.\n'
fi

if [[ $full_destroy == true && -n $app ]]; then
  printf '\nFull teardown. Remove the vProfile application\n'
  # Argo CD can delete claims during the cascade, while EBS CSI is still running.
  printf 'Review claims and volumes before deleting %s.\n' "$app_name"
  kubectl get pvc --all-namespaces -o wide
  kubectl get pv -o wide
  printf 'Check the CLAIM and RECLAIM POLICY columns for the vProfile volumes.\n'
  printf 'A Delete reclaim policy can permanently delete the backing volume.\n'
  printf 'Back up any data you want to keep before continuing.\n'
  approval="delete $app_name data"
  printf 'Type "%s" to approve this cascade: ' "$approval" >/dev/tty
  read -r confirmation </dev/tty || die 'Interactive confirmation requires a terminal.'
  [[ $confirmation == "$approval" ]] || die 'Application data deletion was not approved.'

  kubectl delete "$app_type" "$app_name" -n argocd \
    --ignore-not-found --wait=true --timeout="$timeout"
fi

# Stage 4. Keep the controller's AWS access until both ingresses and AWS LBs are gone.
printf '\nStage 4. Verify AWS networking cleanup and remove the IAM service account\n'
check_kubernetes_networking
wait_for_aws_networking
controller_stack="eksctl-$cluster_name-addon-iamserviceaccount-kube-system-$controller"
stack_query="StackSummaries[?StackName=='$controller_stack'"
stack_query+=" && StackStatus!='DELETE_COMPLETE'].StackId"
stack_id=$(aws cloudformation list-stacks --region "$aws_region" \
  --query "$stack_query" --output text)
if [[ -n $stack_id ]]; then
  confirm "Remove the $controller IAM service account and its eksctl stack?"
  require_clear_networking
  # eksctl accepts --approve for config-file deletion. This deletes by name.
  eksctl delete iamserviceaccount --cluster "$cluster_name" --region "$aws_region" \
    --namespace kube-system --name "$controller" --wait --timeout "$timeout"
  aws cloudformation wait stack-delete-complete --region "$aws_region" \
    --stack-name "$stack_id"
fi
service_account=$(kubectl get serviceaccount "$controller" -n kube-system \
  --ignore-not-found -o name)
[[ -z $service_account ]] || die "Service account still exists: $service_account"
printf 'Controller IAM service account cleanup verified.\n'

# Remove the remaining setup resources only in full mode.
if [[ $full_destroy == true ]]; then
  printf '\nFull teardown. Remove the remaining setup resources\n'
  remaining_apps=$(get_custom "$app_type" --all-namespaces -o name)
  [[ -z $remaining_apps ]] || die "Review remaining Argo CD applications: $remaining_apps"
  confirm 'Remove the vProfile project, repository credential, and Helm releases?'
  project=$(get_custom appprojects.argoproj.io vprofile -n argocd \
    --ignore-not-found -o name)
  if [[ -n $project ]]; then
    kubectl delete "$project" -n argocd --ignore-not-found --timeout="$timeout"
  fi
  repo_secret=$(kubectl get secret -n argocd \
    -l argocd.argoproj.io/secret-type=repository -o json | jq -r --arg url "$git_repo" '
      .items[]
      | select(.data.url == ($url | @base64) and (.data.project // "") == "")
      | .metadata.name
    ')
  if [[ -n $repo_secret ]]; then
    [[ $repo_secret != *$'\n'* ]] || die 'More than one repository credential matched.'
    kubectl delete secret "$repo_secret" -n argocd --ignore-not-found
  fi
  "${helm_cmd[@]}" uninstall argocd -n argocd \
    --ignore-not-found --wait --timeout "$timeout"
  "${helm_cmd[@]}" uninstall "$controller" -n kube-system \
    --ignore-not-found --wait --timeout "$timeout"

  # The setup may have reused a shared policy. Delete only an unused original version.
  policy_arn="arn:$partition:iam::$account_id:policy/$iam_policy_name"
  if policy=$(aws iam get-policy --policy-arn "$policy_arn" \
    --query Policy --output json 2>&1); then
    if jq -e '
      .AttachmentCount == 0 and .PermissionsBoundaryUsageCount == 0
      and .DefaultVersionId == "v1"
    ' <<< "$policy" >/dev/null; then
      versions=$(aws iam list-policy-versions --policy-arn "$policy_arn" \
        --query 'Versions[].VersionId' --output text)
      if [[ $versions == v1 ]]; then
        printf 'Unused controller policy: %s\n' "$policy_arn"
        if approve 'Delete this policy if it was created by the setup helper?'; then
          aws iam delete-policy --policy-arn "$policy_arn"
        fi
      fi
    else
      printf 'Keeping the shared or modified controller IAM policy %s.\n' "$policy_arn"
    fi
  elif [[ $policy != *NoSuchEntity* ]]; then
    die "$policy"
  fi

  # Removing cert-manager CRDs cascades to custom resources across the cluster.
  cert_resources=(
    certificates.cert-manager.io
    certificaterequests.cert-manager.io
    issuers.cert-manager.io
    clusterissuers.cert-manager.io
    orders.acme.cert-manager.io
    challenges.acme.cert-manager.io
  )
  cert_installed=$(kubectl get namespace cert-manager --ignore-not-found -o name)
  cert_objects=
  for resource in "${cert_resources[@]}"; do
    crd=$(kubectl get crd "$resource" --ignore-not-found -o name)
    if [[ -n $crd ]]; then
      cert_installed=$crd
      objects=$(kubectl get "$resource" --all-namespaces -o name)
      cert_objects+=$objects
    fi
  done
  if [[ -n $cert_installed ]]; then
    [[ -z $cert_objects ]] || die "Review remaining cert-manager resources: $cert_objects"
    confirm "Remove cert-manager $cert_manager_version and its CRDs?"
    kubectl delete --ignore-not-found --wait=true --timeout="$timeout" \
      -f "$cert_manager_releases/download/$cert_manager_version/cert-manager.yaml"
  fi
fi

# Stage 5. Let Terraform destroy its own resources after a final dependency check.
printf '\nStage 5. Review remaining resources and offer Terraform destroy\n'
kubectl get pvc --all-namespaces
kubectl get pv
pending_volumes=$(kubectl get pv -o json | jq -r '
  .items[]
  | select(.metadata.deletionTimestamp
      and .spec.persistentVolumeReclaimPolicy == "Delete")
  | .metadata.name
')
[[ -z $pending_volumes ]] || die "Wait for persistent volume cleanup: $pending_volumes"
printf '\nReview any remaining storage above. Terraform destroys the entire workspace.\n'
printf 'Type the cluster name (%s) to proceed to the Terraform destroy plan: ' \
  "$cluster_name" >/dev/tty
read -r confirmation </dev/tty || die 'Interactive confirmation requires a terminal.'
[[ $confirmation == "$cluster_name" ]] || die 'Cluster name did not match.'
require_clear_networking
latest_cluster=$(read_eks_cluster)
jq -e --arg arn "$cluster_arn" --arg endpoint "$cluster_endpoint" --arg vpc "$vpc_id" '
  .arn == $arn and .endpoint == $endpoint and .resourcesVpcConfig.vpcId == $vpc
' <<< "$latest_cluster" >/dev/null || die 'The live EKS cluster changed during cleanup.'
check_terraform_target
printf 'Pre-destroy checks passed. Review the Terraform plan before confirming.\n'
terraform -chdir="$terraform_dir" destroy -input=true -auto-approve=false \
  -var="cluster_name=$cluster_name" -var="region=$aws_region" </dev/tty
exit
}
