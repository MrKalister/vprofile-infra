#!/usr/bin/env bash
set -euo pipefail
export AWS_PAGER='' AWS_CLI_AUTO_PROMPT=off

readonly oidc_host=token.actions.githubusercontent.com

role_name=''
github_repo=''
oidc_subject=''
state_bucket=''
state_key=''
set_github_variable=true

die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: bash helpers/setup-terraform-ci.sh [options]

Configure the AWS role for Terraform pull request plans and set its ARN in
GitHub. Uses the active AWS CLI credentials and GitHub CLI login.

Options:
  --role-name VALUE       TF_CI_ROLE_NAME in the config file
  --repo OWNER/REPO       TF_CI_GITHUB_REPO in the config file
  --oidc-subject SUBJECT  TF_CI_OIDC_SUBJECT in the config file
  --state-bucket BUCKET   TF_CI_STATE_BUCKET in the config file
  --state-key KEY         TF_CI_STATE_KEY in the config file
  --no-gh                 Print the role ARN for manual entry in GitHub
  --help, -h              Show this help

Copy vprofile-helpers.conf.example to vprofile-helpers.conf beside this
script and fill in the required settings, or supply them on the command line.
Command-line options override the file. The helper reads TF_CI_ settings.
It sets the GitHub variable unless you pass --no-gh or set
TF_CI_SET_GITHUB_VARIABLE=false in the file.

Use a role dedicated to Terraform pull request plans. The helper rejects
existing roles with managed policies or other inline policies. It writes the
TerraformPlanReadOnly policy before granting GitHub trust. Match the state
location in backend.tf.
Use the exact subject GitHub sends for pull requests.

With GitHub updates disabled, copy the printed ARN to
TERRAFORM_PLAN_ROLE_ARN in the repository's GitHub Actions variables.
EOF
}

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
  usage
  exit 0
fi

# Read local settings as plain KEY=value lines.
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
      TF_CI_ROLE_NAME) role_name=$value ;;
      TF_CI_GITHUB_REPO) github_repo=$value ;;
      TF_CI_OIDC_SUBJECT) oidc_subject=$value ;;
      TF_CI_STATE_BUCKET) state_bucket=$value ;;
      TF_CI_STATE_KEY) state_key=$value ;;
      TF_CI_SET_GITHUB_VARIABLE) set_github_variable=$value ;;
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
      set_github_variable=false
      shift
      continue
      ;;
  esac

  option=$1
  [[ $# -ge 2 && -n $2 && $2 != -* ]] || die "Expected a value for $option. See --help."
  case $option in
    --role-name) role_name=$2 ;;
    --repo) github_repo=$2 ;;
    --oidc-subject) oidc_subject=$2 ;;
    --state-bucket) state_bucket=$2 ;;
    --state-key) state_key=$2 ;;
    *) die "Unknown option: $option. See --help." ;;
  esac
  shift 2
done

# Report missing settings before contacting AWS or GitHub.
missing=()
[[ -n $role_name ]] || missing+=(TF_CI_ROLE_NAME)
[[ -n $github_repo ]] || missing+=(TF_CI_GITHUB_REPO)
[[ -n $oidc_subject ]] || missing+=(TF_CI_OIDC_SUBJECT)
[[ -n $state_bucket ]] || missing+=(TF_CI_STATE_BUCKET)
[[ -n $state_key ]] || missing+=(TF_CI_STATE_KEY)
if (( ${#missing[@]} )); then
  die "Missing settings: ${missing[*]}. Set them in $config_file or use --help for flags."
fi
[[ $role_name =~ ^[a-zA-Z0-9_+=,.@-]{1,64}$ ]] || die 'Invalid IAM role name.'
[[ $github_repo =~ ^[a-zA-Z0-9-]+/[a-zA-Z0-9_.-]+$ ]] || \
  die 'TF_CI_GITHUB_REPO must be in OWNER/REPO format.'
[[ $set_github_variable == true || $set_github_variable == false ]] || \
  die 'TF_CI_SET_GITHUB_VARIABLE must be true or false.'
# Keep characters that are safe to interpolate into JSON and literal S3 ARNs.
[[ $oidc_subject =~ ^[a-zA-Z0-9_./:@%+=-]+$ ]] || die 'Invalid OIDC subject.'
[[ $state_bucket =~ ^[a-z0-9.-]+$ ]] || die 'Invalid S3 bucket name.'
[[ $state_key =~ ^[a-zA-Z0-9_./+=@%-]+$ ]] || die 'Invalid S3 state key.'
if [[ $set_github_variable == true ]]; then
  gh auth status --hostname github.com
fi

# Find the AWS account for the active credentials.
account_id="$(aws sts get-caller-identity --query Account --output text)"
printf 'Configuring the Terraform plan role in AWS account %s\n' "$account_id"
oidc_provider_arn="arn:aws:iam::$account_id:oidc-provider/$oidc_host"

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

# Set the exact subject on the dedicated plan role, including on reruns.
trust_policy="$(cat <<JSON
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {
        "Federated": "$oidc_provider_arn"
      },
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringEquals": {
          "$oidc_host:aud": "sts.amazonaws.com",
          "$oidc_host:sub": "$oidc_subject"
        }
      }
    }
  ]
}
JSON
)"
if role_arn="$(aws iam get-role --role-name "$role_name" \
  --query Role.Arn --output text 2>&1)"; then
  managed_policy_count=$(aws iam list-attached-role-policies --role-name "$role_name" \
    --query 'length(AttachedPolicies)' --output json)
  other_inline_policy_count=$(aws iam list-role-policies --role-name "$role_name" \
    --query "length(PolicyNames[?@ != 'TerraformPlanReadOnly'])" --output json)
  if [[ $managed_policy_count != 0 || $other_inline_policy_count != 0 ]]; then
    die "IAM role $role_name has other policies. Use a dedicated Terraform plan role."
  fi
elif [[ "$role_arn" == *NoSuchEntity* ]]; then
  # A partially configured role must not be assumable by GitHub.
  initial_trust_policy=${trust_policy/Allow/Deny}
  role_arn="$(aws iam create-role --role-name "$role_name" \
    --assume-role-policy-document "$initial_trust_policy" --query Role.Arn --output text)"
else
  printf '%s\n' "$role_arn" >&2
  exit 1
fi

# Terraform reads the existing state and refreshes AWS resource metadata.
aws iam put-role-policy --role-name "$role_name" \
  --policy-name TerraformPlanReadOnly --policy-document file:///dev/stdin <<JSON
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": "s3:ListBucket",
      "Resource": "arn:aws:s3:::$state_bucket"
    },
    {
      "Effect": "Allow",
      "Action": "s3:GetObject",
      "Resource": "arn:aws:s3:::$state_bucket/$state_key"
    },
    {
      "Effect": "Allow",
      "Action": [
        "ec2:DescribeAvailabilityZones",
        "ec2:DescribeVpcs",
        "ec2:DescribeVpcAttribute",
        "ec2:DescribeSubnets",
        "ec2:DescribeInternetGateways",
        "ec2:DescribeRouteTables",
        "ec2:DescribeTags",
        "eks:DescribeCluster",
        "eks:DescribeNodegroup",
        "eks:DescribeAddon",
        "eks:ListTagsForResource",
        "iam:GetRole",
        "iam:ListRolePolicies",
        "iam:ListAttachedRolePolicies",
        "iam:ListRoleTags",
        "iam:GetOpenIDConnectProvider",
        "iam:ListOpenIDConnectProviderTags"
      ],
      "Resource": "*"
    }
  ]
}
JSON

# Expose the role to GitHub only after its permissions are in place.
aws iam update-assume-role-policy --role-name "$role_name" \
  --policy-document "$trust_policy"
printf 'GitHub Actions variable TERRAFORM_PLAN_ROLE_ARN=%s\n' "$role_arn"

# Set the repository variable in GitHub.
if [[ $set_github_variable == true ]]; then
  gh variable set TERRAFORM_PLAN_ROLE_ARN \
    --repo "$github_repo" \
    --body "$role_arn"
fi
