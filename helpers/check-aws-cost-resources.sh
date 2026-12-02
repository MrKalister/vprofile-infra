#!/usr/bin/env bash
set -uo pipefail
export AWS_PAGER='' AWS_CLI_AUTO_PROMPT=off

regions=()
failed_lookups=()

usage() {
  cat <<'EOF'
Usage: bash helpers/check-aws-cost-resources.sh [options] [REGION ...]

List common AWS resources that may incur charges. Requires AWS CLI v2 and
credentials with permission to list and describe the resources.

Options:
  --region REGION   Check a region. Repeat to check multiple regions.
  --help, -h        Show this help

Pass regions as positional arguments or with --region. With no region arguments,
the helper discovers all enabled regions. S3 buckets are listed once globally.
Region discovery uses the configured AWS region, or us-east-1 by default.
The inventory continues past lookup errors and exits nonzero if incomplete.

Output includes account and resource details. Review it before sharing.

Example:
  bash helpers/check-aws-cost-resources.sh --region us-east-1 eu-west-1
EOF
}

die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

list_resources() {
  local region=$1
  shift
  if ! aws "$@" --region "$region" --output table; then
    failed_lookups+=("$region: $1 $2")
  fi
}

# Read CLI options and verify the AWS identity.
while (( $# )); do
  case $1 in
    --help|-h)
      usage
      exit 0
      ;;
    --region)
      [[ $# -ge 2 && -n $2 && $2 != -* ]] || die "Expected a value for $1. See --help."
      regions+=("$2")
      shift
      ;;
    -*) die "Unknown option: $1. See --help." ;;
    *) regions+=("$1") ;;
  esac
  shift
done

command -v aws >/dev/null 2>&1 || die 'AWS CLI is not installed or not in PATH.'
endpoint_region=${regions[0]:-${AWS_REGION:-${AWS_DEFAULT_REGION:-}}}
if [[ -z $endpoint_region ]]; then
  endpoint_region=$(aws configure get region) || endpoint_region=''
  endpoint_region=${endpoint_region:-us-east-1}
fi
printf 'AWS account:\n'
aws sts get-caller-identity --region "$endpoint_region" \
  --query '{Account:Account,Arn:Arn}' --output table || \
  die 'Could not identify the AWS account. Check credentials and network access.'

# Discover enabled regions if the caller did not select any.
if (( ! ${#regions[@]} )); then
  printf '\nDiscovering enabled regions:\n'
  regions_text=$(aws ec2 describe-regions \
    --region "$endpoint_region" \
    --all-regions \
    --filters Name=opt-in-status,Values=opt-in-not-required,opted-in \
    --query 'Regions[].RegionName' \
    --output text) || die "Could not discover enabled regions via $endpoint_region."
  read -r -a regions <<< "$regions_text"
  (( ${#regions[@]} )) || die 'AWS returned no enabled regions.'
fi

printf '\nRegions to check: %s\n' "${regions[*]}"

# Stage 3. List regional resources despite individual lookup errors.
for region in "${regions[@]}"; do
  printf '\n============================================================\n'
  printf 'Region: %s\n' "$region"
  printf '============================================================\n'

  printf '\nEBS volumes:\n'
  list_resources "$region" ec2 describe-volumes \
    --query 'Volumes[].{Id:VolumeId,State:State,SizeGiB:Size,Type:VolumeType}'

  printf '\nEBS snapshots owned by this account:\n'
  list_resources "$region" ec2 describe-snapshots \
    --owner-ids self \
    --query 'Snapshots[].{
      Id:SnapshotId,State:State,SizeGiB:VolumeSize,StartTime:StartTime}'

  printf '\nElastic IP addresses:\n'
  list_resources "$region" ec2 describe-addresses \
    --query 'Addresses[].{
      IP:PublicIp,Association:AssociationId,Allocation:AllocationId}'

  printf '\nEC2 instances not terminated:\n'
  list_resources "$region" ec2 describe-instances \
    --query 'Reservations[].Instances[?State.Name!=`terminated`].{
      Id:InstanceId,State:State.Name,Type:InstanceType}'

  printf '\nLoad balancers:\n'
  list_resources "$region" elbv2 describe-load-balancers \
    --query 'LoadBalancers[].{Name:LoadBalancerName,Type:Type,State:State.Code}'

  printf '\nNAT Gateways not deleted or failed:\n'
  list_resources "$region" ec2 describe-nat-gateways \
    --query 'NatGateways[?State!=`deleted` && State!=`failed`].{
      Id:NatGatewayId,State:State}'

  printf '\nEKS clusters:\n'
  list_resources "$region" eks list-clusters

  printf '\nRDS database instances:\n'
  list_resources "$region" rds describe-db-instances \
    --query 'DBInstances[].{
      Id:DBInstanceIdentifier,Status:DBInstanceStatus,
      Class:DBInstanceClass,StorageGiB:AllocatedStorage}'

  printf '\nRDS database clusters:\n'
  list_resources "$region" rds describe-db-clusters \
    --query 'DBClusters[].{Id:DBClusterIdentifier,Status:Status,Engine:Engine}'

  printf '\nECR repositories:\n'
  list_resources "$region" ecr describe-repositories \
    --query 'repositories[].{Name:repositoryName,Uri:repositoryUri}'

  printf '\nCloudWatch log groups:\n'
  list_resources "$region" logs describe-log-groups \
    --query 'logGroups[].{
      Name:logGroupName,StoredBytes:storedBytes,RetentionDays:retentionInDays}'
done

# Stage 4. List the global S3 buckets once.
printf '\n============================================================\n'
printf 'S3 buckets (global list; bucket storage is billed separately):\n'
list_resources "$endpoint_region" s3api list-buckets \
  --query 'Buckets[].{Name:Name,Created:CreationDate}'

if (( ${#failed_lookups[@]} )); then
  printf '\nInventory incomplete. Failed lookups:\n' >&2
  printf '  %s\n' "${failed_lookups[@]}" >&2
  exit 1
fi

printf '\nInventory complete. Confirm actual charges in Billing and Cost Management.\n'
