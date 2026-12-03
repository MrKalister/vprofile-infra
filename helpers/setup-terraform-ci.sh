#!/usr/bin/env bash
set -euo pipefail
export AWS_PAGER='' AWS_CLI_AUTO_PROMPT=off

readonly oidc_host=token.actions.githubusercontent.com
# Match the environment and OIDC session requested by terraform-apply.yml.
readonly apply_environment=eks
readonly apply_session_seconds=7200
# This service role has a fixed name in main.tf.
readonly ebs_csi_role=AmazonEKS_EBS_CSI_DriverRole

plan_role_name=''
github_repo=''
plan_oidc_subject=''
state_bucket=''
state_key=''
set_github_variables=true
apply_role_name=''
apply_oidc_subject=''
apply_policy_arn=''
apply_region=''
apply_cluster=''

die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: bash helpers/setup-terraform-ci.sh [options]

Configure both AWS roles for Terraform CI: the plan role for PRs and main, and
the deployment role for GitHub environment eks.
Uses the active AWS CLI credentials and GitHub CLI login.

Options:
  --plan-role-name NAME   TF_CI_PLAN_ROLE_NAME
  --repo OWNER/REPO       TF_CI_GITHUB_REPO in the config file
  --plan-oidc-subject SUBJECT
                          TF_CI_PLAN_OIDC_SUBJECT
  --state-bucket BUCKET   TF_CI_STATE_BUCKET for both roles
  --state-key KEY         TF_CI_STATE_KEY for both roles
  --apply-role-name NAME  TF_CI_APPLY_ROLE_NAME for the deployment role
  --apply-oidc-subject SUBJECT
                          TF_CI_APPLY_OIDC_SUBJECT for the deployment role
  --apply-policy-arn ARN  Optional TF_CI_APPLY_POLICY_ARN override
  --apply-region REGION  TF_CI_APPLY_REGION for the deployment
  --apply-cluster NAME   TF_CI_APPLY_CLUSTER_NAME for the deployment
  --no-gh                 Print both role ARNs for manual entry in GitHub
  --help, -h              Show this help

Copy vprofile-helpers.conf.example to vprofile-helpers.conf beside this
script and fill in the required settings, or supply them on the command line.
Command-line options override the file. The helper reads TF_CI_ settings.
It sets both GitHub variables unless you pass --no-gh or set
TF_CI_SET_GITHUB_VARIABLES=false in the file.

For plans, match the state location in backend.tf and use the exact pull
request subject. The helper also trusts pushes to main in the same repository
and installs TerraformPlanReadOnly.
For apply, restrict the eks environment to main in GitHub and supply its exact
OIDC subject. The helper adds the project's inline deployment policy to an
apply role without permissions. You can supply a customer-managed policy ARN
in this account or reuse the permissions of an existing deployment role.
Specify the region and cluster name in the config or on the command line.
Both values scope the built-in policy and must match the Terraform deployment.

With GitHub updates disabled, copy the printed ARNs to the repository variable
TERRAFORM_PLAN_ROLE_ARN and the eks environment variable TERRAFORM_APPLY_ROLE_ARN.
EOF
}

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
  usage
  exit 0
fi

# Read local settings as plain KEY=value lines.
helper_dir="$(dirname -- "${BASH_SOURCE[0]}")"
config_file="$helper_dir/vprofile-helpers.conf"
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
      TF_CI_PLAN_ROLE_NAME) plan_role_name=$value ;;
      TF_CI_GITHUB_REPO) github_repo=$value ;;
      TF_CI_PLAN_OIDC_SUBJECT) plan_oidc_subject=$value ;;
      TF_CI_STATE_BUCKET) state_bucket=$value ;;
      TF_CI_STATE_KEY) state_key=$value ;;
      TF_CI_SET_GITHUB_VARIABLES) set_github_variables=$value ;;
      TF_CI_APPLY_ROLE_NAME) apply_role_name=$value ;;
      TF_CI_APPLY_OIDC_SUBJECT) apply_oidc_subject=$value ;;
      TF_CI_APPLY_POLICY_ARN) apply_policy_arn=$value ;;
      TF_CI_APPLY_REGION) apply_region=$value ;;
      TF_CI_APPLY_CLUSTER_NAME) apply_cluster=$value ;;
      TF_CI_*) die "$config_file:$line_number: Unknown CI setting: $key" ;;
      *) continue ;;
    esac
  done < "$config_file"
fi

# Apply command-line overrides before making changes.
while (( $# )); do
  case $1 in
    --help|-h)
      usage
      exit 0
      ;;
    --no-gh)
      set_github_variables=false
      shift
      continue
      ;;
  esac

  option=$1
  [[ $# -ge 2 && -n $2 && $2 != -* ]] || die "Expected a value for $option. See --help."
  case $option in
    --plan-role-name) plan_role_name=$2 ;;
    --repo) github_repo=$2 ;;
    --plan-oidc-subject) plan_oidc_subject=$2 ;;
    --state-bucket) state_bucket=$2 ;;
    --state-key) state_key=$2 ;;
    --apply-role-name) apply_role_name=$2 ;;
    --apply-oidc-subject) apply_oidc_subject=$2 ;;
    --apply-policy-arn) apply_policy_arn=$2 ;;
    --apply-region) apply_region=$2 ;;
    --apply-cluster) apply_cluster=$2 ;;
    *) die "Unknown option: $option. See --help." ;;
  esac
  shift 2
done

# Report missing settings before contacting AWS or GitHub.
missing=()
[[ -n $github_repo ]] || missing+=(TF_CI_GITHUB_REPO)
[[ -n $plan_role_name ]] || missing+=(TF_CI_PLAN_ROLE_NAME)
[[ -n $plan_oidc_subject ]] || missing+=(TF_CI_PLAN_OIDC_SUBJECT)
[[ -n $state_bucket ]] || missing+=(TF_CI_STATE_BUCKET)
[[ -n $state_key ]] || missing+=(TF_CI_STATE_KEY)
[[ -n $apply_role_name ]] || missing+=(TF_CI_APPLY_ROLE_NAME)
[[ -n $apply_oidc_subject ]] || missing+=(TF_CI_APPLY_OIDC_SUBJECT)
[[ -n $apply_region ]] || missing+=(TF_CI_APPLY_REGION)
[[ -n $apply_cluster ]] || missing+=(TF_CI_APPLY_CLUSTER_NAME)
if (( ${#missing[@]} )); then
  die "Missing settings: ${missing[*]}. Set them in $config_file or use --help for flags."
fi
[[ $plan_role_name =~ ^[a-zA-Z0-9_+=,.@-]{1,64}$ ]] || die 'Invalid plan IAM role name.'
[[ $github_repo =~ ^[a-zA-Z0-9-]+/[a-zA-Z0-9_.-]+$ ]] || \
  die 'TF_CI_GITHUB_REPO must be in OWNER/REPO format.'
[[ $set_github_variables == true || $set_github_variables == false ]] || \
  die 'TF_CI_SET_GITHUB_VARIABLES must be true or false.'
# Keep characters that are safe to interpolate into JSON and literal S3 ARNs.
[[ $plan_oidc_subject =~ ^[a-zA-Z0-9_./:@%+=-]+$ ]] || die 'Invalid plan OIDC subject.'
[[ $state_bucket =~ ^[a-z0-9.-]+$ ]] || die 'Invalid S3 bucket name.'
[[ $state_key =~ ^[a-zA-Z0-9_./+=@%-]+$ ]] || die 'Invalid S3 state key.'
[[ $apply_role_name =~ ^[a-zA-Z0-9_+=,.@-]{1,64}$ ]] || die 'Invalid apply IAM role name.'
[[ ${apply_role_name,,} != "${plan_role_name,,}" ]] || die 'Use separate IAM roles for plan and apply.'
[[ $apply_oidc_subject =~ ^repo:([^/@:]+)(@[0-9]+)?/([^/@:]+)(@[0-9]+)?:environment:$apply_environment$ &&
   ${BASH_REMATCH[1]}/${BASH_REMATCH[3]} == "$github_repo" ]] ||
  die "Use the exact OIDC subject for $github_repo in environment $apply_environment."
# Reuse the repository identity, including immutable IDs when present.
plan_main_oidc_subject="${apply_oidc_subject%:environment:$apply_environment}:ref:refs/heads/main"
[[ -z $apply_policy_arn || $apply_policy_arn =~ ^arn:aws:iam::[0-9]{12}:policy/[a-zA-Z0-9_+=,.@/-]+$ ]] ||
  die 'Use a customer-managed IAM policy ARN for apply.'

[[ $apply_region =~ ^[a-z]{2}(-[a-z0-9]+)+-[0-9]+$ ]] || die 'Invalid apply AWS region.'
# The longest derived IAM role name adds the 13-character -cluster-role suffix.
[[ $apply_cluster =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,50}$ ]] ||
  die 'Use an apply EKS cluster name of at most 51 characters so its IAM role name fits.'
for ci_role_name in "$plan_role_name" "$apply_role_name"; do
  case "${ci_role_name,,}" in
    "${apply_cluster,,}-cluster-role"|"${apply_cluster,,}-node-role"|"${ebs_csi_role,,}")
      die "Use a dedicated CI role name. $ci_role_name is managed by Terraform."
      ;;
  esac
done
if [[ $set_github_variables == true ]]; then
  gh auth status --hostname github.com
fi

# Find the AWS account for the active credentials.
account_id="$(aws sts get-caller-identity --query Account --output text)"
if [[ -n $apply_policy_arn && $apply_policy_arn != "arn:aws:iam::$account_id:policy/"* ]]; then
  die 'The apply policy must belong to the active AWS account.'
fi
printf 'Configuring Terraform CI roles in AWS account %s\n' "$account_id"
oidc_provider_arn="arn:aws:iam::$account_id:oidc-provider/$oidc_host"

# Check both role configurations before changing IAM or GitHub.
inspect_role() {
  local name=$1 mode=$2
  local role_info inline_policy_info has_plan_policy inline_policy_count
  local managed_policy_count other_inline_policy_count
  local needs_apply_policy=false
  if role_info="$(aws iam get-role --role-name "$name" \
    --query 'Role.[Arn,MaxSessionDuration]' --output text 2>&1)"; then
    if [[ $mode == apply ]]; then
      inline_policy_info=$(aws iam list-role-policies --role-name "$name" \
        --query "[contains(PolicyNames, 'TerraformPlanReadOnly'), length(PolicyNames)]" --output text) || return
      read -r has_plan_policy inline_policy_count <<< "$inline_policy_info"
      [[ ${has_plan_policy,,} == false ]] || die "IAM role $name is a Terraform plan role."
      if [[ -z $apply_policy_arn && $inline_policy_count == 0 ]]; then
        managed_policy_count=$(aws iam list-attached-role-policies --role-name "$name" \
          --query 'length(AttachedPolicies)' --output json) || return
        if [[ $managed_policy_count == 0 ]]; then
          needs_apply_policy=true
        fi
      fi
    else
      managed_policy_count=$(aws iam list-attached-role-policies --role-name "$name" \
        --query 'length(AttachedPolicies)' --output json) || return
      other_inline_policy_count=$(aws iam list-role-policies --role-name "$name" \
        --query "length(PolicyNames[?@ != 'TerraformPlanReadOnly'])" --output json) || return
      if [[ $managed_policy_count != 0 || $other_inline_policy_count != 0 ]]; then
        die "IAM role $name has other policies. Use a dedicated Terraform plan role."
      fi
    fi
    printf '%s\t%s\n' "$role_info" "$needs_apply_policy"
  elif [[ $role_info != *NoSuchEntity* ]]; then
    printf '%s\n' "$role_info" >&2
    return 1
  fi
}

plan_role_info=$(inspect_role "$plan_role_name" plan)
apply_role_info=$(inspect_role "$apply_role_name" apply)

# Reuse the account-level GitHub provider and keep its existing audiences.
if audiences="$(aws iam get-open-id-connect-provider \
  --open-id-connect-provider-arn "$oidc_provider_arn" \
  --query ClientIDList \
  --output text 2>&1)"; then
  if ! printf '%s\n' "$audiences" | tr '\t' '\n' | grep -Fxq sts.amazonaws.com; then
    aws iam add-client-id-to-open-id-connect-provider \
      --open-id-connect-provider-arn "$oidc_provider_arn" \
      --client-id sts.amazonaws.com
  fi
elif [[ "$audiences" == *NoSuchEntity* ]]; then
  aws iam create-open-id-connect-provider \
    --url "https://$oidc_host" --client-id-list sts.amazonaws.com
else
  printf '%s\n' "$audiences" >&2
  exit 1
fi

render_policy() {
  local template="$helper_dir/policies/$1.json" subjects_json=${2:-} document
  [[ -s $template && -r $template ]] || die "Could not read IAM policy template: $template"
  document=$(< "$template") || return
  document=${document//@STATE_BUCKET@/$state_bucket}
  document=${document//@STATE_KEY@/$state_key}
  document=${document//@AWS_REGION@/$apply_region}
  document=${document//@AWS_ACCOUNT_ID@/$account_id}
  document=${document//@EKS_CLUSTER_NAME@/$apply_cluster}
  document=${document//@EBS_CSI_ROLE_NAME@/$ebs_csi_role}
  document=${document//@OIDC_PROVIDER_ARN@/$oidc_provider_arn}
  document=${document//@OIDC_HOST@/$oidc_host}
  document=${document//'"@OIDC_SUBJECTS_JSON@"'/$subjects_json}
  printf '%s\n' "$document"
}

install_inline_policy() {
  local name=$1 policy_name=$2 document
  document=$(render_policy "$policy_name") || return
  aws iam put-role-policy --role-name "$name" --policy-name "$policy_name" \
    --policy-document file:///dev/stdin >/dev/null <<< "$document"
}

configure_role() {
  local name=$1 subject=$2 mode=$3 role_info=$4
  local trust_policy role_arn max_session_duration needs_apply_policy=true
  local subjects_json="\"$subject\""
  local -a session_args=()

  if [[ $mode == plan ]]; then
    subjects_json="[\"$subject\", \"$plan_main_oidc_subject\"]"
  fi
  trust_policy=$(render_policy GitHubOIDCTrust "$subjects_json") || return
  if [[ -n $role_info ]]; then
    read -r role_arn max_session_duration needs_apply_policy <<< "$role_info"
  else
    # Keep a new role unavailable until its permissions are in place.
    if [[ $mode == apply ]]; then
      session_args=(--max-session-duration "$apply_session_seconds")
    fi
    role_arn="$(aws iam create-role --role-name "$name" \
      --assume-role-policy-document "${trust_policy/Allow/Deny}" "${session_args[@]}" \
      --query Role.Arn --output text)" || return
    max_session_duration=$apply_session_seconds
  fi

  if [[ $mode == apply ]]; then
    if [[ -n $apply_policy_arn ]]; then
      aws iam attach-role-policy --role-name "$name" --policy-arn "$apply_policy_arn" >/dev/null || return
    elif [[ $needs_apply_policy == true ]]; then
      install_inline_policy "$name" TerraformApply || return
    fi
    if (( max_session_duration < apply_session_seconds )); then
      aws iam update-role --role-name "$name" --max-session-duration "$apply_session_seconds" >/dev/null || return
    fi
  else
    # Terraform reads the existing state and refreshes AWS resource metadata.
    install_inline_policy "$name" TerraformPlanReadOnly || return
  fi

  aws iam update-assume-role-policy --role-name "$name" --policy-document "$trust_policy" >/dev/null || return
  printf '%s\n' "$role_arn"
}

plan_role_arn=$(configure_role "$plan_role_name" "$plan_oidc_subject" plan "$plan_role_info")
apply_role_arn=$(configure_role "$apply_role_name" "$apply_oidc_subject" apply "$apply_role_info")

if [[ $set_github_variables == true ]]; then
  gh variable set TERRAFORM_PLAN_ROLE_ARN --repo "$github_repo" --body "$plan_role_arn"
  gh variable set TERRAFORM_APPLY_ROLE_ARN --repo "$github_repo" --env "$apply_environment" --body "$apply_role_arn"
else
  printf 'GitHub Actions variable TERRAFORM_PLAN_ROLE_ARN=%s\n' "$plan_role_arn"
  printf 'GitHub Actions variable TERRAFORM_APPLY_ROLE_ARN=%s\n' "$apply_role_arn"
fi
