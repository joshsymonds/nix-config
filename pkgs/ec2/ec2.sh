# ec2: launch, list, and terminate fleet boxes in us-west-2 and eu-west-1.
# AWS credentials come only from $EC2_FLEET_AWS_ENV_FILE and the Tailscale OAuth
# client only from $EC2_FLEET_TS_ENV_FILE. Neither is printed or placed on a
# command line.

regions=(us-west-2 eu-west-1)
flake=${EC2_FLEET_FLAKE:-$HOME/nix-config}
# warden_vcpu_cap is the vCPU the warden lets the fleet hold (CAP_VCPU in
# infra/aws/warden/handler.py).
warden_vcpu_cap=128

# launched is the instance cmd_up started and has not finished deploying;
# launched_region is the region it runs in; userdata is the temp file holding
# the auth key until the launch is placed; ltdata is the temp file holding the
# launch template data, and so the auth key, until create-launch-template reads it;
# runerr is the temp file holding the stderr of a launch call. template is the
# launch template made for a create-fleet call and not yet deleted, and
# template_region the region it is in.
launched=""
launched_region=""
userdata=""
ltdata=""
runerr=""
template=""
template_region=""
# lookup_region, lookup_what and lookup_filters name the box a launch call may have
# started when it failed without a known answer (arm_lookup); lookup_interval is
# the seconds between the lookups for it.
lookup_region=""
lookup_what=""
lookup_filters=()
lookup_interval=""
# signalled is the exit status of a HUP, INT or TERM noted while a launch call runs.
signalled=""
# base_ami is the AMI ensure_base_ami found or built; region_ami and region_sg
# hold each region's base AMI and security group once the launch reaches it;
# subnet_of, zone_of and subnets_read hold each region's default subnets
# (resolve_subnets).
base_ami=""
declare -A region_ami=() region_sg=() subnet_of=() zone_of=() subnets_read=()
# fleet_capacity_codes are the create-fleet error codes that mean a spot pool could
# not be placed for want of capacity, a quota or a constraint of its zone, so the
# launch goes on to the next region: capacity refusals (InsufficientInstanceCapacity,
# UnfulfillableCapacity), a type the zone cannot take now (Unsupported), a subnet out
# of addresses, and the spot, vCPU and fleet quotas.
fleet_capacity_codes=" InsufficientInstanceCapacity UnfulfillableCapacity Unsupported InsufficientFreeAddressesInSubnet MaxSpotInstanceCountExceeded VcpuLimitExceeded MaxFleetCountExceeded "

die() {
  echo "ec2: $*" >&2
  exit 1
}

# ec2_in <region> <ec2 subcommand and args>: runs one aws ec2 call in the region.
ec2_in() {
  local r=$1
  shift
  AWS_REGION=$r AWS_DEFAULT_REGION=$r aws ec2 "$@"
}

load_aws_env() {
  local key value access="" secret=""
  [ -n "${EC2_FLEET_AWS_ENV_FILE:-}" ] || die "EC2_FLEET_AWS_ENV_FILE is not set"
  [ -r "$EC2_FLEET_AWS_ENV_FILE" ] || die "cannot read $EC2_FLEET_AWS_ENV_FILE"
  while IFS='=' read -r key value || [ -n "$key" ]; do
    case "$key" in
      AWS_ACCESS_KEY_ID) access=$value ;;
      AWS_SECRET_ACCESS_KEY) secret=$value ;;
    esac
  done <"$EC2_FLEET_AWS_ENV_FILE"
  if [ -z "$access" ] || [ -z "$secret" ]; then
    die "$EC2_FLEET_AWS_ENV_FILE lacks AWS_ACCESS_KEY_ID or AWS_SECRET_ACCESS_KEY"
  fi
  export AWS_ACCESS_KEY_ID=$access AWS_SECRET_ACCESS_KEY=$secret
}

# load_ts_env: reads the Tailscale OAuth client into ts_client_id and
# ts_client_secret.
load_ts_env() {
  local key value id="" secret=""
  [ -n "${EC2_FLEET_TS_ENV_FILE:-}" ] || die "EC2_FLEET_TS_ENV_FILE is not set"
  [ -r "$EC2_FLEET_TS_ENV_FILE" ] || die "cannot read $EC2_FLEET_TS_ENV_FILE"
  while IFS='=' read -r key value || [ -n "$key" ]; do
    case "$key" in
      TS_API_CLIENT_ID) id=$value ;;
      TS_API_CLIENT_SECRET) secret=$value ;;
    esac
  done <"$EC2_FLEET_TS_ENV_FILE"
  if [ -z "$id" ] || [ -z "$secret" ]; then
    die "$EC2_FLEET_TS_ENV_FILE lacks TS_API_CLIENT_ID or TS_API_CLIENT_SECRET"
  fi
  ts_client_id=$id
  ts_client_secret=$secret
}

# age_of <launch time>: elapsed time since launch as <h>h<mm>m.
age_of() {
  local launched now secs
  launched=$(date -d "$1" +%s)
  now=$(date +%s)
  secs=$((now - launched))
  printf '%dh%02dm' $((secs / 3600)) $((secs % 3600 / 60))
}

# on_demand_price <region> <type>: Linux on-demand $/hr in the region.
on_demand_price() {
  aws pricing get-products --region us-east-1 --service-code AmazonEC2 --output json \
    --filters "Type=TERM_MATCH,Field=instanceType,Value=$2" \
    "Type=TERM_MATCH,Field=regionCode,Value=$1" \
    "Type=TERM_MATCH,Field=operatingSystem,Value=Linux" \
    "Type=TERM_MATCH,Field=tenancy,Value=Shared" \
    "Type=TERM_MATCH,Field=preInstalledSw,Value=NA" \
    "Type=TERM_MATCH,Field=capacitystatus,Value=Used" |
    jq -r '[.PriceList[] | fromjson | .terms.OnDemand[].priceDimensions[].pricePerUnit.USD] | first // "n/a"'
}

# spot_price <region> <type> <az>: newest Linux spot $/hr for the type in the zone.
spot_price() {
  ec2_in "$1" describe-spot-price-history --output json --instance-types "$2" \
    --availability-zone "$3" --product-descriptions 'Linux/UNIX' |
    jq -r '.SpotPriceHistory | max_by(.Timestamp).SpotPrice // "n/a"'
}

# rank_regions <type> <region>...: prints the regions cheapest on-demand first,
# equal prices in the order given. A price that cannot be read warns once on
# stderr and prints the regions in the order given.
rank_regions() {
  local itype=$1 r p
  local -a priced=()
  shift
  [ $# -gt 1 ] || {
    printf '%s\n' "$@"
    return 0
  }
  for r in "$@"; do
    p=$(on_demand_price "$r" "$itype") || p=
    [[ $p =~ ^[0-9]+(\.[0-9]+)?$ ]] || {
      echo "ec2: cannot rank regions by on-demand price for $itype; trying them in fixed order" >&2
      printf '%s\n' "$@"
      return 0
    }
    priced+=("$p $r")
  done
  printf '%s\n' "${priced[@]}" | sort -s -n | cut -d' ' -f2
}

# zone_spot_price <region> <zone> <type>...: prints the lowest newest Linux spot $/hr
# among the types in the zone, from one price history lookup. Prints n/a when any
# type has no price there.
zone_spot_price() {
  local r=$1 zone=$2
  shift 2
  ec2_in "$r" describe-spot-price-history --output json --instance-types "$@" \
    --availability-zone "$zone" --product-descriptions 'Linux/UNIX' |
    jq -r --argjson n $# '
      .SpotPriceHistory | group_by(.InstanceType)
      | if length == $n then map(max_by(.Timestamp)) | min_by(.SpotPrice | tonumber) | .SpotPrice
        else "n/a" end'
}

# region_spot_price <region> <type>...: prints the lowest current spot $/hr among the
# region's spot pools of the types, each type in each zone type_zones lists for it in
# the region. Fails when any pool's price cannot be read.
region_spot_price() {
  local r=$1 t zone p
  local -a zones=() zone_types=() prices=()
  local -A by_zone=()
  shift
  for t in "$@"; do
    readarray -t zones <<<"${type_zones["$t $r"]:-}"
    for zone in "${zones[@]}"; do
      if [ -n "$zone" ]; then
        by_zone[$zone]+="$t "
      fi
    done
  done
  [ ${#by_zone[@]} -gt 0 ] || return 1
  for zone in "${!by_zone[@]}"; do
    read -r -a zone_types <<<"${by_zone[$zone]}"
    p=$(zone_spot_price "$r" "$zone" "${zone_types[@]}") || return 1
    [[ $p =~ ^[0-9]+(\.[0-9]+)?$ ]] || return 1
    prices+=("$p")
  done
  printf '%s\n' "${prices[@]}" | sort -n | head -n 1
}

# offered_zones <region> <type>: prints the zones of region offering type, sorted,
# one per line, and nothing when it offers none.
offered_zones() {
  ec2_in "$1" describe-instance-type-offerings --output json --location-type availability-zone \
    --filters "Name=instance-type,Values=$2" |
    jq -r '[.InstanceTypeOfferings[].Location] | sort | .[]'
}

# rank_spot_regions <types> <region>...: prints the regions highest spot placement
# score first, from one score lookup in us-west-2 over all the types, given as one
# space-separated word. A score tie goes to the region with the lower spot price
# among its pools of the types, read only for the tied regions; a price tie keeps the
# order given. A failed or incomplete score lookup, or an unreadable price, warns
# once on stderr and prints the regions in the order given.
rank_spot_regions() {
  local types=$1 r s p scores entry
  local -a tlist=() scored=() keyed=()
  local -A count=()
  shift
  read -r -a tlist <<<"$types"
  [ $# -gt 1 ] || {
    printf '%s\n' "$@"
    return 0
  }
  scores=$(ec2_in us-west-2 get-spot-placement-scores --output json \
    --region-names "$@" --instance-types "${tlist[@]}" --target-capacity 1) || scores=
  for r in "$@"; do
    s=$(jq -r --arg r "$r" '[.SpotPlacementScores[] | select(.Region == $r) | .Score | numbers] | first // empty' <<<"$scores") || s=
    [[ $s =~ ^[0-9]+$ ]] || {
      echo "ec2: cannot rank regions by spot placement score for $types; trying them in fixed order" >&2
      printf '%s\n' "$@"
      return 0
    }
    scored+=("$s $r")
    count[$s]=$((${count[$s]:-0} + 1))
  done
  for entry in "${scored[@]}"; do
    s=${entry%% *}
    r=${entry#* }
    p=0
    if [ "${count[$s]}" -gt 1 ]; then
      p=$(region_spot_price "$r" "${tlist[@]}") || p=
      [[ $p =~ ^[0-9]+(\.[0-9]+)?$ ]] || {
        echo "ec2: cannot break the spot score tie for $types by price; trying them in fixed order" >&2
        printf '%s\n' "$@"
        return 0
      }
    fi
    keyed+=("$s $p $r")
  done
  printf '%s\n' "${keyed[@]}" | sort -s -k1,1nr -k2,2n | cut -d' ' -f3
}

cmd_ls() {
  local region described rows name class itype spot launch az od sp
  load_aws_env
  printf '%-28s %-18s %-14s %-5s %-8s %-13s %s\n' NAME CLASS TYPE SPOT AGE ON-DEMAND/HR SPOT/HR
  for region in "${regions[@]}"; do
    described=$(ec2_in "$region" describe-instances --output json \
      --filters 'Name=tag:fleet,Values=ec2' 'Name=instance-state-name,Values=pending,running')
    rows=$(jq -r '
      def tag($k): [.Tags[]? | select(.Key == $k) | .Value][0] // "";
      .Reservations[].Instances[]
      | select(.State.Name == "pending" or .State.Name == "running")
      | select(tag("fleet") == "ec2")
      | [tag("Name"), tag("fleet-class"), .InstanceType,
         (if .InstanceLifecycle == "spot" then "yes" else "no" end),
         .LaunchTime, .Placement.AvailabilityZone]
      | @tsv' <<<"$described")
    if [ -z "$rows" ]; then
      continue
    fi
    while IFS=$'\t' read -r name class itype spot launch az; do
      od=$(on_demand_price "$region" "$itype") || die "pricing lookup failed for $itype in $region"
      sp=$(spot_price "$region" "$itype" "$az") || die "spot price lookup failed for $itype in $az"
      printf '%-28s %-18s %-14s %-5s %-8s %-13s %s\n' "$name" "$class" "$itype" "$spot" \
        "$(age_of "$launch")" "$od" "$sp"
    done <<<"$rows"
  done
}

# A controller operation is single-use, including across signals and restarts.
# Claim its name atomically and publish each update before issuing the effect.
# A missing or partial receipt never proves vacancy. Reconcile using provider
# observations and the recorded fleet-launch tag, region and instance ID.
operation_dir=""
operation_path() {
  [[ $1 =~ ^[a-zA-Z0-9_-]{1,128}$ ]] || die "invalid operation ID"
  operation_dir=${XDG_STATE_HOME:-$HOME/.local/state}/ec2-fleet/operations/$1
}

begin_operation() {
  operation_path "$1"
  (umask 077; mkdir -p -- "${operation_dir%/*}")
  mkdir -m 700 -- "$operation_dir" || die "cannot claim operation $1; reconcile before retrying"
  jq -cn --arg operation "$1" --arg action "$2" \
    '{operation:$operation,action:$action,events:[]}' >"$operation_dir/next"
  publish_operation
  sync "${operation_dir%/*}" "${operation_dir%/*/*}"
}

publish_operation() {
  sync "$operation_dir/next"
  mv -T -- "$operation_dir/next" "$operation_dir/record"
  sync "$operation_dir"
}

record_effect() {
  [ -n "$operation_dir" ] || return 0
  jq -ce --arg phase "$1" --arg region "$2" --arg name "$3" --arg instance "$4" --arg token "$5" \
    '.events += [{$phase,$region,$name,$instance,$token}]' "$operation_dir/record" >"$operation_dir/next"
  publish_operation
}

# TerminateInstances returning success only acknowledges the request.
confirm_termination() {
  local region=$1 instance=$2 described
  ec2_in "$region" wait instance-terminated --instance-ids "$instance" ||
    die "termination unresolved for $instance in $region"
  described=$(ec2_in "$region" describe-instances --instance-ids "$instance" --output json) ||
    die "cannot confirm destruction of $instance in $region"
  jq -e --arg id "$instance" '
    [.Reservations[].Instances[]] | length == 1 and
      (.[0].InstanceId == $id and .[0].State.Name == "terminated")
  ' <<<"$described" >/dev/null || die "unconfirmed destruction of $instance in $region"
}

cmd_down() {
  local name region described ids matches=""
  if [ $# -eq 5 ] && [ "$2" = --operation ]; then
    begin_operation "$3" retire
  elif [ $# -ne 1 ]; then
    die "usage: ec2 down <name> [--operation <id> <region> <instance-id>]"
  fi
  name=$1
  load_aws_env
  # Each match is one "<region> <instance id>" line, collected across both regions.
  for region in "${regions[@]}"; do
    described=$(ec2_in "$region" describe-instances --output json \
      --filters "Name=tag:Name,Values=$name" 'Name=tag:fleet,Values=ec2' \
      'Name=instance-state-name,Values=pending,running,stopping,stopped,shutting-down')
    ids=$(jq -r --arg name "$name" --arg region "$region" '
      def tag($k): [.Tags[]? | select(.Key == $k) | .Value][0] // "";
      .Reservations[].Instances[]
      | select(.State.Name != "terminated")
      | select(tag("fleet") == "ec2" and tag("Name") == $name)
      | "\($region) \(.InstanceId)"' <<<"$described")
    if [ -n "$ids" ]; then
      matches+="$ids"$'\n'
    fi
  done
  if [ -z "$matches" ]; then
    die "no fleet box named $name"
  fi
  matches=${matches%$'\n'}
  case "$matches" in
    *$'\n'*) die "more than one fleet box named $name; refusing to terminate" ;;
  esac
  read -r region ids <<<"$matches"
  if [ -n "$operation_dir" ]; then
    [ "$region" = "$4" ] && [ "$ids" = "$5" ] || die "refusing to retire a different instance"
    record_effect retiring "$region" "$name" "$ids" ""
  fi
  ec2_in "$region" terminate-instances --instance-ids "$ids" >/dev/null
  if [ -n "$operation_dir" ]; then
    confirm_termination "$region" "$ids"
    record_effect terminated "$region" "$name" "$ids" ""
    echo "terminated $ids ($name)"
  else
    echo "terminating $ids ($name)"
  fi
}

# console_text <region> <instance id> [--latest]: prints the box's console text.
# A box with no output prints nothing and succeeds.
console_text() {
  local out
  out=$(ec2_in "$1" get-console-output --instance-id "$2" "${@:3}" --query Output --output text) || return 1
  if [ "$out" = None ]; then
    return 0
  fi
  printf '%s\n' "$out"
}

cmd_console() {
  local name region id state launch newest text matches="" described rows
  local -a live=() ended=()
  [ $# -eq 1 ] || die "usage: ec2 console <name>"
  name=$1
  load_aws_env
  # Each match is one "<region> <instance id> <state> <launch time>" line, collected
  # across both regions, terminated boxes included.
  for region in "${regions[@]}"; do
    described=$(ec2_in "$region" describe-instances --output json \
      --filters "Name=tag:Name,Values=$name" 'Name=tag:fleet,Values=ec2') ||
      die "cannot describe fleet boxes named $name in $region"
    rows=$(jq -r --arg name "$name" --arg region "$region" '
      def tag($k): [.Tags[]? | select(.Key == $k) | .Value][0] // "";
      .Reservations[].Instances[]
      | select(tag("fleet") == "ec2" and tag("Name") == $name)
      | "\($region) \(.InstanceId) \(.State.Name) \(.LaunchTime)"' <<<"$described") ||
      die "cannot read fleet boxes named $name in $region"
    if [ -n "$rows" ]; then
      matches+="$rows"$'\n'
    fi
  done
  if [ -z "$matches" ]; then
    die "no fleet box named $name"
  fi
  matches=${matches%$'\n'}
  while read -r region id state launch; do
    if [ "$state" = terminated ]; then
      ended+=("$launch $region $id")
    else
      live+=("$region $id")
    fi
  done <<<"$matches"
  if [ "${#live[@]}" -gt 1 ]; then
    die "more than one fleet box named $name"
  fi
  if [ "${#live[@]}" -eq 1 ]; then
    read -r region id <<<"${live[0]}"
    text=$(console_text "$region" "$id" --latest) ||
      die "cannot read the console of $name ($id) in $region"
  else
    # No live box: the newest terminated one, whose --latest call may fail or
    # print nothing; a call without --latest then reads its console.
    newest=$(printf '%s\n' "${ended[@]}" | sort -r | head -n 1)
    read -r launch region id <<<"$newest"
    text=$(console_text "$region" "$id" --latest) || text=
    if [ -z "$text" ]; then
      text=$(console_text "$region" "$id") ||
        die "cannot read the console of $name ($id) in $region"
    fi
  fi
  if [ -n "$text" ]; then
    printf '%s\n' "$text"
  fi
}

# arm_lookup <region> <what> <filter>...: records, before a launch call, how on_exit
# finds the box the call may start if it fails without a known answer: its region,
# the describe-instances filters that match only that box, and what names them.
arm_lookup() {
  lookup_region=$1
  lookup_what=$2
  shift 2
  lookup_filters=("$@")
}

# disarm_lookup: the launch call's outcome is known, so on_exit looks nothing up.
disarm_lookup() {
  lookup_region=""
  lookup_what=""
  lookup_filters=()
}

# lookup_box: finds the instances matching lookup_filters in lookup_region and
# terminates them. A failed call may still be landing its box, so it looks up to
# six times, lookup_interval seconds apart, and stops at the first match.
lookup_box() {
  local i described ids
  local -a found=()
  for i in 1 2 3 4 5 6; do
    described=$(ec2_in "$lookup_region" describe-instances --output json --filters "${lookup_filters[@]}") || described=
    ids=$(jq -r '[.Reservations[].Instances[] | select(.State.Name != "terminated") | .InstanceId] | join(" ")' <<<"$described") || ids=
    if [ -n "$ids" ]; then
      read -r -a found <<<"$ids"
      if ec2_in "$lookup_region" terminate-instances --instance-ids "${found[@]}" >/dev/null; then
        echo "ec2: terminating ${found[*]}, started under $lookup_what in $lookup_region" >&2 || :
      else
        echo "ec2: could not terminate ${found[*]}; terminate it by hand" >&2 || :
      fi
      return
    fi
    if [ "$i" -lt 6 ]; then
      sleep "$lookup_interval"
    fi
  done
  echo "ec2: no instance was found for $lookup_what in $lookup_region; check for a new fleet=ec2 box" >&2 || :
}

# on_exit: when the launcher exits nonzero after a launch call, terminates the
# launched instance, or looks up the box of a failed launch call. On every exit it
# deletes a launch template not yet deleted and removes the temp files.
on_exit() {
  local status=$?
  local -a ids=()
  if [ "$status" -ne 0 ] && [ -n "$launched" ]; then
    # A closed stderr must not stop the terminate.
    echo "ec2: launch failed; terminating $launched" >&2 || :
    read -r -a ids <<<"$launched"
    if ! ec2_in "$launched_region" terminate-instances --instance-ids "${ids[@]}" >/dev/null; then
      echo "ec2: could not terminate $launched; terminate it by hand" >&2 || :
    fi
  fi
  if [ -n "$template" ]; then
    delete_template
  fi
  if [ -n "$userdata" ]; then
    rm -f -- "$userdata"
  fi
  if [ -n "$ltdata" ]; then
    rm -f -- "$ltdata"
  fi
  if [ -n "$runerr" ]; then
    rm -f -- "$runerr"
  fi
  if [ "$status" -ne 0 ] && [ -z "$launched" ] && [ ${#lookup_filters[@]} -gt 0 ]; then
    lookup_box
  fi
}

# set_note_traps: while a launch call runs, HUP, INT and TERM only note the signal
# in signalled; exit_if_signalled acts on it once the call's outcome is recorded.
set_note_traps() {
  trap 'signalled=129' HUP
  trap 'signalled=130' INT
  trap 'signalled=143' TERM
}

# set_exit_traps: HUP, INT and TERM exit with their status, so on_exit runs.
set_exit_traps() {
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
}

# exit_if_signalled: exits with the status of a signal noted during a launch call.
exit_if_signalled() {
  if [ -n "$signalled" ]; then
    exit "$signalled"
  fi
}

# build_base_image <region> <toplevel basename>: builds the raw base image, uploads
# it in the region as a fleet=ec2-base snapshot, registers an AMI tagged with the
# toplevel, waits for it, and prunes the region's base AMIs and their snapshots,
# keeping the newest two and every AMI created within the last 24 hours. Sets
# base_ami to the new AMI.
build_base_image() {
  local r=$1 tl=$2 image_out image_file snap stamp reg described prune_rows cutoff err
  local -a fields
  local old_snap
  image_out=$(nix build --no-link --print-out-paths "$flake#ec2-base-image") ||
    die "nix build failed for ec2-base-image"
  [ -n "$image_out" ] || die "nix build printed no output for ec2-base-image"
  image_file=$(jq -r '.file // empty' "$image_out/nix-support/image-info.json") ||
    die "cannot read the image-info of $image_out"
  [ -f "$image_file" ] || die "image-info of $image_out names no readable file"

  snap=$(coldsnap --region "$r" upload --wait --no-progress \
    --tag Key=fleet,Value=ec2-base "$image_file") || die "coldsnap upload of $image_file failed"
  [[ $snap =~ ^snap-[0-9a-f]+$ ]] || die "coldsnap printed no snapshot id"

  stamp=$(date -u +%Y%m%d%H%M%S) || die "cannot read the clock"
  if ! reg=$(ec2_in "$r" register-image --output text --query ImageId \
    --name "ec2-base-$tl-$stamp" --architecture x86_64 --virtualization-type hvm \
    --root-device-name /dev/xvda --ena-support --boot-mode legacy-bios \
    --block-device-mappings "DeviceName=/dev/xvda,Ebs={SnapshotId=$snap,VolumeType=gp3,DeleteOnTermination=true}" \
    --tag-specifications "ResourceType=image,Tags=[{Key=fleet,Value=ec2-base},{Key=fleet-toplevel,Value=$tl}]"); then
    echo "ec2: register-image failed; deleting the unused snapshot $snap" >&2
    ec2_in "$r" delete-snapshot --snapshot-id "$snap" >/dev/null ||
      die "could not delete unused snapshot $snap; delete it by hand"
    die "register-image failed"
  fi
  [[ $reg == ami-* ]] || die "register-image printed no AMI id"

  if ! ec2_in "$r" wait image-available --image-ids "$reg"; then
    echo "ec2: $reg did not become available; deregistering it and deleting its snapshot $snap" >&2
    ec2_in "$r" deregister-image --image-id "$reg" >/dev/null ||
      die "could not deregister $reg; deregister it and delete snapshot $snap by hand"
    ec2_in "$r" delete-snapshot --snapshot-id "$snap" >/dev/null ||
      die "could not delete snapshot $snap of $reg; delete it by hand"
    die "$reg did not become available"
  fi

  described=$(ec2_in "$r" describe-images --owners self --output json \
    --filters 'Name=tag:fleet,Values=ec2-base') || die "describe-images failed before pruning"
  cutoff=$(date -u -d '24 hours ago' +%Y-%m-%dT%H:%M:%S) || die "cannot read the clock"
  prune_rows=$(jq -r --arg cutoff "$cutoff" '
    .Images | sort_by(.CreationDate) | reverse | .[2:][]
    | select(.CreationDate[0:19] < $cutoff)
    | [.ImageId] + [.BlockDeviceMappings[]?.Ebs.SnapshotId // empty]
    | @tsv' <<<"$described") || die "cannot read the base AMIs to prune"
  if [ -n "$prune_rows" ]; then
    # An image or snapshot already gone counts as pruned. Any other error ends the
    # launch, with the aws error text on stderr.
    while IFS=$'\t' read -r -a fields; do
      if ! err=$(ec2_in "$r" deregister-image --image-id "${fields[0]}" 2>&1 >/dev/null); then
        if [[ $err != *"(InvalidAMIID.NotFound)"* && $err != *"(InvalidAMIID.Unavailable)"* ]]; then
          printf '%s\n' "$err" >&2
          die "could not deregister ${fields[0]}"
        fi
      fi
      for old_snap in "${fields[@]:1}"; do
        if ! err=$(ec2_in "$r" delete-snapshot --snapshot-id "$old_snap" 2>&1 >/dev/null); then
          if [[ $err != *"(InvalidSnapshot.NotFound)"* ]]; then
            printf '%s\n' "$err" >&2
            die "could not delete snapshot $old_snap of ${fields[0]}"
          fi
        fi
      done
    done <<<"$prune_rows"
  fi
  base_ami=$reg
}

# ensure_base_ami <region> <toplevel basename>: sets base_ami to the newest
# available fleet=ec2-base AMI in the region when its fleet-toplevel tag names the
# toplevel. Otherwise it builds one there. A per-region lock is held from the
# describe-images check through any build, so a concurrent launch waits here and
# reuses the image the first one built. The lock is released before returning.
ensure_base_ami() {
  local r=$1 want=$2 images row newest_ami newest_tl fd
  exec {fd}>"$known_dir/base-ami-$r.lock" || die "cannot open the base image lock in $r"
  if ! flock -n "$fd"; then
    echo "ec2: waiting for the base image in $r; another launch is checking or building it" >&2
    flock "$fd" || die "cannot take the base image lock in $r"
  fi
  images=$(ec2_in "$r" describe-images --owners self --output json \
    --filters 'Name=tag:fleet,Values=ec2-base') || die "describe-images failed in $r"
  row=$(jq -r '
    def tag($k): [.Tags[]? | select(.Key == $k) | .Value][0] // "";
    (.Images | map(select(.State == "available")) | sort_by(.CreationDate) | last // {})
    | [(.ImageId // ""), tag("fleet-toplevel")]
    | @tsv' <<<"$images") || die "cannot read the base AMIs"
  IFS=$'\t' read -r newest_ami newest_tl <<<"$row"
  if [ -n "$newest_ami" ] && [ "$newest_tl" = "$want" ]; then
    base_ami=$newest_ami
  else
    build_base_image "$r" "$want"
  fi
  exec {fd}>&-
}

# resolve_region <region> <toplevel basename>: finds or builds the region's base
# AMI and finds its ec2-sg security group, into region_ami and region_sg.
resolve_region() {
  local r=$1 sgs sg
  ensure_base_ami "$r" "$2"
  region_ami[$r]=$base_ami
  sgs=$(ec2_in "$r" describe-security-groups --output json \
    --filters 'Name=tag:fleet,Values=ec2-sg') || die "describe-security-groups failed in $r"
  sg=$(jq -r '.SecurityGroups[0].GroupId // empty' <<<"$sgs") || die "cannot read the security groups in $r"
  [ -n "$sg" ] || die "no ec2-sg security group in $r"
  region_sg[$r]=$sg
}

# create_userdata <name>: asks Tailscale for a tagged, single-use auth key and
# writes the user-data file that carries it, setting userdata to that file.
create_userdata() {
  local name=$1 body token key
  body='{"capabilities":{"devices":{"create":{"reusable":false,"ephemeral":true,"preauthorized":true,"tags":["tag:ec2"]}}},"expirySeconds":600}'
  token=$(printf 'data-urlencode = "client_id=%s"\ndata-urlencode = "client_secret=%s"\n' \
    "$ts_client_id" "$ts_client_secret" |
    curl --config - -fsS https://api.tailscale.com/api/v2/oauth/token | jq -r '.access_token // empty') ||
    die "Tailscale OAuth token request failed"
  [ -n "$token" ] || die "Tailscale returned no access token"
  key=$(printf 'header = "Authorization: Bearer %s"\n' "$token" |
    curl --config - -fsS -H 'Content-Type: application/json' -d "$body" \
      https://api.tailscale.com/api/v2/tailnet/-/keys | jq -r '.key // empty') ||
    die "Tailscale auth key request failed"
  [ -n "$key" ] || die "Tailscale returned no auth key"

  userdata=$(mktemp) || die "cannot create a temp file"
  printf 'EC2_FLEET_NAME=%s\nEC2_FLEET_TS_AUTHKEY=%s\n' "$name" "$key" >"$userdata" ||
    die "cannot write the user-data file"
}

# ensure_userdata: when the launch has no user-data, picks a fresh name and makes its
# user-data with create_userdata. It sets cmd_up's name from cmd_up's prefix.
ensure_userdata() {
  local suffix
  if [ -n "$userdata" ]; then
    return 0
  fi
  suffix=$(shuf -r -n 3 -e {a..z} {0..9} | tr -d '\n') || die "cannot pick a random name"
  name="$prefix-$suffix"
  create_userdata "$name"
}

# new_token: prints a fresh random client token.
new_token() {
  od -An -N16 -tx1 /dev/urandom | tr -d ' \n'
}

# resolve_subnets <region>: finds the default subnet of each zone of the region, the one
# the default VPC holds there, into subnet_of ("<region> <zone>") and zone_of
# ("<region> <subnet id>"). A zone without one gets neither.
resolve_subnets() {
  local r=$1 described rows zone subnet
  described=$(ec2_in "$r" describe-subnets --output json --filters 'Name=default-for-az,Values=true') ||
    die "describe-subnets failed in $r"
  rows=$(jq -r '.Subnets[] | select(.DefaultForAz == true) | "\(.AvailabilityZone) \(.SubnetId)"' <<<"$described") ||
    die "cannot read the subnets in $r"
  while read -r zone subnet; do
    [ -n "$zone" ] && [ -n "$subnet" ] || continue
    subnet_of["$r $zone"]=$subnet
    zone_of["$r $subnet"]=$zone
  done <<<"$rows"
  subnets_read[$r]=yes
}

# delete_template: deletes the launch template named in template, in template_region,
# and forgets it once the call has returned. A template already gone counts as deleted.
# A template that cannot be deleted is named on stderr, and the launch goes on: the
# auth key in its user-data is single-use and expires within ten minutes.
delete_template() {
  local err
  if ! err=$(ec2_in "$template_region" delete-launch-template --launch-template-name "$template" 2>&1 >/dev/null); then
    if [[ $err != *"(InvalidLaunchTemplateName.NotFoundException)"* ]]; then
      printf '%s\n' "$err" >&2 || :
      echo "ec2: could not delete launch template $template in $template_region; delete it by hand" >&2 || :
    fi
  fi
  template=""
  template_region=""
}

# check_vcpu_cap <type> <region> [<type> <region>]...: dies when a box of the largest
# of the types would take the fleet past the warden's vCPU cap. Each type's default
# vCPU count is read in the region named after it; the largest is the first type with
# the highest count. The fleet is every fleet box in a live state in each region,
# counted as cores times threads as the warden counts it.
check_vcpu_cap() {
  local itype="" box=0 t region n described r vcpu fleet=0
  while [ $# -ge 2 ]; do
    t=$1
    region=$2
    shift 2
    described=$(ec2_in "$region" describe-instance-types --output json --instance-types "$t") ||
      die "cannot describe $t in $region"
    n=$(jq -r '.InstanceTypes[0].VCpuInfo.DefaultVCpus' <<<"$described") &&
      [[ $n =~ ^[1-9][0-9]*$ ]] || die "cannot read the vCPU count of $t in $region"
    if [ "$n" -gt "$box" ]; then
      itype=$t
      box=$n
    fi
  done
  for r in "${regions[@]}"; do
    described=$(ec2_in "$r" describe-instances --output json \
      --filters 'Name=tag:fleet,Values=ec2' \
      'Name=instance-state-name,Values=pending,running,shutting-down,stopping,stopped') ||
      die "cannot describe the fleet's instances in $r"
    vcpu=$(jq -r '
      def tag($k): [.Tags[]? | select(.Key == $k) | .Value][0] // "";
      [.Reservations[].Instances[]
      | select(.State.Name | IN("pending", "running", "shutting-down", "stopping", "stopped"))
      | select(tag("fleet") == "ec2")
      | .CpuOptions.CoreCount * .CpuOptions.ThreadsPerCore]
      | add // 0' <<<"$described") || die "cannot read the fleet's instances in $r"
    fleet=$((fleet + vcpu))
  done
  if [ $((fleet + box)) -gt "$warden_vcpu_cap" ]; then
    die "fleet at $fleet vCPU; a $itype box ($box vCPU) would pass the warden's $warden_vcpu_cap vCPU cap"
  fi
}

# spot_fleet <region>: asks EC2 Fleet for one spot box in the region with an instant
# fleet request, offering every spot type of the launch in every zone of the region that
# offers it, the pools allocated price-capacity-optimized. The request launches from a
# launch template made for it, which is deleted once the request has returned. Sets id
# and market_line once the box is running. Returns with id empty when every pool refused
# for want of spot capacity, when no pool has a subnet, or when the box did not reach
# running and was terminated. Any other failure ends the launch. It reads cmd_up's launch
# settings: itype, spot_types, type_zones, disk_gb, cache_req, fleet_class, max_hours,
# base_path and prefix.
spot_fleet() {
  local r=$1 t zone subnet tok lt_tok lt_id configs reply fleet_status ids_line codes code
  local out_type out_subnet out_zone instance_tags volume_tags all_capacity=yes
  local -a zones=() pools=() pool_types=() ids=()
  local -A skipped=() typed=()
  if [ -z "${region_sg[$r]:-}" ]; then
    resolve_region "$r" "${base_path##*/}"
  fi
  if [ -z "${subnets_read[$r]:-}" ]; then
    resolve_subnets "$r"
  fi
  # A pool is named by its type and its zone's default subnet (SubnetId), not by
  # AvailabilityZone. The launch template's network interface carries the security group
  # and the public address but no subnet, so the fleet has to be told where to place that
  # interface; a subnet names the zone and the default VPC the security group lives in.
  # AWS's instant-fleet examples name every pool by SubnetId, and launch templates with
  # such a network interface are launched that way by Karpenter.
  for t in "${spot_types[@]}"; do
    readarray -t zones <<<"${type_zones["$t $r"]:-}"
    for zone in "${zones[@]}"; do
      [ -n "$zone" ] || continue
      subnet=${subnet_of["$r $zone"]:-}
      if [ -z "$subnet" ]; then
        if [ -z "${skipped[$zone]:-}" ]; then
          echo "ec2: $zone has no default subnet; skipping its spot pools" >&2
          skipped[$zone]=yes
        fi
        continue
      fi
      pools+=("$t $subnet")
      if [ -z "${typed[$t]:-}" ]; then
        pool_types+=("$t")
        typed[$t]=yes
      fi
    done
  done
  if [ ${#pools[@]} -eq 0 ]; then
    echo "ec2: no spot pool in $r has a default subnet; skipping $r" >&2
    return 0
  fi
  ensure_userdata

  # The request's client token is also the box's fleet-launch tag, so a request that
  # fails without an answer can be looked up by it. The launch template's name comes
  # from the box's name and the token, and is recorded with its region before the
  # template is made, so on_exit deletes it whatever happens next.
  tok=$(new_token) || die "cannot make a client token"
  lt_tok=$(new_token) || die "cannot make a client token"
  template="ec2-fleet-$name-${tok:0:8}"
  template_region=$r
  instance_tags="{Key=Name,Value=$name},{Key=fleet,Value=ec2},{Key=fleet-class,Value=$fleet_class},{Key=fleet-max-hours,Value=$max_hours},{Key=fleet-launch,Value=$tok}"
  volume_tags="{Key=fleet,Value=ec2},{Key=Name,Value=$name}"
  # The template data holds the user-data, and so the auth key, base64-encoded as the
  # API requires. It goes to jq on stdin and to aws as a file, never on a command line.
  ltdata=$(mktemp) || die "cannot create a temp file"
  base64 -w 0 -- "$userdata" | jq -c -n --rawfile ud /dev/stdin \
    --arg ami "${region_ami[$r]}" --arg sg "${region_sg[$r]}" --argjson disk "$disk_gb" \
    --arg name "$name" --arg class "$fleet_class" --arg hours "$max_hours" --arg launch "$tok" \
    --arg cache "$cache_req" '
    {
      ImageId: $ami,
      BlockDeviceMappings: [{DeviceName: "/dev/xvda", Ebs: {VolumeSize: $disk, VolumeType: "gp3", DeleteOnTermination: true}}],
      NetworkInterfaces: [{DeviceIndex: 0, AssociatePublicIpAddress: true, Groups: [$sg]}],
      MetadataOptions: {HttpTokens: "required", HttpPutResponseHopLimit: 1, HttpEndpoint: "enabled"},
      InstanceInitiatedShutdownBehavior: "terminate",
      TagSpecifications: [
        {ResourceType: "instance", Tags: [{Key: "Name", Value: $name}, {Key: "fleet", Value: "ec2"}, {Key: "fleet-class", Value: $class}, {Key: "fleet-max-hours", Value: $hours}, {Key: "fleet-launch", Value: $launch}]},
        {ResourceType: "volume", Tags: [{Key: "fleet", Value: "ec2"}, {Key: "Name", Value: $name}]}
      ]
    }
    + (if $cache == "yes" then {IamInstanceProfile: {Name: "ec2-fleet-cache"}} else {} end)
    + {UserData: $ud}' >"$ltdata" || die "cannot write the launch template data"
  # Each call runs in a subshell that ignores HUP, INT and TERM, so aws finishes what it
  # started. A signal that arrives meanwhile is noted, and acted on once the call's
  # outcome is recorded.
  signalled=""
  set_note_traps
  fleet_status=0
  lt_id=$(trap '' HUP INT TERM; ec2_in "$r" create-launch-template --output text --query LaunchTemplate.LaunchTemplateId \
    --launch-template-name "$template" --client-token "$lt_tok" --launch-template-data "file://$ltdata" \
    --tag-specifications "ResourceType=launch-template,Tags=[{Key=fleet,Value=ec2},{Key=Name,Value=$name}]" \
    2>"$runerr") || fleet_status=$?
  set_exit_traps
  rm -f -- "$ltdata"
  ltdata=""
  if [ "$fleet_status" -ne 0 ] || [[ $lt_id != lt-* ]]; then
    cat -- "$runerr" >&2
    exit_if_signalled
    die "create-launch-template failed in $r"
  fi
  exit_if_signalled

  configs=$(printf '%s\n' "${pools[@]}" | jq -R -s -c --arg lt "$lt_id" '
    [{LaunchTemplateSpecification: {LaunchTemplateId: $lt, Version: "1"},
      Overrides: [split("\n")[] | select(length > 0) | split(" ") | {InstanceType: .[0], SubnetId: .[1]}]}]') ||
    die "cannot write the fleet's launch template configs"
  # The instance and volume tags go on the request as well as in the template: IAM reads
  # aws:RequestTag from the request, which is what the launcher's policy conditions on.
  record_effect issuing "$r" "$name" "" "$tok"
  arm_lookup "$r" "fleet-launch tag $tok" "Name=tag:Name,Values=$name" "Name=tag:fleet-launch,Values=$tok"
  signalled=""
  set_note_traps
  fleet_status=0
  reply=$(trap '' HUP INT TERM; ec2_in "$r" create-fleet --output json --type instant --client-token "$tok" \
    --target-capacity-specification TotalTargetCapacity=1,DefaultTargetCapacityType=spot \
    --spot-options AllocationStrategy=price-capacity-optimized,InstanceInterruptionBehavior=terminate \
    --launch-template-configs "$configs" \
    --tag-specifications "ResourceType=fleet,Tags=[{Key=fleet,Value=ec2},{Key=Name,Value=$name}]" \
    "ResourceType=instance,Tags=[$instance_tags]" "ResourceType=volume,Tags=[$volume_tags]" \
    2>"$runerr") || fleet_status=$?
  set_exit_traps
  if [ "$fleet_status" -ne 0 ]; then
    # The request may still have started a box: the lookup stays armed for on_exit.
    delete_template
    cat -- "$runerr" >&2
    exit_if_signalled
    die "create-fleet failed in $r"
  fi
  ids_line=$(jq -r '[.Instances[]?.InstanceIds[]?] | join(" ")' <<<"$reply") || ids_line=""
  if [ -n "$ids_line" ]; then
    # The region is recorded first, so on_exit never sees an id without its region.
    launched_region=$r
    launched=$ids_line
    disarm_lookup
    delete_template
    cat -- "$runerr" >&2
    exit_if_signalled
    read -r -a ids <<<"$ids_line"
    [ ${#ids[@]} -eq 1 ] || die "create-fleet launched ${#ids[@]} instances in $r; want one"
    id=${ids[0]}
    record_effect launched "$r" "$name" "$id" "$tok"
    out_type=$(jq -r '.Instances[0].InstanceType // .Instances[0].LaunchTemplateAndOverrides.Overrides.InstanceType // empty' <<<"$reply") || out_type=""
    out_subnet=$(jq -r '.Instances[0].LaunchTemplateAndOverrides.Overrides.SubnetId // empty' <<<"$reply") || out_subnet=""
    out_zone=${zone_of["$r $out_subnet"]:-$r}
    market_line="market spot $out_zone"
    if [ -n "$out_type" ] && [ "$out_type" != "$itype" ]; then
      market_line="$market_line $out_type"
    fi
    if ec2_in "$r" wait instance-running --instance-ids "$id"; then
      return 0
    fi
    # Never fall through to another purchase while the first box drains.
    record_effect retiring "$r" "$name" "$id" "$tok"
    ec2_in "$r" terminate-instances --instance-ids "$id" >/dev/null ||
      die "could not terminate $id; terminate it by hand"
    launched=""
    launched_region=""
    confirm_termination "$r" "$id"
    record_effect terminated "$r" "$name" "$id" "$tok"
    echo "ec2: $id did not reach running in $r; terminated it" >&2
    id=""
    market_line=""
    rm -f -- "$userdata"
    userdata=""
    return 0
  fi
  codes=$(jq -r '[.Errors[]? | .ErrorCode // "unknown"] | unique | join(" ")' <<<"$reply") || codes=""
  if [ -z "$codes" ]; then
    delete_template
    cat -- "$runerr" >&2
    exit_if_signalled
    die "create-fleet in $r launched nothing and named no error; check for a new fleet=ec2 box"
  fi
  # The answer lists every pool that failed, so nothing was launched.
  record_effect refused "$r" "$name" "" "$tok"
  disarm_lookup
  delete_template
  for code in $codes; do
    if [[ $fleet_capacity_codes != *" $code "* ]]; then
      all_capacity=no
    fi
  done
  if [ "$all_capacity" = yes ]; then
    echo "ec2: no spot capacity for ${pool_types[*]} in $r (${codes// /, })" >&2
    exit_if_signalled
    return 0
  fi
  cat -- "$runerr" >&2
  jq -r '.Errors[]? | "\(.ErrorCode // "unknown"): \(.ErrorMessage // "")"' <<<"$reply" | sort -u >&2 || :
  exit_if_signalled
  die "create-fleet failed in $r"
}

# cmd_up <class> [--type <t>] [--override-input <input> <flake-url>]... | --type <t>
# --disk <gb> [--spot] [--spot-only]: launches a box, waits for ssh on the tailnet, and
# for a class deploys its toplevel built with each input override. --type runs a class's
# box on that type instead of the class's own. --spot-only makes spot attempts only; an
# ad-hoc box implies --spot.
cmd_up() {
  local operation=""
  local class="" type="" disk="" spot=no spot_only=no timeout poll_interval
  local classes row itype disk_gb spot_req max_hours reboot_req cache_req fleet_class prefix fallbacks=""
  local known_dir deadline name="" toplevel base_path id="" market_line=""
  local boot_before boot_after switch_status failed_units
  local zone_list zone r t first ranked aregion attempt reply run_status tok
  local -a ssh_opts=() reboot_opts=() overrides=() offering=() spot_types=() spot_regions=()
  local -a cap_args=() od_regions=() zones=() attempts=() place=() profile=()
  local -A type_zones=() quota_skip=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --type)
        [ $# -ge 2 ] && [ -n "$2" ] || die "--type needs a value"
        type=$2
        shift 2
        ;;
      --disk)
        [ $# -ge 2 ] || die "--disk needs a value"
        disk=$2
        shift 2
        ;;
      --spot)
        spot=yes
        shift
        ;;
      --operation)
        [ $# -ge 2 ] && [ -n "$2" ] && [ -z "$operation" ] || die "--operation needs one ID"
        operation=$2
        shift 2
        ;;
      --spot-only)
        spot_only=yes
        shift
        ;;
      --override-input)
        [ $# -ge 3 ] && [ -n "$2" ] && [ -n "$3" ] ||
          die "--override-input needs an input and a flake URL"
        overrides+=(--override-input "$2" "$3")
        shift 3
        ;;
      --*) die "unknown flag: $1 (see: ec2 help)" ;;
      *)
        [ -z "$class" ] || die "usage: ec2 up <class> | ec2 up --type <t> --disk <gb> [--spot] [--spot-only]"
        class=$1
        shift
        ;;
    esac
  done

  if [ -n "$class" ]; then
    if [ -n "$disk" ] || [ "$spot" = yes ]; then
      die "a class takes no --disk or --spot"
    fi
  else
    if [ ${#overrides[@]} -gt 0 ]; then
      die "--override-input needs a class"
    fi
    if [ -z "$type" ] || [ -z "$disk" ]; then
      die "usage: ec2 up --type <t> --disk <gb> [--spot] [--spot-only]"
    fi
    [[ $disk =~ ^[1-9][0-9]*$ ]] || die "--disk must be a positive integer"
  fi
  timeout=${EC2_FLEET_READY_TIMEOUT:-600}
  [[ $timeout =~ ^[0-9]+$ ]] || die "EC2_FLEET_READY_TIMEOUT must be whole seconds"
  lookup_interval=${EC2_FLEET_LOOKUP_INTERVAL:-5}
  [[ $lookup_interval =~ ^[0-9]+$ ]] || die "EC2_FLEET_LOOKUP_INTERVAL must be whole seconds"
  # poll_interval is the seconds between the ssh readiness probes and between the boot id
  # reads after a reboot.
  poll_interval=${EC2_FLEET_POLL_INTERVAL:-5}
  [[ $poll_interval =~ ^[0-9]+$ ]] || die "EC2_FLEET_POLL_INTERVAL must be whole seconds"

  if [ -n "$class" ]; then
    classes=$(nix eval --json "$flake#ec2Classes") || die "cannot evaluate ec2Classes in $flake"
    row=$(jq -r --arg c "$class" '
      if has($c) then .[$c] | [.instanceType, .diskGb, (if .spot then "yes" else "no" end), .maxHours, (if .reboot then "yes" else "no" end), (if .cache then "yes" else "no" end), ((.spotFallbackTypes // []) | join(" "))] | @tsv
      else empty end' <<<"$classes") || die "cannot read the class data"
    [ -n "$row" ] || die "unknown class: $class (see: ec2 help)"
    IFS=$'\t' read -r itype disk_gb spot_req max_hours reboot_req cache_req fallbacks <<<"$row"
    # --type names the one type the box runs on, so it replaces the class's
    # spot fallback types too.
    if [ -n "$type" ]; then
      itype=$type
      fallbacks=""
    fi
    if [ "$spot_only" = yes ] && [ "$spot_req" != yes ]; then
      die "$class is not a spot class; --spot-only needs one"
    fi
    fleet_class=$class
    prefix=$class
  else
    itype=$type
    disk_gb=$disk
    spot_req=$spot
    if [ "$spot_only" = yes ]; then
      spot_req=yes
    fi
    reboot_req=no
    cache_req=no
    max_hours=24
    fleet_class=adhoc
    prefix=ec2
  fi

  if [ -n "$operation" ]; then
    [ "$spot_only" = yes ] || die "--operation requires --spot-only"
    begin_operation "$operation" launch
  fi
  load_aws_env
  load_ts_env
  known_dir=${XDG_STATE_HOME:-$HOME/.local/state}/ec2-fleet
  mkdir -p "$known_dir" || die "cannot create $known_dir"
  ssh_opts=(-o ControlMaster=no -o ControlPath=none -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=$known_dir/known_hosts")
  export NIX_SSHOPTS="${ssh_opts[*]}"

  if [ -n "$class" ]; then
    toplevel=$(nix build --no-link --print-out-paths "${overrides[@]}" "$flake#nixosConfigurations.ec2-$class.config.system.build.toplevel") ||
      die "nix build failed for ec2-$class"
    [ -n "$toplevel" ] || die "nix build printed no toplevel for ec2-$class"
  fi

  base_path=$(nix build --no-link --print-out-paths "$flake#nixosConfigurations.ec2-base.config.system.build.toplevel") ||
    die "nix build failed for ec2-base"
  [ -n "$base_path" ] || die "nix build printed no toplevel for ec2-base"

  # The zones offering each type in each region go into type_zones ("<type> <region>"):
  # the class's own type, and for a spot launch each spot fallback type. A fallback type
  # no region offers is skipped with a note. The launch must pass the warden's vCPU cap
  # with the largest of its types, each described in the first region offering it.
  for r in "${regions[@]}"; do
    zone_list=$(offered_zones "$r" "$itype") || die "cannot list the zones offering $itype in $r"
    [ -n "$zone_list" ] || continue
    offering+=("$r")
    type_zones["$itype $r"]=$zone_list
  done
  [ ${#offering[@]} -gt 0 ] || die "no region offers $itype"
  cap_args=("$itype" "${offering[0]}")
  if [ "$spot_req" = yes ]; then
    spot_types=("$itype")
    for t in $fallbacks; do
      first=""
      for r in "${regions[@]}"; do
        zone_list=$(offered_zones "$r" "$t") || die "cannot list the zones offering $t in $r"
        [ -n "$zone_list" ] || continue
        type_zones["$t $r"]=$zone_list
        first=${first:-$r}
      done
      if [ -z "$first" ]; then
        echo "ec2: no region offers the spot fallback type $t; skipping it" >&2
        continue
      fi
      spot_types+=("$t")
      cap_args+=("$t" "$first")
    done
  fi
  check_vcpu_cap "${cap_args[@]}"

  runerr=$(mktemp) || die "cannot create a temp file"

  # Spot: one instant EC2 Fleet request per region, over the regions offering any of the
  # spot types, highest spot placement score first. A region that launches no box passes
  # the launch on to the next. The region's base AMI and security group are found, or
  # built, the first time the launch reaches the region. A launch gets its name,
  # Tailscale key and user-data at its first request, and again after a box fails its
  # running wait.
  if [ "$spot_req" = yes ]; then
    for r in "${regions[@]}"; do
      for t in "${spot_types[@]}"; do
        if [ -n "${type_zones["$t $r"]:-}" ]; then
          spot_regions+=("$r")
          break
        fi
      done
    done
    ranked=$(rank_spot_regions "${spot_types[*]}" "${spot_regions[@]}") || die "cannot order the regions for spot"
    readarray -t spot_regions <<<"$ranked"
    for r in "${spot_regions[@]}"; do
      spot_fleet "$r"
      if [ -n "$id" ]; then
        break
      fi
    done
  fi

  # On-demand, unless the launch is spot only or spot launched a box: the class's own type
  # with run-instances, over the regions offering it, cheapest on-demand price first,
  # each one's zones in sorted order, placed, then its one attempt with no placement.
  if [ -z "$id" ] && [ "$spot_only" != yes ]; then
    ranked=$(rank_regions "$itype" "${offering[@]}") || die "cannot order the regions offering $itype"
    readarray -t od_regions <<<"$ranked"
    for r in "${od_regions[@]}"; do
      readarray -t zones <<<"${type_zones["$itype $r"]}"
      for zone in "${zones[@]}"; do
        attempts+=("$r $zone")
      done
      attempts+=("$r")
    done
    for attempt in "${attempts[@]}"; do
      read -r aregion zone <<<"$attempt"
      # A region where on-demand hit its quota is skipped for the rest of the walk,
      # placed and unplaced alike.
      if [ -n "${quota_skip[$aregion]:-}" ]; then
        continue
      fi
      if [ -z "${region_sg[$aregion]:-}" ]; then
        resolve_region "$aregion" "${base_path##*/}"
      fi
      ensure_userdata
      place=()
      profile=()
      if [ "$cache_req" = yes ]; then
        profile=(--iam-instance-profile Name=ec2-fleet-cache)
      fi
      if [ -n "$zone" ]; then
        place=(--placement "AvailabilityZone=$zone")
      fi
      # Each call carries a fresh client token, recorded with its region before the
      # call, so a call that fails without a known refusal can be looked up by it.
      tok=$(new_token) || die "cannot make a client token"
      arm_lookup "$aregion" "client token $tok" "Name=client-token,Values=$tok"
      # The call runs in a subshell that ignores HUP, INT and TERM, so aws keeps the box
      # it starts. A signal that arrives meanwhile is noted, and acted on below.
      signalled=""
      set_note_traps
      run_status=0
      # One attempt per call: the CLI's own retries resend a capacity refusal
      # (InsufficientInstanceCapacity) twice more under the same token, which only
      # delays the walk to the next zone or region.
      reply=$(trap '' HUP INT TERM; AWS_MAX_ATTEMPTS=1 ec2_in "$aregion" run-instances --output text --query 'Instances[0].InstanceId' \
        --image-id "${region_ami[$aregion]}" --instance-type "$itype" --count 1 \
        --block-device-mappings "DeviceName=/dev/xvda,Ebs={VolumeSize=$disk_gb,VolumeType=gp3,DeleteOnTermination=true}" \
        --network-interfaces "DeviceIndex=0,AssociatePublicIpAddress=true,Groups=${region_sg[$aregion]}" \
        --metadata-options 'HttpTokens=required,HttpPutResponseHopLimit=1,HttpEndpoint=enabled' \
        --instance-initiated-shutdown-behavior terminate \
        --client-token "$tok" \
        --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$name},{Key=fleet,Value=ec2},{Key=fleet-class,Value=$fleet_class},{Key=fleet-max-hours,Value=$max_hours}]" \
        "ResourceType=volume,Tags=[{Key=fleet,Value=ec2},{Key=Name,Value=$name}]" \
        --user-data "file://$userdata" "${place[@]}" "${profile[@]}" 2>"$runerr") || run_status=$?
      set_exit_traps
      if [ "$run_status" -eq 0 ]; then
        id=$reply
        # The region is recorded first, so on_exit never sees an id without its region.
        launched_region=$aregion
        launched=$id
        cat -- "$runerr" >&2
        exit_if_signalled
        [ -n "$id" ] || die "run-instances returned no instance id; check for a new fleet=ec2 box"
        disarm_lookup
        if ec2_in "$aregion" wait instance-running --instance-ids "$id"; then
          market_line="market on-demand"
          break
        fi
        # A box that does not reach running is terminated in its region. It is forgotten
        # as the launched box only once that terminate has returned, so a signal or
        # failure during the terminate leaves on_exit to end it. The walk goes on with a
        # fresh name, key and user-data.
        ec2_in "$aregion" terminate-instances --instance-ids "$id" >/dev/null ||
          die "could not terminate $id; terminate it by hand"
        launched=""
        launched_region=""
        echo "ec2: $id did not reach running in $aregion; terminated it" >&2
        id=""
        rm -f -- "$userdata"
        userdata=""
        continue
      fi
      # A known refusal launched nothing, so its lookup is disarmed. Any other failure
      # keeps it armed for on_exit.
      if grep -q InsufficientInstanceCapacity "$runerr"; then
        disarm_lookup
        echo "ec2: no on-demand capacity for $itype in ${zone:-$aregion}" >&2
        exit_if_signalled
        continue
      fi
      # A RequestLimitExceeded that names an availability zone is throttling of
      # that zone; one that names none is account-level and stops the launch.
      if [ -n "$zone" ] && grep -E -q 'RequestLimitExceeded.*availability zone [a-z0-9-]+' "$runerr"; then
        disarm_lookup
        echo "ec2: on-demand launch throttled in $zone" >&2
        exit_if_signalled
        continue
      fi
      # An on-demand vCPU quota refusal skips the region's on-demand attempts, and the
      # walk goes on.
      if grep -q VcpuLimitExceeded "$runerr"; then
        disarm_lookup
        echo "ec2: on-demand quota reached for $itype in $aregion; skipping its on-demand attempts there" >&2
        quota_skip[$aregion]=yes
        exit_if_signalled
        continue
      fi
      cat -- "$runerr" >&2
      exit_if_signalled
      die "run-instances failed"
    done
  fi
  rm -f -- "$runerr"
  runerr=""
  if [ -z "$id" ]; then
    if [ "$spot_only" = yes ]; then
      if [ -n "$fallbacks" ]; then
        die "no region could launch $itype or its fallback types ($fallbacks) as spot; nothing was launched"
      fi
      die "no region could launch $itype as spot; nothing was launched"
    fi
    die "no region could launch $itype; nothing was launched"
  fi
  rm -f -- "$userdata"
  userdata=""
  echo "$market_line"

  deadline=$(($(date +%s) + timeout))
  until ssh "${ssh_opts[@]}" "joshsymonds@$name" true 2>/dev/null; do
    [ "$(date +%s)" -lt "$deadline" ] || die "ssh to $name did not answer within ${timeout}s"
    sleep "$poll_interval"
  done

  if [ -n "$class" ]; then
    nix copy --no-check-sigs --substitute-on-destination --to "ssh-ng://joshsymonds@$name" "$toplevel" ||
      die "nix copy to $name failed"
    ssh "${ssh_opts[@]}" "joshsymonds@$name" sudo nix-env -p /nix/var/nix/profiles/system --set "$toplevel" ||
      die "setting the system profile on $name failed"
    if [ "$reboot_req" = yes ]; then
      # Every call on the reboot path is bounded: a connection that never
      # answers or goes silent ends the call instead of hanging the launch.
      reboot_opts=("${ssh_opts[@]}" -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=3)
      boot_before=$(ssh "${reboot_opts[@]}" "joshsymonds@$name" cat /proc/sys/kernel/random/boot_id) ||
        die "reading the boot id of $name failed"
      [ -n "$boot_before" ] || die "$name reported no boot id before the reboot"
      ssh "${reboot_opts[@]}" "joshsymonds@$name" sudo "$toplevel/bin/switch-to-configuration" boot ||
        die "switching $name to $toplevel for boot failed"
      deadline=$(($(date +%s) + timeout))
      # The exit status of the reboot request is not checked: the connection
      # drops as the box goes down. The new boot id is the evidence.
      ssh "${reboot_opts[@]}" "joshsymonds@$name" sudo systemctl reboot || :
      until boot_after=$(ssh "${reboot_opts[@]}" "joshsymonds@$name" cat /proc/sys/kernel/random/boot_id 2>/dev/null) &&
        [ -n "$boot_after" ] && [ "$boot_after" != "$boot_before" ]; do
        [ "$(date +%s)" -lt "$deadline" ] || die "$name did not report a new boot id within ${timeout}s"
        sleep "$poll_interval"
      done
    else
      switch_status=0
      ssh "${ssh_opts[@]}" "joshsymonds@$name" sudo "$toplevel/bin/switch-to-configuration" switch || switch_status=$?
      if [ "$switch_status" -ne 0 ]; then
        # Exit 4 comes after the whole switch. On a cache class, when the cache
        # mount is the only failed unit, the box stays up with a cold cache.
        [ "$switch_status" -eq 4 ] && [ "$cache_req" = yes ] ||
          die "switching $name to $toplevel failed"
        failed_units=$(ssh "${ssh_opts[@]}" "joshsymonds@$name" systemctl list-units --state=failed --plain --no-legend --no-pager) ||
          die "listing the failed units of $name failed"
        [ "$(printf '%s\n' "$failed_units" | cut -d ' ' -f 1)" = ec2-s3-cache.service ] ||
          die "switching $name to $toplevel failed"
        echo "ec2: the cache mount of $name failed; $name is up with a cold cache" >&2
      fi
    fi
  fi

  record_effect ready "$launched_region" "$name" "$id" ""
  launched=""
  launched_region=""
  echo "$name ready"
}

cmd_help() {
  local classes
  classes=$(nix eval --json "$flake#ec2Classes")
  cat <<'USAGE'
ec2 - launch, list, and terminate fleet boxes in us-west-2 and eu-west-1

Usage:
  ec2 up <class> [--type <t>]             start a box of a class, on type t with --type
  ec2 up --type <t> --disk <gb> [--spot]  start an ad-hoc box
  ec2 up <class> --spot-only --operation <id>  claim a single-use launch ID
  ec2 down <name> --operation <id> <region> <instance-id>  retire only this instance
  ec2 operation <id>                      read operation JSON for reconciliation
  ec2 ls                                  list pending and running fleet boxes
  ec2 down <name>                         terminate a fleet box
  ec2 console <name>                      print a fleet box's serial console
  ec2 help                                show this help

Flags:
  --type <t>    EC2 instance type for an ad-hoc box; for a class, the type its
                box runs on in place of the class's own
  --disk <gb>   root volume size in GB for an ad-hoc box
  --spot        request spot capacity for an ad-hoc box
  --spot-only   make spot attempts only, with no on-demand fallback; an ad-hoc
                box implies --spot, and a class must be a spot class
  --override-input <input> <flake-url>
                build a class box's toplevel with a flake input overridden;
                repeat the flag for each input (classes only)

Spot: a spot launch makes one EC2 Fleet request (type instant, allocation
price-capacity-optimized) for one box in each region in turn, offering the
type and a class's spot fallback types in every zone of the region that offers
them. Regions go in AWS spot placement score order, a tie to the cheaper spot
price. A region with no spot capacity in any of its pools passes the launch to
the next. Without --spot-only, a launch no region could place as spot goes on
to on-demand with the class's own type, cheapest region first, zone by zone.

Self-termination: a box powers off and terminates when it has been idle past
its idleMinutes (default 60) or up past its maxHours (default 24). A box counts
as busy while an ssh session is open, the 1-minute load average is at least
1.0, or its busyCommand exits 0.

Warden: terminates fleet boxes, newest first, while fleet boxes total more than
128 vCPU, and any fleet box up past fleet-max-hours (default 24).
`ec2 up` refuses a launch that would pass the 128 vCPU cap.

Heartbeat: the idle guard writes `ec2-fleet-heartbeat <epoch>` to the serial
console every 30 seconds. The warden terminates a running box at least 15
minutes up whose newest heartbeat is over 15 minutes old, so stopping or
crashing the guard ends the box. The guard powers off a box unreachable
(tailnet, sshd) or unable to start work (a user.slice unit) for 30 minutes.
`ec2 console <name>` prints a box's serial console and works for up to an hour
after the box ends.

USAGE
  printf 'Classes (from %s):\n' "$flake"
  jq -r 'to_entries[] | "  \(.key)  \(.value.instanceType)\(if (.value.spotFallbackTypes // []) == [] then "" else " (spot fallback \(.value.spotFallbackTypes | join(", ")))" end)  disk \(.value.diskGb) GB  spot \(if .value.spot then "yes" else "no" end)  idle \(.value.idleMinutes) min  max \(.value.maxHours) h"' <<<"$classes"
}

# An interrupt exits nonzero, so on_exit terminates a launched instance.
set_exit_traps
trap on_exit EXIT

case "${1:-help}" in
  help) cmd_help ;;
  ls) cmd_ls ;;
  operation)
    [ $# -eq 2 ] || die "usage: ec2 operation <id>"
    operation_path "$2"
    cat -- "$operation_dir/record"
    ;;
  down) cmd_down "${@:2}" ;;
  console) cmd_console "${@:2}" ;;
  up) cmd_up "${@:2}" ;;
  *) die "unknown command: $1 (see: ec2 help)" ;;
esac
