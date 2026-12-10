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
# the auth key until run-instances reads it; runerr is the temp file holding the
# stderr of run-instances. client_token is the --client-token of the run-instances
# call that failed without a known refusal, and client_region the region it ran in;
# lookup_interval is the seconds between the lookups for that token.
launched=""
launched_region=""
userdata=""
runerr=""
client_token=""
client_region=""
lookup_interval=""
# signalled is the exit status of a HUP, INT or TERM noted while run-instances runs.
signalled=""
# base_ami is the AMI ensure_base_ami found or built; region_ami and region_sg
# hold each region's base AMI and security group once the walk reaches it.
base_ami=""
declare -A region_ami=() region_sg=()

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

# region_spot_price <type> <region>: prints the lowest current spot $/hr among the
# region's offering zones, from region_zones. Fails when any zone's price cannot
# be read.
region_spot_price() {
  local itype=$1 r=$2 zone p
  local -a zones=() prices=()
  readarray -t zones <<<"${region_zones[$r]}"
  for zone in "${zones[@]}"; do
    p=$(spot_price "$r" "$itype" "$zone") || return 1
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

# rank_spot_regions <type> <region>...: prints the regions highest spot placement
# score first, from one score lookup in us-west-2. A score tie goes to the region
# with the lower spot price, read only for the tied regions; a price tie keeps the
# order given. A failed or incomplete score lookup, or an unreadable price, warns
# once on stderr and prints the regions in the order given.
rank_spot_regions() {
  local itype=$1 r s p scores
  local -a scored=() keyed=()
  local -A count=()
  shift
  [ $# -gt 1 ] || {
    printf '%s\n' "$@"
    return 0
  }
  scores=$(ec2_in us-west-2 get-spot-placement-scores --output json \
    --region-names "$@" --instance-types "$itype" --target-capacity 1) || scores=
  for r in "$@"; do
    s=$(jq -r --arg r "$r" '[.SpotPlacementScores[] | select(.Region == $r) | .Score | numbers] | first // empty' <<<"$scores") || s=
    [[ $s =~ ^[0-9]+$ ]] || {
      echo "ec2: cannot rank regions by spot placement score for $itype; trying them in fixed order" >&2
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
      p=$(region_spot_price "$itype" "$r") || p=
      [[ $p =~ ^[0-9]+(\.[0-9]+)?$ ]] || {
        echo "ec2: cannot break the spot score tie for $itype by price; trying them in fixed order" >&2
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

cmd_down() {
  local name region described ids matches=""
  [ $# -eq 1 ] || die "usage: ec2 down <name>"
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
  ec2_in "$region" terminate-instances --instance-ids "$ids" >/dev/null
  echo "terminating $ids ($name)"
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

# lookup_client_token <region> <token>: finds the instances run-instances started
# under the client token in the region and terminates them. A failed call may
# still be landing its box, so it looks up to six times, lookup_interval seconds
# apart, and stops at the first match.
lookup_client_token() {
  local r=$1 tok=$2 i described ids
  local -a found=()
  for i in 1 2 3 4 5 6; do
    described=$(ec2_in "$r" describe-instances --output json --filters "Name=client-token,Values=$tok") || described=
    ids=$(jq -r '[.Reservations[].Instances[] | select(.State.Name != "terminated") | .InstanceId] | join(" ")' <<<"$described") || ids=
    if [ -n "$ids" ]; then
      read -r -a found <<<"$ids"
      if ec2_in "$r" terminate-instances --instance-ids "${found[@]}" >/dev/null; then
        echo "ec2: terminating ${found[*]}, started under client token $tok in $r" >&2 || :
      else
        echo "ec2: could not terminate ${found[*]}; terminate it by hand" >&2 || :
      fi
      return
    fi
    if [ "$i" -lt 6 ]; then
      sleep "$lookup_interval"
    fi
  done
  echo "ec2: no instance was found for client token $tok in $r; check for a new fleet=ec2 box" >&2 || :
}

# on_exit: when the launcher exits nonzero after run-instances, terminates the
# launched instance, or looks up the box of a failed run-instances call by its
# client token, and removes the auth-key temp file.
on_exit() {
  local status=$?
  if [ "$status" -ne 0 ] && [ -n "$launched" ]; then
    # A closed stderr must not stop the terminate.
    echo "ec2: launch failed; terminating $launched" >&2 || :
    if ! ec2_in "$launched_region" terminate-instances --instance-ids "$launched" >/dev/null; then
      echo "ec2: could not terminate $launched; terminate it by hand" >&2 || :
    fi
  elif [ "$status" -ne 0 ] && [ -n "$client_token" ]; then
    lookup_client_token "$client_region" "$client_token"
  fi
  if [ -n "$userdata" ]; then
    rm -f -- "$userdata"
  fi
  if [ -n "$runerr" ]; then
    rm -f -- "$runerr"
  fi
}

# set_note_traps: while run-instances runs, HUP, INT and TERM only note the signal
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

# exit_if_signalled: exits with the status of a signal noted during run-instances.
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

# check_vcpu_cap <type> <region>: dies when a box of the type, launched in the region,
# would take the fleet past the warden's vCPU cap. The fleet is every fleet box in a
# live state in each region, counted as cores times threads as the warden counts it.
# The type's default vCPU count is read in the region.
check_vcpu_cap() {
  local itype=$1 region=$2 described box r vcpu fleet=0
  described=$(ec2_in "$region" describe-instance-types --output json --instance-types "$itype") ||
    die "cannot describe $itype in $region"
  box=$(jq -r '.InstanceTypes[0].VCpuInfo.DefaultVCpus' <<<"$described") &&
    [[ $box =~ ^[1-9][0-9]*$ ]] || die "cannot read the vCPU count of $itype in $region"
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

# cmd_up <class> [--type <t>] [--override-input <input> <flake-url>]... | --type <t>
# --disk <gb> [--spot] [--spot-only]: launches a box, waits for ssh on the tailnet, and
# for a class deploys its toplevel built with each input override. --type runs a class's
# box on that type instead of the class's own. --spot-only makes spot attempts only; an
# ad-hoc box implies --spot.
cmd_up() {
  local class="" type="" disk="" spot=no spot_only=no timeout
  local classes row itype disk_gb spot_req max_hours reboot_req cache_req fleet_class prefix fallbacks=""
  local atype
  local known_dir deadline suffix name toplevel base_path id=""
  local boot_before boot_after switch_status failed_units
  local zone_list zone r kind aregion attempt reply run_status market_line
  local -a ssh_opts=() reboot_opts=() zones=() attempts=() spot_attempts=() od_attempts=()
  local -a place=() market=() overrides=()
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

  # The walk runs over the regions in order. A spot launch tries the regions
  # offering the type in spot placement score order, each one's zones in sorted
  # order, as spot; then, for a class with spot fallback types, the same for each
  # fallback type in the class's order. Then, for every launch, the regions
  # offering the type are ranked by on-demand price, cheapest first, and each one's
  # zones as on-demand, placed, then its one on-demand attempt with no placement.
  # On-demand runs the class's own type only. A region offering no zone for a type
  # gets no attempt of it, and a fallback type no region offers is skipped with a
  # note. A spot-only launch makes the spot attempts alone.
  local ranked spot_ranked fallback
  local -a offering=() od_regions=() spot_regions=() fb_offering=()
  local -A region_zones=() quota_skip=() fb_zones=() cap_checked=()
  for r in "${regions[@]}"; do
    zone_list=$(offered_zones "$r" "$itype") || die "cannot list the zones offering $itype in $r"
    [ -n "$zone_list" ] || continue
    offering+=("$r")
    region_zones[$r]=$zone_list
  done
  [ ${#offering[@]} -gt 0 ] || die "no region offers $itype"
  check_vcpu_cap "$itype" "${offering[0]}"
  cap_checked[$itype]=yes
  if [ "$spot_req" = yes ]; then
    spot_ranked=$(rank_spot_regions "$itype" "${offering[@]}") || die "cannot order the regions offering $itype for spot"
    readarray -t spot_regions <<<"$spot_ranked"
    for r in "${spot_regions[@]}"; do
      readarray -t zones <<<"${region_zones[$r]}"
      for zone in "${zones[@]}"; do
        spot_attempts+=("spot $itype $r $zone")
      done
    done
    for fallback in $fallbacks; do
      fb_offering=()
      fb_zones=()
      for r in "${regions[@]}"; do
        zone_list=$(offered_zones "$r" "$fallback") || die "cannot list the zones offering $fallback in $r"
        [ -n "$zone_list" ] || continue
        fb_offering+=("$r")
        fb_zones[$r]=$zone_list
      done
      if [ ${#fb_offering[@]} -eq 0 ]; then
        echo "ec2: no region offers the spot fallback type $fallback; skipping it" >&2
        continue
      fi
      spot_ranked=$(rank_spot_regions "$fallback" "${fb_offering[@]}") ||
        die "cannot order the regions offering $fallback for spot"
      readarray -t spot_regions <<<"$spot_ranked"
      for r in "${spot_regions[@]}"; do
        readarray -t zones <<<"${fb_zones[$r]}"
        for zone in "${zones[@]}"; do
          spot_attempts+=("spot $fallback $r $zone")
        done
      done
    done
  fi
  if [ "$spot_only" != yes ]; then
    ranked=$(rank_regions "$itype" "${offering[@]}") || die "cannot order the regions offering $itype"
    readarray -t od_regions <<<"$ranked"
    for r in "${od_regions[@]}"; do
      readarray -t zones <<<"${region_zones[$r]}"
      for zone in "${zones[@]}"; do
        od_attempts+=("on-demand $itype $r $zone")
      done
      od_attempts+=("on-demand $itype $r")
    done
  fi
  attempts=("${spot_attempts[@]}" "${od_attempts[@]}")

  runerr=$(mktemp) || die "cannot create a temp file"
  for attempt in "${attempts[@]}"; do
    read -r kind atype aregion zone <<<"$attempt"
    # A market that hit its quota in a region is skipped there for the rest of
    # the walk, placed and unplaced alike.
    if [ -n "${quota_skip[$kind:$aregion]:-}" ]; then
      continue
    fi
    # A spot fallback type passes the warden's vCPU cap before its first attempt.
    if [ -z "${cap_checked[$atype]:-}" ]; then
      check_vcpu_cap "$atype" "$aregion"
      cap_checked[$atype]=yes
    fi
    # The region's base AMI and security group are found, or built, the first time
    # the walk reaches the region. A launch gets its name, Tailscale key and
    # user-data when it has none: at the first region, and again after a box fails
    # its running wait.
    if [ -z "${region_sg[$aregion]:-}" ]; then
      resolve_region "$aregion" "${base_path##*/}"
    fi
    if [ -z "$userdata" ]; then
      suffix=$(shuf -r -n 3 -e {a..z} {0..9} | tr -d '\n') || die "cannot pick a random name"
      name="$prefix-$suffix"
      create_userdata "$name"
    fi
    place=()
    market=()
    profile=()
    if [ "$cache_req" = yes ]; then
      profile=(--iam-instance-profile Name=ec2-fleet-cache)
    fi
    if [ -n "$zone" ]; then
      place=(--placement "AvailabilityZone=$zone")
    fi
    if [ "$kind" = spot ]; then
      market=(--instance-market-options 'MarketType=spot,SpotOptions={SpotInstanceType=one-time,InstanceInterruptionBehavior=terminate}')
      market_line="market spot $zone"
      if [ "$atype" != "$itype" ]; then
        market_line="$market_line $atype"
      fi
    else
      market_line="market on-demand"
    fi
    # Each call carries a fresh client token, recorded with its region before the
    # call, so a call that fails without a known refusal can be looked up by it.
    client_token=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n') || die "cannot make a client token"
    client_region=$aregion
    # The call runs in a subshell that ignores HUP, INT and TERM, so aws keeps the box
    # it starts. A signal that arrives meanwhile is noted, and acted on below.
    signalled=""
    set_note_traps
    run_status=0
    # One attempt per call: the CLI's own retries resend a capacity refusal
    # (InsufficientInstanceCapacity) twice more under the same token, which only
    # delays the walk to the next zone, type or region.
    reply=$(trap '' HUP INT TERM; AWS_MAX_ATTEMPTS=1 ec2_in "$aregion" run-instances --output text --query 'Instances[0].InstanceId' \
      --image-id "${region_ami[$aregion]}" --instance-type "$atype" --count 1 \
      --block-device-mappings "DeviceName=/dev/xvda,Ebs={VolumeSize=$disk_gb,VolumeType=gp3,DeleteOnTermination=true}" \
      --network-interfaces "DeviceIndex=0,AssociatePublicIpAddress=true,Groups=${region_sg[$aregion]}" \
      --metadata-options 'HttpTokens=required,HttpPutResponseHopLimit=1,HttpEndpoint=enabled' \
      --instance-initiated-shutdown-behavior terminate \
      --client-token "$client_token" \
      --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$name},{Key=fleet,Value=ec2},{Key=fleet-class,Value=$fleet_class},{Key=fleet-max-hours,Value=$max_hours}]" \
        "ResourceType=volume,Tags=[{Key=fleet,Value=ec2},{Key=Name,Value=$name}]" \
      --user-data "file://$userdata" "${place[@]}" "${market[@]}" "${profile[@]}" 2>"$runerr") || run_status=$?
    set_exit_traps
    if [ "$run_status" -eq 0 ]; then
      id=$reply
      # The region is recorded first, so on_exit never sees an id without its region.
      launched_region=$aregion
      launched=$id
      cat -- "$runerr" >&2
      exit_if_signalled
      [ -n "$id" ] || die "run-instances returned no instance id; check for a new fleet=ec2 box"
      client_token=""
      client_region=""
      if ec2_in "$aregion" wait instance-running --instance-ids "$id"; then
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
    # A known refusal launched nothing, so its client token is cleared. Any other
    # failure keeps the token for on_exit to look up.
    if grep -q InsufficientInstanceCapacity "$runerr"; then
      client_token=""
      client_region=""
      echo "ec2: no $kind capacity for $atype in ${zone:-$aregion}" >&2
      exit_if_signalled
      continue
    fi
    # A RequestLimitExceeded that names an availability zone is throttling of
    # that zone; one that names none is account-level and stops the launch.
    if [ -n "$zone" ] && grep -E -q 'RequestLimitExceeded.*availability zone [a-z0-9-]+' "$runerr"; then
      client_token=""
      client_region=""
      echo "ec2: $kind launch throttled in $zone" >&2
      exit_if_signalled
      continue
    fi
    # A spot or on-demand quota refusal names the market's quota; the market's
    # attempts in this region are skipped, and the walk goes on.
    if grep -q -E 'MaxSpotInstanceCountExceeded|VcpuLimitExceeded' "$runerr"; then
      client_token=""
      client_region=""
      echo "ec2: $kind quota reached for $atype in $aregion; skipping its $kind attempts there" >&2
      quota_skip[$kind:$aregion]=yes
      exit_if_signalled
      continue
    fi
    cat -- "$runerr" >&2
    exit_if_signalled
    die "run-instances failed"
  done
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
    sleep 5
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
        sleep 5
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
  down) cmd_down "${@:2}" ;;
  console) cmd_console "${@:2}" ;;
  up) cmd_up "${@:2}" ;;
  *) die "unknown command: $1 (see: ec2 help)" ;;
esac
