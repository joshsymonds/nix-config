#!/usr/bin/env bash
# Stubbed test for the ec2 launcher. Usage: test.sh <path-to-ec2-binary>.
# The launcher runs with stub aws, nix, coldsnap, curl and ssh on PATH; each stub
# appends its argv to $STUB_LOG. coldsnap runs only in a case where an image
# rebuild is expected. No network access is made.
set -uo pipefail

EC2=$1
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
STUB_LOG="$work/calls.log"
STUB_REGION_LOG="$work/regions.log"
STUB_FIXTURES="$work/fixtures"
OUT="$work/stdout"
ERR="$work/stderr"
ENV_FILE="$work/aws.env"
TS_ENV_FILE="$work/ts.env"
SECRET="SECRET-STUB-VALUE-7f3a9c"
TS_SECRET="TS-SECRET-STUB-3c8d"
TOKEN="TOKEN-STUB-4b1e"
AUTHKEY="tskey-auth-STUB-AUTHKEY-9e2b"
BODY='{"capabilities":{"devices":{"create":{"reusable":false,"ephemeral":true,"preauthorized":true,"tags":["tag:ec2"]}}},"expirySeconds":600}'
export STUB_LOG STUB_REGION_LOG STUB_FIXTURES
export PATH="$work/bin:$PATH"
export EC2_FLEET_FLAKE=/fixture/flake
export EC2_FLEET_LOOKUP_INTERVAL=0
export EC2_FLEET_POLL_INTERVAL=0
export XDG_STATE_HOME="$work/state"
export TMPDIR="$work/tmp"
# The region is named only by the launcher's own calls, so a call that forgets
# its region finds none here.
unset AWS_REGION AWS_DEFAULT_REGION
mkdir -p "$work/bin" "$STUB_FIXTURES/eu-west-1" "$TMPDIR"
: >"$STUB_LOG"
: >"$STUB_REGION_LOG"

failures=0
STATUS=0
hold_step=
hold_signal=
signal_group=
expect_rebuild=no
expect_template_left=no

fail() {
  echo "FAIL: $*" >&2
  failures=$((failures + 1))
}

# write_stub <name> reads the stub body from stdin and prefixes it with a
# line that logs the tool name and argv to $STUB_LOG, and with the hold function.
# hold <step> does nothing without a hold-<step> fixture. With one, it tells the test
# the step is running, by a line to the reached FIFO, and waits for the test's
# release line on the release FIFO, so a signal can arrive while the step runs.
write_stub() {
  local name=$1
  {
    echo '#!/bin/sh'
    echo "printf '%s %s\\n' '$name' \"\$*\" >> \"\$STUB_LOG\""
    cat <<'HOLD'
hold() {
  [ -e "$STUB_FIXTURES/hold-$1" ] || return 0
  echo "$1" >"$STUB_FIXTURES/reached"
  read -r _ <"$STUB_FIXTURES/release"
}
HOLD
    cat
  } >"$work/bin/$name"
  chmod +x "$work/bin/$name"
}

write_stub aws <<'AWSSTUB'
[ -n "${AWS_ACCESS_KEY_ID:-}" ] && [ -n "${AWS_SECRET_ACCESS_KEY:-}" ] || {
  echo "stub aws: no credentials in environment" >&2
  exit 1
}
[ -e "$STUB_FIXTURES/fail-$1-$2" ] && {
  echo "An error occurred (AccessDenied) when calling $2" >&2
  exit 255
}
if [ "$1" = pricing ]; then
  itype= region=
  for a in "$@"; do
    case "$a" in
      *Field=instanceType,Value=*) itype=${a##*Value=} ;;
      *Field=regionCode,Value=*) region=${a##*Value=} ;;
    esac
  done
  [ -e "$STUB_FIXTURES/fail-$region-$1-$2" ] && {
    echo "An error occurred (AccessDenied) when calling $2 in $region" >&2
    exit 255
  }
  # A price is read from the directory of the region its regionCode names.
  case "$region" in
    us-west-2) rdir=$STUB_FIXTURES ;;
    eu-west-1) rdir=$STUB_FIXTURES/eu-west-1 ;;
    *)
      echo "stub aws: pricing call with no fleet regionCode: $*" >&2
      exit 1
      ;;
  esac
  cat "$rdir/pricing-$itype.json"
  exit 0
fi
[ "$1" = ec2 ] || {
  echo "stub aws: unexpected service $1" >&2
  exit 1
}
# An ec2 call names its fleet region through AWS_REGION. Each region reads its
# own fixtures: us-west-2 the top of $STUB_FIXTURES, eu-west-1 its subdirectory.
case "${AWS_REGION:-}" in
  us-west-2) rdir=$STUB_FIXTURES ;;
  eu-west-1) rdir=$STUB_FIXTURES/eu-west-1 ;;
  *)
    echo "stub aws: ec2 call with no fleet region (AWS_REGION=${AWS_REGION:-unset}): $*" >&2
    exit 1
    ;;
esac
[ -e "$STUB_FIXTURES/fail-$AWS_REGION-$1-$2" ] && {
  echo "An error occurred (AccessDenied) when calling $2 in $AWS_REGION" >&2
  exit 255
}
printf '%s %s\n' "$AWS_REGION" "$*" >>"$STUB_REGION_LOG"
case "$2" in
  describe-instances)
    if [ "$3" = --instance-ids ]; then
      state=shutting-down
      if [ ! -e "$STUB_FIXTURES/still-draining" ] && grep -Fxq "$4" "$STUB_FIXTURES/terminated"; then
        state=terminated
      fi
      printf '{"Reservations":[{"Instances":[{"InstanceId":"%s","State":{"Name":"%s"}}]}]}\n' "$4" "$state"
      exit 0
    fi
    # A client-token filter answers only with the boxes recorded under that token
    # in this region, and a fleet-launch tag filter only with the boxes recorded
    # under that tag; any other describe answers with the fixture fleet.
    token=
    launch=
    for a in "$@"; do
      case "$a" in
        Name=client-token,Values=*) token=${a#Name=client-token,Values=} ;;
        Name=tag:fleet-launch,Values=*) launch=${a#Name=tag:fleet-launch,Values=} ;;
      esac
    done
    if [ -n "$token" ]; then
      if [ -e "$rdir/by-token/$token.json" ]; then
        cat "$rdir/by-token/$token.json"
      else
        echo '{"Reservations":[]}'
      fi
    elif [ -n "$launch" ]; then
      if [ -e "$rdir/by-launch/$launch.json" ]; then
        cat "$rdir/by-launch/$launch.json"
      else
        echo '{"Reservations":[]}'
      fi
    else
      cat "$rdir/instances.json"
    fi
    ;;
  describe-instance-types)
    # The type's default vCPU count comes from its fixture, the same in both regions.
    prev=
    itype=
    for a in "$@"; do
      if [ "$prev" = --instance-types ]; then itype=$a; fi
      prev=$a
    done
    cat "$STUB_FIXTURES/instance-types-$itype.json"
    ;;
  describe-spot-price-history)
    # Each named type's history is its spot-<type> fixture in the region, each entry
    # marked with its type.
    types=
    in_types=no
    for a in "$@"; do
      case "$a" in
        --instance-types)
          in_types=yes
          continue
          ;;
        --*) in_types=no ;;
      esac
      if [ "$in_types" = yes ]; then types="$types $a"; fi
    done
    for t in $types; do
      [ -e "$rdir/spot-$t.json" ] || {
        echo "stub aws: no spot price fixture for $t" >&2
        exit 1
      }
    done
    for t in $types; do
      jq -c --arg t "$t" '.SpotPriceHistory[] | .InstanceType //= $t' "$rdir/spot-$t.json"
    done | jq -s '{SpotPriceHistory: .}'
    ;;
  describe-instance-type-offerings)
    itype=
    for a in "$@"; do
      case "$a" in
        Name=instance-type,Values=*) itype=${a##*Values=} ;;
      esac
    done
    cat "$rdir/offerings-$itype.json"
    ;;
  get-spot-placement-scores)
    # The answer is the scores-<types> fixture, the types joined by +.
    key=
    in_types=no
    for a in "$@"; do
      case "$a" in
        --instance-types)
          in_types=yes
          continue
          ;;
        --*) in_types=no ;;
      esac
      if [ "$in_types" = yes ]; then key="${key:+$key+}$a"; fi
    done
    cat "$rdir/scores-$key.json"
    ;;
  describe-subnets) cat "$rdir/subnets.json" ;;
  create-launch-template)
    hold create-launch-template
    prev=
    lt_name=
    data=
    for a in "$@"; do
      if [ "$prev" = --launch-template-name ]; then lt_name=$a; fi
      if [ "$prev" = --launch-template-data ]; then data=${a#file://}; fi
      prev=$a
    done
    # The template's user-data, decoded, is kept as user-data.<launch call number>.seen
    # (run-instances and create-launch-template calls counted together); user-data.seen
    # holds the latest copy. lt-data.log gets one line per call: the region, the
    # template name and the template data without its user-data.
    n=$(grep -c -E '^aws ec2 (run-instances|create-launch-template) ' "$STUB_LOG")
    jq -r .UserData "$data" | base64 -d >"$STUB_FIXTURES/user-data.$n.seen" || exit 1
    cp "$STUB_FIXTURES/user-data.$n.seen" "$STUB_FIXTURES/user-data.seen" || exit 1
    stat -c %a "$data" >"$STUB_FIXTURES/user-data.mode"
    printf '%s %s %s\n' "$AWS_REGION" "$lt_name" "$(jq -c 'del(.UserData)' "$data")" >>"$STUB_FIXTURES/lt-data.log"
    mkdir -p "$rdir/templates" || exit 1
    : >"$rdir/templates/$lt_name"
    # lt-timeout makes the call fail after the template was made.
    if [ -e "$rdir/lt-timeout" ]; then
      echo "An error occurred (RequestTimeout) when calling the CreateLaunchTemplate operation: Request timed out." >&2
      exit 255
    fi
    case "$AWS_REGION" in
      us-west-2) echo lt-0oregon000000001 ;;
      eu-west-1) echo lt-0ireland00000001 ;;
    esac
    ;;
  delete-launch-template)
    prev=
    lt_name=
    for a in "$@"; do
      if [ "$prev" = --launch-template-name ]; then lt_name=$a; fi
      prev=$a
    done
    if [ ! -e "$rdir/templates/$lt_name" ]; then
      echo "An error occurred (InvalidLaunchTemplateName.NotFoundException) when calling the DeleteLaunchTemplate operation: At least one of the launch templates specified in the request does not exist." >&2
      exit 254
    fi
    rm -f "$rdir/templates/$lt_name"
    echo '{"LaunchTemplate":{}}'
    ;;
  create-fleet)
    hold create-fleet
    prev=
    tok=
    configs=
    for a in "$@"; do
      if [ "$prev" = --client-token ]; then tok=$a; fi
      if [ "$prev" = --launch-template-configs ]; then configs=$a; fi
      prev=$a
    done
    if [ -n "${CHECK_OPERATION:-}" ]; then
      jq -e --arg token "$tok" --arg region "$AWS_REGION"         '.events[-1] | .phase == "issuing" and .region == $region and .token == $token'         "$XDG_STATE_HOME/ec2-fleet/operations/$CHECK_OPERATION/record" >/dev/null || exit 1
    fi
    # fleet-fail refuses the request outright with an error that is not a capacity
    # one. fleet-timeout and fleet-empty start a box recorded under the request's
    # token in the region's by-launch directory, so a fleet-launch tag lookup sees it
    # there only; fleet-timeout then times out, and fleet-empty answers with no
    # instance and no error.
    if [ -e "$rdir/fleet-fail" ]; then
      echo "An error occurred (UnsupportedOperation) when calling the CreateFleet operation: injected failure." >&2
      exit 254
    fi
    if [ -e "$rdir/fleet-timeout" ] || [ -e "$rdir/fleet-empty" ]; then
      mkdir -p "$rdir/by-launch" || exit 1
      printf '%s\n' '{"Reservations":[{"Instances":[{"InstanceId":"i-0launched00000001","State":{"Name":"pending"},"Tags":[]}]}]}' >"$rdir/by-launch/$tok.json" || exit 1
      if [ -e "$rdir/fleet-empty" ]; then
        echo '{"FleetId":"fleet-0stub000000001","Errors":[],"Instances":[]}'
        exit 0
      fi
      echo "An error occurred (RequestTimeout) when calling the CreateFleet operation: Request timed out." >&2
      exit 255
    fi
    # fleet-errors holds error codes, one per line, that the answer lists for the first
    # pool. With fleet-errors alone nothing launches. Otherwise a box launches, in the
    # pool fleet-pick names ("<type> <subnet>"), or in the first pool; fleet-two makes
    # it two boxes.
    errors='[]'
    if [ -e "$rdir/fleet-errors" ]; then
      errors=$(jq -R -s -c --argjson c "$configs" '[split("\n")[] | select(length > 0) | {LaunchTemplateAndOverrides: {LaunchTemplateSpecification: $c[0].LaunchTemplateSpecification, Overrides: $c[0].Overrides[0]}, Lifecycle: "spot", ErrorCode: ., ErrorMessage: ("injected " + .)}]' "$rdir/fleet-errors") || exit 1
      if [ ! -e "$rdir/fleet-pick" ]; then
        printf '{"FleetId":"fleet-0stub000000001","Errors":%s,"Instances":[]}\n' "$errors"
        exit 0
      fi
    fi
    pick=$(cat "$rdir/fleet-pick" 2>/dev/null)
    ids='["i-0launched00000001"]'
    if [ -e "$rdir/fleet-two" ]; then ids='["i-0launched00000001","i-0launched00000002"]'; fi
    # warn-create-fleet makes a launch also write a warning to stderr.
    [ -e "$STUB_FIXTURES/warn-create-fleet" ] && echo "stub aws: a warning from create-fleet" >&2
    jq -c -n --argjson c "$configs" --arg pick "$pick" --argjson e "$errors" --argjson ids "$ids" '
      ($c[0].Overrides | if $pick == "" then .[0] else map(select("\(.InstanceType) \(.SubnetId)" == $pick))[0] end) as $o
      | {FleetId: "fleet-0stub000000001", Errors: $e,
         Instances: [{LaunchTemplateAndOverrides: {LaunchTemplateSpecification: $c[0].LaunchTemplateSpecification, Overrides: $o},
                      Lifecycle: "spot", InstanceIds: $ids, InstanceType: $o.InstanceType, Platform: "Linux/UNIX"}]}'
    ;;
  describe-images)
    if [ -e "$rdir/registered" ]; then
      cat "$rdir/images-after-register.json"
    else
      cat "$rdir/images.json"
    fi
    ;;
  describe-security-groups) cat "$rdir/security-groups.json" ;;
  get-console-output)
    # A box's console text is its console-<id> fixture; a --latest call reads
    # console-<id>.latest instead. console-<id>.latest-fail makes a --latest call
    # fail. A missing fixture prints None, as AWS does for a box with no output.
    id=
    suffix=
    prev=
    for a in "$@"; do
      if [ "$prev" = --instance-id ]; then id=$a; fi
      if [ "$a" = --latest ]; then suffix=.latest; fi
      prev=$a
    done
    if [ -n "$suffix" ] && [ -e "$rdir/console-$id.latest-fail" ]; then
      echo "An error occurred (InvalidInstanceID.NotFound) when calling the GetConsoleOutput operation: The instance $id does not exist." >&2
      exit 255
    fi
    if [ -e "$rdir/console-$id$suffix" ]; then
      cat "$rdir/console-$id$suffix"
    else
      echo None
    fi
    ;;
  run-instances)
    hold run-instances
    # no-capacity-<zone> refuses a placed launch in that zone with the capacity
    # error; other-error-<zone> refuses it with an error that is not a capacity one.
    # throttle-<zone> refuses a placed launch in that zone with a zone-scoped
    # throttle; account-throttle refuses every launch with an account-level throttle
    # that names no zone. no-capacity-unplaced refuses a launch with no placement, in
    # the region's own directory. quota refuses every launch in that region, placed
    # or not, with the on-demand quota error.
    zone=
    for a in "$@"; do
      case "$a" in
        AvailabilityZone=*) zone=${a#AvailabilityZone=} ;;
      esac
    done
    if [ -n "$zone" ] && [ -e "$rdir/no-capacity-$zone" ]; then
      echo "An error occurred (InsufficientInstanceCapacity) when calling the RunInstances operation: We currently do not have sufficient capacity in the Availability Zone you requested ($zone)." >&2
      exit 1
    fi
    if [ -z "$zone" ] && [ -e "$rdir/no-capacity-unplaced" ]; then
      echo "An error occurred (InsufficientInstanceCapacity) when calling the RunInstances operation: We currently do not have sufficient capacity for the requested instance in $AWS_REGION." >&2
      exit 1
    fi
    if [ -n "$zone" ] && [ -e "$rdir/other-error-$zone" ]; then
      echo "An error occurred (UnsupportedOperation) when calling the RunInstances operation: injected failure in $zone." >&2
      exit 1
    fi
    if [ -n "$zone" ] && [ -e "$rdir/throttle-$zone" ]; then
      echo "An error occurred (RequestLimitExceeded) when calling the RunInstances operation (reached max retries: 2): Request limit exceeded. Your ec2:RunInstances request has been throttled due to an operational issue in availability zone usw2-az1. Throttling will be removed once the issue is resolved." >&2
      exit 1
    fi
    if [ -e "$rdir/quota" ]; then
      echo "An error occurred (VcpuLimitExceeded) when calling the RunInstances operation: You have requested more vCPU capacity than your current vCPU limit of 640 allows for the instance bucket that the specified instance type belongs to." >&2
      exit 1
    fi
    # timeout-<zone> and no-id-<zone> (timeout-unplaced and no-id-unplaced for a
    # launch with no placement) start a box under the call's --client-token in the
    # region's directory, so describe-instances sees it there only. timeout-<key>
    # then times out with an unrecognised error; no-id-<key> answers with no id.
    key=${zone:-unplaced}
    if [ -e "$rdir/timeout-$key" ] || [ -e "$rdir/no-id-$key" ]; then
      prev=
      tok=
      for a in "$@"; do
        if [ "$prev" = --client-token ]; then tok=$a; fi
        prev=$a
      done
      mkdir -p "$rdir/by-token" || exit 1
      printf '%s\n' '{"Reservations":[{"Instances":[{"InstanceId":"i-0launched00000001","State":{"Name":"pending"},"Tags":[]}]}]}' >"$rdir/by-token/$tok.json" || exit 1
      if [ -e "$rdir/no-id-$key" ]; then
        exit 0
      fi
      echo "An error occurred (RequestTimeout) when calling the RunInstances operation: Request timed out." >&2
      exit 255
    fi
    if [ -e "$rdir/account-throttle" ]; then
      echo "An error occurred (RequestLimitExceeded) when calling the RunInstances operation (reached max retries: 2): Request limit exceeded." >&2
      exit 1
    fi
    # warn-run-instances makes a successful launch also write a warning to stderr.
    [ -e "$STUB_FIXTURES/warn-run-instances" ] && echo "stub aws: a warning from run-instances" >&2
    prev=
    userdata=
    for a in "$@"; do
      if [ "$prev" = --user-data ]; then userdata=${a#file://}; fi
      prev=$a
    done
    # Each call's user-data is kept as user-data.<launch call number>.seen
    # (run-instances and create-launch-template calls counted together);
    # user-data.seen holds the latest call's copy.
    n=$(grep -c -E '^aws ec2 (run-instances|create-launch-template) ' "$STUB_LOG")
    cp "$userdata" "$STUB_FIXTURES/user-data.$n.seen" || exit 1
    cp "$userdata" "$STUB_FIXTURES/user-data.seen" || exit 1
    stat -c %a "$userdata" >"$STUB_FIXTURES/user-data.mode"
    echo i-0launched00000001
    ;;
  register-image)
    : >"$rdir/registered"
    case "$AWS_REGION" in
      us-west-2) echo ami-registered0000004 ;;
      eu-west-1) echo ami-irelandnew0005 ;;
    esac
    ;;
  deregister-image | delete-snapshot)
    # gone-<id> holds the error code AWS returns for an image or snapshot that
    # another launch already removed.
    if [ -e "$rdir/gone-$4" ]; then
      code=$(cat "$rdir/gone-$4")
      echo "aws: [ERROR]: An error occurred ($code) when calling the $2 operation: '$4' is no longer available" >&2
      exit 254
    fi
    ;;
  wait)
    if [ "$3" = instance-terminated ] && [ -e "$STUB_FIXTURES/fail-termination-wait" ]; then exit 255; fi
    if [ "$3" = instance-running ] && [ -e "$STUB_FIXTURES/fail-running-wait" ]; then exit 255; fi
    # running-fail-left holds how many more instance-running waits fail.
    if [ "$3" = instance-running ] && [ -e "$STUB_FIXTURES/running-fail-left" ]; then
      left=$(cat "$STUB_FIXTURES/running-fail-left")
      if [ "$left" -gt 0 ]; then
        echo $((left - 1)) >"$STUB_FIXTURES/running-fail-left"
        echo "An error occurred (WaiterFailed) when calling the WaitInstance operation: instance did not reach running." >&2
        exit 255
      fi
    fi
    ;;
  terminate-instances)
    # A call that finishes records its instance id in terminated, after the hold.
    hold terminate-instances
    echo "$4" >>"$STUB_FIXTURES/terminated"
    echo '{"TerminatingInstances":[]}'
    ;;
  *)
    echo "stub aws: unexpected ec2 subcommand $2" >&2
    exit 1
    ;;
esac
AWSSTUB

write_stub nix <<'NIXSTUB'
[ -e "$STUB_FIXTURES/fail-nix-$1" ] && {
  echo "stub nix: injected failure for $1" >&2
  exit 1
}
case "$1" in
  eval) cat "$STUB_FIXTURES/classes.json" ;;
  build)
    case "$*" in
      *'#ec2-base-image'*)
        [ -e "$STUB_FIXTURES/fail-nix-image" ] && {
          echo "stub nix: injected failure for the image" >&2
          exit 1
        }
        echo "$STUB_FIXTURES/image"
        ;;
      *)
        attr=
        for a in "$@"; do
          case "$a" in
            *'#nixosConfigurations.ec2-'*)
              attr=${a#*nixosConfigurations.ec2-}
              attr=${attr%%.config*}
              ;;
          esac
        done
        printf '%s\n' "$@" >"$STUB_FIXTURES/build-$attr.argv"
        echo "/nix/store/fixture-toplevel-$attr"
        ;;
    esac
    ;;
  copy) printf '%s\n' "${NIX_SSHOPTS:-}" >"$STUB_FIXTURES/nix-sshopts.seen" ;;
  *)
    echo "stub nix: unexpected subcommand $1" >&2
    exit 1
    ;;
esac
NIXSTUB

# curl answers by URL. Its config arrives on stdin, so the credentials and the
# bearer token must be there and never on argv.
write_stub curl <<'CURLSTUB'
cfg=$(cat)
case "$*" in
  *api.tailscale.com/api/v2/oauth/token*)
    case "$cfg" in
      *'client_id=TS-CLIENT-STUB'*'client_secret=TS-SECRET-STUB-3c8d'*) ;;
      *)
        echo "stub curl: bad OAuth client" >&2
        exit 22
        ;;
    esac
    echo '{"access_token":"TOKEN-STUB-4b1e"}'
    ;;
  *api.tailscale.com/api/v2/tailnet/-/keys*)
    case "$cfg" in
      *'Authorization: Bearer TOKEN-STUB-4b1e'*) ;;
      *)
        echo "stub curl: bad bearer token" >&2
        exit 22
        ;;
    esac
    # The first key of a run is AUTHKEY; each later one carries its request number.
    keys=$(cat "$STUB_FIXTURES/key-count" 2>/dev/null || echo 0)
    keys=$((keys + 1))
    echo "$keys" >"$STUB_FIXTURES/key-count"
    key=tskey-auth-STUB-AUTHKEY-9e2b
    [ "$keys" -eq 1 ] || key=$key-$keys
    echo "{\"key\":\"$key\"}"
    ;;
  *)
    echo "stub curl: unexpected URL" >&2
    exit 6
    ;;
esac
CURLSTUB

# ssh fails for the step named by fail-ssh-<step>: probe (the true readiness
# check), nix-env, switch, switch-boot (switch-to-configuration boot), boot-id
# (a read of the boot id), reboot (the reboot request) or failed-units (the
# failed-unit query). A hold-ssh-<step> fixture holds the step. The boot-id read answers
# boot-id-before until the reboot request has run, and boot-id-after from then
# on, except that the first boot-id-lag reads after the reboot request answer
# boot-id-before. A switch-status fixture makes the in-place switch exit with its
# status, and a failed-units fixture is the output of the failed-unit query.
write_stub ssh <<'SSHSTUB'
case "$*" in
  *nix-env*) step=nix-env ;;
  *'switch-to-configuration boot'*) step=switch-boot ;;
  *switch-to-configuration*) step=switch ;;
  *'systemctl reboot'*) step=reboot ;;
  *'systemctl list-units'*) step=failed-units ;;
  *boot_id*) step=boot-id ;;
  *) step=probe ;;
esac
hold "ssh-$step"
[ "$step" = reboot ] && : >"$STUB_FIXTURES/rebooted"
[ -e "$STUB_FIXTURES/fail-ssh-$step" ] && {
  echo "ssh: injected failure ($step)" >&2
  exit 255
}
[ "$step" = failed-units ] && {
  cat "$STUB_FIXTURES/failed-units" 2>/dev/null
  exit 0
}
[ "$step" = switch ] && [ -e "$STUB_FIXTURES/switch-status" ] && exit "$(cat "$STUB_FIXTURES/switch-status")"
[ "$step" = boot-id ] && {
  if [ -e "$STUB_FIXTURES/rebooted" ]; then
    lag=$(cat "$STUB_FIXTURES/boot-id-lag" 2>/dev/null || echo 0)
    if [ "$lag" -gt 0 ]; then
      echo $((lag - 1)) >"$STUB_FIXTURES/boot-id-lag"
      cat "$STUB_FIXTURES/boot-id-before"
    else
      cat "$STUB_FIXTURES/boot-id-after"
    fi
  else
    cat "$STUB_FIXTURES/boot-id-before"
  fi
}
exit 0
SSHSTUB

write_stub coldsnap <<'COLDSTUB'
[ -e "$STUB_FIXTURES/fail-coldsnap" ] && {
  echo "stub coldsnap: injected failure" >&2
  exit 1
}
hold coldsnap
echo snap-0feed00000000001
COLDSTUB

cat >"$STUB_FIXTURES/classes.json" <<'FIXTURE'
{"commonframe-gate":{"instanceType":"c8a.4xlarge","diskGb":80,"spot":true,"idleMinutes":60,"maxHours":24},"muniment-runner":{"instanceType":"m8a.2xlarge","diskGb":200,"spot":false,"idleMinutes":30,"maxHours":12,"cache":true},"reboot-probe":{"instanceType":"c8a.large","diskGb":40,"spot":false,"idleMinutes":30,"maxHours":12,"reboot":true},"wide-gate":{"instanceType":"c8a.4xlarge","diskGb":80,"spot":true,"idleMinutes":10,"maxHours":24,"spotFallbackTypes":["c7a.4xlarge","r9z.4xlarge"]},"cache-gate":{"instanceType":"c8a.4xlarge","diskGb":200,"spot":true,"idleMinutes":10,"maxHours":6,"cache":true},"mixed-gate":{"instanceType":"c8a.4xlarge","diskGb":80,"spot":true,"idleMinutes":10,"maxHours":24,"spotFallbackTypes":["c8a.8xlarge"]}}
FIXTURE

# The boot ids a box reports before and after its reboot.
BOOT_BEFORE="0b5e1c2a-7d3f-4e8a-9c61-2f4a8d7e1b03"
BOOT_AFTER="e9a4f607-1c2b-4d5e-8f70-3a6b9c8d2e14"
printf '%s\n' "$BOOT_BEFORE" >"$STUB_FIXTURES/boot-id-before"
printf '%s\n' "$BOOT_AFTER" >"$STUB_FIXTURES/boot-id-after"

# The default vCPU count of each type the cases launch, read by the launcher's
# pre-flight in the first region offering the type.
for spec in c7a.4xlarge:16 c8a.4xlarge:16 c8a.large:2 c8a.8xlarge:32 m8a.2xlarge:8 m8a.large:2 g4dn.xlarge:4 g6.xlarge:4; do
  itype=${spec%:*}
  printf '{"InstanceTypes":[{"InstanceType":"%s","VCpuInfo":{"DefaultVCpus":%s}}]}\n' "$itype" "${spec#*:}" >"$STUB_FIXTURES/instance-types-$itype.json"
done
t_running=$(date -u -d '210 minutes ago' +%Y-%m-%dT%H:%M:%SZ)
t_pending=$(date -u -d '5 minutes ago' +%Y-%m-%dT%H:%M:%SZ)
t_old=$(date -u -d '2 days ago' +%Y-%m-%dT%H:%M:%SZ)
cat >"$STUB_FIXTURES/instances.json" <<FIXTURE
{"Reservations":[{"Instances":[
  {"InstanceId":"i-0fixture00000001","InstanceType":"c8a.4xlarge","CpuOptions":{"CoreCount":8,"ThreadsPerCore":2},"State":{"Name":"running"},"LaunchTime":"$t_running","InstanceLifecycle":"spot","Placement":{"AvailabilityZone":"us-west-2a"},"Tags":[{"Key":"Name","Value":"commonframe-gate-a1b"},{"Key":"fleet","Value":"ec2"},{"Key":"fleet-class","Value":"commonframe-gate"}]},
  {"InstanceId":"i-0fixture00000002","InstanceType":"m8a.large","CpuOptions":{"CoreCount":1,"ThreadsPerCore":2},"State":{"Name":"pending"},"LaunchTime":"$t_pending","Placement":{"AvailabilityZone":"us-west-2b"},"Tags":[{"Key":"Name","Value":"ec2-x9z"},{"Key":"fleet","Value":"ec2"},{"Key":"fleet-class","Value":"adhoc"}]},
  {"InstanceId":"i-0fixture00000003","InstanceType":"c8a.2xlarge","CpuOptions":{"CoreCount":4,"ThreadsPerCore":2},"State":{"Name":"terminated"},"LaunchTime":"$t_old","Placement":{"AvailabilityZone":"us-west-2a"},"Tags":[{"Key":"Name","Value":"old-box"},{"Key":"fleet","Value":"ec2"}]},
  {"InstanceId":"i-0fixture00000004","InstanceType":"t3.micro","CpuOptions":{"CoreCount":1,"ThreadsPerCore":2},"State":{"Name":"running"},"LaunchTime":"$t_running","Placement":{"AvailabilityZone":"us-west-2a"},"Tags":[{"Key":"Name","Value":"unrelated"}]}
]}]}
FIXTURE

cat >"$STUB_FIXTURES/pricing-c8a.4xlarge.json" <<'FIXTURE'
{"PriceList":["{\"terms\":{\"OnDemand\":{\"X\":{\"priceDimensions\":{\"Y\":{\"pricePerUnit\":{\"USD\":\"0.9120000000\"}}}}}}}"]}
FIXTURE
cat >"$STUB_FIXTURES/pricing-m8a.large.json" <<'FIXTURE'
{"PriceList":["{\"terms\":{\"OnDemand\":{\"X\":{\"priceDimensions\":{\"Y\":{\"pricePerUnit\":{\"USD\":\"0.1000000000\"}}}}}}}"]}
FIXTURE
cat >"$STUB_FIXTURES/pricing-g4dn.xlarge.json" <<'FIXTURE'
{"PriceList":["{\"terms\":{\"OnDemand\":{\"X\":{\"priceDimensions\":{\"Y\":{\"pricePerUnit\":{\"USD\":\"0.5260000000\"}}}}}}}"]}
FIXTURE
cat >"$STUB_FIXTURES/pricing-m8a.2xlarge.json" <<'FIXTURE'
{"PriceList":["{\"terms\":{\"OnDemand\":{\"X\":{\"priceDimensions\":{\"Y\":{\"pricePerUnit\":{\"USD\":\"0.4120000000\"}}}}}}}"]}
FIXTURE
cat >"$STUB_FIXTURES/spot-c8a.4xlarge.json" <<'FIXTURE'
{"SpotPriceHistory":[{"Timestamp":"2026-10-27T09:00:00+00:00","SpotPrice":"0.2100","AvailabilityZone":"us-west-2a"},{"Timestamp":"2026-10-27T08:00:00+00:00","SpotPrice":"0.1900","AvailabilityZone":"us-west-2a"}]}
FIXTURE
cat >"$STUB_FIXTURES/spot-m8a.large.json" <<'FIXTURE'
{"SpotPriceHistory":[{"Timestamp":"2026-10-27T07:00:00+00:00","SpotPrice":"0.0450","AvailabilityZone":"us-west-2b"}]}
FIXTURE

# Zones offering each spot type. c8a.4xlarge lists its zones unsorted, so the
# launcher must sort them.
cat >"$STUB_FIXTURES/offerings-c8a.4xlarge.json" <<'FIXTURE'
{"InstanceTypeOfferings":[
{"InstanceType":"c8a.4xlarge","Location":"us-west-2c","LocationType":"availability-zone"},
{"InstanceType":"c8a.4xlarge","Location":"us-west-2a","LocationType":"availability-zone"},
{"InstanceType":"c8a.4xlarge","Location":"us-west-2b","LocationType":"availability-zone"}
]}
FIXTURE
cat >"$STUB_FIXTURES/offerings-c8a.large.json" <<'FIXTURE'
{"InstanceTypeOfferings":[
{"InstanceType":"c8a.large","Location":"us-west-2b","LocationType":"availability-zone"},
{"InstanceType":"c8a.large","Location":"us-west-2a","LocationType":"availability-zone"}
]}
FIXTURE
cat >"$STUB_FIXTURES/offerings-m8a.2xlarge.json" <<'FIXTURE'
{"InstanceTypeOfferings":[
{"InstanceType":"m8a.2xlarge","Location":"us-west-2c","LocationType":"availability-zone"},
{"InstanceType":"m8a.2xlarge","Location":"us-west-2a","LocationType":"availability-zone"},
{"InstanceType":"m8a.2xlarge","Location":"us-west-2b","LocationType":"availability-zone"}
]}
FIXTURE
cat >"$STUB_FIXTURES/offerings-m8a.large.json" <<'FIXTURE'
{"InstanceTypeOfferings":[
{"InstanceType":"m8a.large","Location":"us-west-2b","LocationType":"availability-zone"},
{"InstanceType":"m8a.large","Location":"us-west-2a","LocationType":"availability-zone"}
]}
FIXTURE
# g4dn.xlarge is offered in both fleet regions, g6.xlarge in Oregon only, and
# p5.48xlarge in neither.
cat >"$STUB_FIXTURES/offerings-g4dn.xlarge.json" <<'FIXTURE'
{"InstanceTypeOfferings":[
{"InstanceType":"g4dn.xlarge","Location":"us-west-2b","LocationType":"availability-zone"},
{"InstanceType":"g4dn.xlarge","Location":"us-west-2a","LocationType":"availability-zone"},
{"InstanceType":"g4dn.xlarge","Location":"us-west-2c","LocationType":"availability-zone"}
]}
FIXTURE
cat >"$STUB_FIXTURES/offerings-g6.xlarge.json" <<'FIXTURE'
{"InstanceTypeOfferings":[
{"InstanceType":"g6.xlarge","Location":"us-west-2b","LocationType":"availability-zone"},
{"InstanceType":"g6.xlarge","Location":"us-west-2a","LocationType":"availability-zone"}
]}
FIXTURE
echo '{"InstanceTypeOfferings":[]}' >"$STUB_FIXTURES/offerings-p5.48xlarge.json"
# c8a.8xlarge is offered in both fleet regions, so a spot walk scores it. Oregon
# scores it higher, so the score tie that reads spot prices does not arise.
cat >"$STUB_FIXTURES/offerings-c8a.8xlarge.json" <<'FIXTURE'
{"InstanceTypeOfferings":[
{"InstanceType":"c8a.8xlarge","Location":"us-west-2c","LocationType":"availability-zone"},
{"InstanceType":"c8a.8xlarge","Location":"us-west-2a","LocationType":"availability-zone"},
{"InstanceType":"c8a.8xlarge","Location":"us-west-2b","LocationType":"availability-zone"}
]}
FIXTURE
cat >"$STUB_FIXTURES/eu-west-1/offerings-c8a.8xlarge.json" <<'FIXTURE'
{"InstanceTypeOfferings":[
{"InstanceType":"c8a.8xlarge","Location":"eu-west-1b","LocationType":"availability-zone"},
{"InstanceType":"c8a.8xlarge","Location":"eu-west-1a","LocationType":"availability-zone"}
]}
FIXTURE
cat >"$STUB_FIXTURES/scores-c8a.8xlarge.json" <<'FIXTURE'
{"SpotPlacementScores":[{"Region":"us-west-2","Score":8},{"Region":"eu-west-1","Score":4}]}
FIXTURE
cat >"$STUB_FIXTURES/pricing-c8a.8xlarge.json" <<'FIXTURE'
{"PriceList":["{\"terms\":{\"OnDemand\":{\"X\":{\"priceDimensions\":{\"Y\":{\"pricePerUnit\":{\"USD\":\"1.8240000000\"}}}}}}}"]}
FIXTURE
cat >"$STUB_FIXTURES/eu-west-1/pricing-c8a.8xlarge.json" <<'FIXTURE'
{"PriceList":["{\"terms\":{\"OnDemand\":{\"X\":{\"priceDimensions\":{\"Y\":{\"pricePerUnit\":{\"USD\":\"1.9500000000\"}}}}}}}"]}
FIXTURE

# eu-west-1 offers none of the classes' and ad-hoc types above but c8a.8xlarge, so
# every case of those types calls only Oregon; it offers g4dn.xlarge in three zones,
# unsorted. wide-gate's fallback c7a.4xlarge is offered in Oregon only, in three zones,
# one of them us-west-2d, which has no default subnet; its fallback r9z.4xlarge is
# offered in neither region.
cat >"$STUB_FIXTURES/offerings-c7a.4xlarge.json" <<'FIXTURE'
{"InstanceTypeOfferings":[
{"InstanceType":"c7a.4xlarge","Location":"us-west-2b","LocationType":"availability-zone"},
{"InstanceType":"c7a.4xlarge","Location":"us-west-2d","LocationType":"availability-zone"},
{"InstanceType":"c7a.4xlarge","Location":"us-west-2a","LocationType":"availability-zone"}
]}
FIXTURE
echo '{"InstanceTypeOfferings":[]}' >"$STUB_FIXTURES/offerings-r9z.4xlarge.json"
for itype in c7a.4xlarge r9z.4xlarge c8a.4xlarge c8a.large m8a.2xlarge m8a.large g6.xlarge p5.48xlarge; do
  echo '{"InstanceTypeOfferings":[]}' >"$STUB_FIXTURES/eu-west-1/offerings-$itype.json"
done
cat >"$STUB_FIXTURES/eu-west-1/offerings-g4dn.xlarge.json" <<'FIXTURE'
{"InstanceTypeOfferings":[
{"InstanceType":"g4dn.xlarge","Location":"eu-west-1c","LocationType":"availability-zone"},
{"InstanceType":"g4dn.xlarge","Location":"eu-west-1a","LocationType":"availability-zone"},
{"InstanceType":"g4dn.xlarge","Location":"eu-west-1b","LocationType":"availability-zone"}
]}
FIXTURE
t_irl=$(date -u -d '70 minutes ago' +%Y-%m-%dT%H:%M:%SZ)
cat >"$STUB_FIXTURES/eu-west-1/instances.json" <<FIXTURE
{"Reservations":[{"Instances":[
  {"InstanceId":"i-0ireland0000001","InstanceType":"m8a.large","CpuOptions":{"CoreCount":1,"ThreadsPerCore":2},"State":{"Name":"running"},"LaunchTime":"$t_irl","Placement":{"AvailabilityZone":"eu-west-1b"},"Tags":[{"Key":"Name","Value":"ec2-irl7k"},{"Key":"fleet","Value":"ec2"},{"Key":"fleet-class","Value":"adhoc"}]}
]}]}
FIXTURE
# Ireland prices m8a.large differently from Oregon, so a row priced in the wrong
# region shows.
cat >"$STUB_FIXTURES/eu-west-1/pricing-m8a.large.json" <<'FIXTURE'
{"PriceList":["{\"terms\":{\"OnDemand\":{\"X\":{\"priceDimensions\":{\"Y\":{\"pricePerUnit\":{\"USD\":\"0.1300000000\"}}}}}}}"]}
FIXTURE
# Ireland's g4dn.xlarge on-demand price is dearer than Oregon's by default.
cat >"$STUB_FIXTURES/eu-west-1/pricing-g4dn.xlarge.json" <<'FIXTURE'
{"PriceList":["{\"terms\":{\"OnDemand\":{\"X\":{\"priceDimensions\":{\"Y\":{\"pricePerUnit\":{\"USD\":\"0.6120000000\"}}}}}}}"]}
FIXTURE
cat >"$STUB_FIXTURES/eu-west-1/spot-m8a.large.json" <<'FIXTURE'
{"SpotPriceHistory":[{"Timestamp":"2026-10-27T07:00:00+00:00","SpotPrice":"0.0510","AvailabilityZone":"eu-west-1b"}]}
FIXTURE
# g4dn.xlarge's spot placement scores tie and Oregon's spot price is lower, so the
# default spot walk keeps the fixed order. The score answer is read in us-west-2.
cat >"$STUB_FIXTURES/scores-g4dn.xlarge.json" <<'FIXTURE'
{"SpotPlacementScores":[{"Region":"us-west-2","Score":5},{"Region":"eu-west-1","Score":5}]}
FIXTURE
cat >"$STUB_FIXTURES/spot-g4dn.xlarge.json" <<'FIXTURE'
{"SpotPriceHistory":[{"Timestamp":"2026-10-27T07:00:00+00:00","SpotPrice":"0.2100","AvailabilityZone":"us-west-2a"}]}
FIXTURE
cat >"$STUB_FIXTURES/eu-west-1/spot-g4dn.xlarge.json" <<'FIXTURE'
{"SpotPriceHistory":[{"Timestamp":"2026-10-27T07:00:00+00:00","SpotPrice":"0.2400","AvailabilityZone":"eu-west-1a"}]}
FIXTURE
# Each zone's default subnet, as describe-subnets lists them with the default-for-az
# filter. Oregon also lists a subnet that is not its zone's default, which no pool
# may use, and has no default subnet in us-west-2d.
cat >"$STUB_FIXTURES/subnets.json" <<'FIXTURE'
{"Subnets":[
{"SubnetId":"subnet-0oregon2b","AvailabilityZone":"us-west-2b","DefaultForAz":true},
{"SubnetId":"subnet-0private2a","AvailabilityZone":"us-west-2a","DefaultForAz":false},
{"SubnetId":"subnet-0oregon2c","AvailabilityZone":"us-west-2c","DefaultForAz":true},
{"SubnetId":"subnet-0oregon2a","AvailabilityZone":"us-west-2a","DefaultForAz":true}
]}
FIXTURE
cat >"$STUB_FIXTURES/eu-west-1/subnets.json" <<'FIXTURE'
{"Subnets":[
{"SubnetId":"subnet-0ireland1c","AvailabilityZone":"eu-west-1c","DefaultForAz":true},
{"SubnetId":"subnet-0ireland1a","AvailabilityZone":"eu-west-1a","DefaultForAz":true},
{"SubnetId":"subnet-0ireland1b","AvailabilityZone":"eu-west-1b","DefaultForAz":true}
]}
FIXTURE
# mixed-gate's spot types, c8a.4xlarge and c8a.8xlarge, are scored in one call, Ireland
# higher by default. Their spot prices make Oregon the cheaper region only through
# c8a.4xlarge, the type Ireland does not offer.
cat >"$STUB_FIXTURES/scores-c8a.4xlarge+c8a.8xlarge.json" <<'FIXTURE'
{"SpotPlacementScores":[{"Region":"us-west-2","Score":6},{"Region":"eu-west-1","Score":9}]}
FIXTURE
cat >"$STUB_FIXTURES/spot-c8a.8xlarge.json" <<'FIXTURE'
{"SpotPriceHistory":[{"Timestamp":"2026-10-27T07:00:00+00:00","SpotPrice":"0.5000","AvailabilityZone":"us-west-2a"}]}
FIXTURE
cat >"$STUB_FIXTURES/eu-west-1/spot-c8a.8xlarge.json" <<'FIXTURE'
{"SpotPriceHistory":[{"Timestamp":"2026-10-27T07:00:00+00:00","SpotPrice":"0.3000","AvailabilityZone":"eu-west-1a"}]}
FIXTURE
cat >"$STUB_FIXTURES/eu-west-1/security-groups.json" <<'FIXTURE'
{"SecurityGroups":[{"GroupId":"sg-0ireland0000001","GroupName":"ec2-fleet"}]}
FIXTURE

# Base AMI lists. images.json is what describe-images returns before a rebuild;
# images-after-register.json is what it returns once the stub register-image has
# run, and use_images sets both from the named fixtures.
cat >"$STUB_FIXTURES/images-full.json" <<'FIXTURE'
{"Images":[
{"ImageId":"ami-older00000001","State":"available","CreationDate":"2026-09-01T10:00:00.000Z","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-previous"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0a1d00000000001"}}]},
{"ImageId":"ami-newest00000002","State":"available","CreationDate":"2026-10-20T10:00:00.000Z","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-base"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0a1d00000000002"}}]}
]}
FIXTURE
echo '{"Images":[]}' >"$STUB_FIXTURES/images-none.json"
# The oldest AMI already carries the base toplevel, so a match on any AMI but
# the newest must not count.
cat >"$STUB_FIXTURES/images-stale.json" <<'FIXTURE'
{"Images":[
{"ImageId":"ami-oldest000000001","State":"available","CreationDate":"2026-08-01T10:00:00.000Z","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-base"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0a1d00000000011"}}]},
{"ImageId":"ami-middle00000002","State":"available","CreationDate":"2026-09-01T10:00:00.000Z","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-middle"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0a1d00000000012"}}]},
{"ImageId":"ami-latest00000003","State":"available","CreationDate":"2026-10-20T10:00:00.000Z","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-latest"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0a1d00000000013"}}]}
]}
FIXTURE
cat >"$STUB_FIXTURES/images-registered.json" <<'FIXTURE'
{"Images":[
{"ImageId":"ami-oldest000000001","State":"available","CreationDate":"2026-08-01T10:00:00.000Z","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-base"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0a1d00000000011"}}]},
{"ImageId":"ami-middle00000002","State":"available","CreationDate":"2026-09-01T10:00:00.000Z","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-middle"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0a1d00000000012"}}]},
{"ImageId":"ami-latest00000003","State":"available","CreationDate":"2026-10-20T10:00:00.000Z","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-latest"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0a1d00000000013"}}]},
{"ImageId":"ami-registered0000004","State":"available","CreationDate":"2026-10-27T09:00:00.000Z","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-base"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0feed00000000001"}}]}
]}
FIXTURE
cat >"$STUB_FIXTURES/images-registered-only.json" <<'FIXTURE'
{"Images":[
{"ImageId":"ami-registered0000004","State":"available","CreationDate":"2026-10-27T09:00:00.000Z","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-base"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0feed00000000001"}}]}
]}
FIXTURE
# The newest AMI matches the base toplevel but is still pending, and the newest
# available AMI carries another toplevel: the pending one must not be used.
cat >"$STUB_FIXTURES/images-pending-newest.json" <<'FIXTURE'
{"Images":[
{"ImageId":"ami-available00000006","CreationDate":"2026-09-01T10:00:00.000Z","State":"available","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-previous"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0a1d00000000016"}}]},
{"ImageId":"ami-pending000000005","CreationDate":"2026-10-20T10:00:00.000Z","State":"pending","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-base"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0a1d00000000015"}}]}
]}
FIXTURE
# The newest AMI matches the base toplevel and is still pending, and an older
# available AMI matches it too: the older available AMI is the one to use.
cat >"$STUB_FIXTURES/images-pending-match.json" <<'FIXTURE'
{"Images":[
{"ImageId":"ami-available00000006","CreationDate":"2026-09-01T10:00:00.000Z","State":"available","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-base"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0a1d00000000016"}}]},
{"ImageId":"ami-pending000000005","CreationDate":"2026-10-20T10:00:00.000Z","State":"pending","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-base"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0a1d00000000015"}}]}
]}
FIXTURE
# Ireland's base AMI lists. The newest one carries the base toplevel, so the
# default needs no rebuild; images-stale has a mismatched newest AMI.
cat >"$STUB_FIXTURES/eu-west-1/images-full.json" <<'FIXTURE'
{"Images":[
{"ImageId":"ami-irelandold0001","State":"available","CreationDate":"2026-09-01T10:00:00.000Z","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-previous"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0e1d00000000001"}}]},
{"ImageId":"ami-irelandnew0002","State":"available","CreationDate":"2026-10-20T10:00:00.000Z","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-base"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0e1d00000000002"}}]}
]}
FIXTURE
cat >"$STUB_FIXTURES/eu-west-1/images-stale.json" <<'FIXTURE'
{"Images":[
{"ImageId":"ami-irestale-old1","State":"available","CreationDate":"2026-08-01T10:00:00.000Z","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-base"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0e1d00000000011"}}]},
{"ImageId":"ami-irestale-mid2","State":"available","CreationDate":"2026-09-01T10:00:00.000Z","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-middle"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0e1d00000000012"}}]},
{"ImageId":"ami-irestale-new3","State":"available","CreationDate":"2026-10-20T10:00:00.000Z","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-latest"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0e1d00000000013"}}]}
]}
FIXTURE
cat >"$STUB_FIXTURES/eu-west-1/images-registered.json" <<'FIXTURE'
{"Images":[
{"ImageId":"ami-irestale-old1","State":"available","CreationDate":"2026-08-01T10:00:00.000Z","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-base"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0e1d00000000011"}}]},
{"ImageId":"ami-irestale-mid2","State":"available","CreationDate":"2026-09-01T10:00:00.000Z","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-middle"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0e1d00000000012"}}]},
{"ImageId":"ami-irestale-new3","State":"available","CreationDate":"2026-10-20T10:00:00.000Z","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-latest"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0e1d00000000013"}}]},
{"ImageId":"ami-irelandnew0005","State":"available","CreationDate":"2026-10-27T09:00:00.000Z","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-base"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0feed00000000001"}}]}
]}
FIXTURE
cp "$STUB_FIXTURES/eu-west-1/images-full.json" "$STUB_FIXTURES/eu-west-1/images.json"
cp "$STUB_FIXTURES/eu-west-1/images-registered.json" "$STUB_FIXTURES/eu-west-1/images-after-register.json"

# The image fixture: nixpkgs writes image-info.json with an absolute .file.
mkdir -p "$STUB_FIXTURES/image/nix-support"
printf 'raw disk fixture\n' >"$STUB_FIXTURES/nixos.raw"
printf '{"boot_mode":"legacy-bios","file":"%s"}\n' "$STUB_FIXTURES/nixos.raw" \
  >"$STUB_FIXTURES/image/nix-support/image-info.json"
cat >"$STUB_FIXTURES/security-groups-full.json" <<'FIXTURE'
{"SecurityGroups":[{"GroupId":"sg-0fixture0000001","GroupName":"ec2-fleet"}]}
FIXTURE
cp "$STUB_FIXTURES/security-groups-full.json" "$STUB_FIXTURES/security-groups.json"
echo '{"SecurityGroups":[]}' >"$STUB_FIXTURES/security-groups-none.json"

printf 'AWS_ACCESS_KEY_ID=AKIASTUBKEY0001\nAWS_SECRET_ACCESS_KEY=%s\n' "$SECRET" >"$ENV_FILE"
printf 'TS_API_CLIENT_ID=TS-CLIENT-STUB\nTS_API_CLIENT_SECRET=%s\n' "$TS_SECRET" >"$TS_ENV_FILE"

# launch_signalled <signal> <step> <ec2 args...>: starts the launcher with job control
# on, so SIGINT is not ignored on entry, and holds the stub step <step> (its hold-<step>
# fixture). Once the held step says it is running, it sends the signal to the launcher,
# then releases the step and any held step after it. With signal_group=yes the signal
# also goes to the launcher's process group. Sets STATUS.
launch_signalled() {
  local sig=$1 step=$2 pid reached_fd release_fd
  shift 2
  rm -f "$STUB_FIXTURES/reached" "$STUB_FIXTURES/release"
  mkfifo "$STUB_FIXTURES/reached" "$STUB_FIXTURES/release" || exit 1
  # The test holds both FIFOs open for reading and writing, so a stub's open of either
  # never waits on the test.
  exec {reached_fd}<>"$STUB_FIXTURES/reached" {release_fd}<>"$STUB_FIXTURES/release"
  : >"$STUB_FIXTURES/hold-$step"
  set -m
  "$EC2" "$@" >"$OUT" 2>"$ERR" {reached_fd}>&- {release_fd}>&- &
  pid=$!
  set +m
  # The timeout is a hang guard: a passing run never reaches it.
  read -r -t 60 -u "$reached_fd" _ || fail "no $step call ran before SIG$sig"
  kill -s "$sig" "$pid" 2>/dev/null
  if [ "$signal_group" = yes ]; then
    kill -s "$sig" -- "-$pid" 2>/dev/null
  fi
  # A release line for the held step and for each held step the launcher runs after it.
  printf '\n\n\n\n\n\n\n\n' >&"$release_fd"
  if wait "$pid"; then
    STATUS=0
  else
    STATUS=$?
  fi
  exec {reached_fd}>&- {release_fd}>&-
  rm -f "$STUB_FIXTURES/hold-$step" "$STUB_FIXTURES/reached" "$STUB_FIXTURES/release"
}

# run <ec2 args...>: runs the launcher, sets STATUS/OUT/ERR, resets the call log.
# With hold_step and hold_signal set, the launcher gets that signal while that stub
# step runs (launch_signalled).
run() {
  local dir secret
  : >"$STUB_LOG"
  : >"$STUB_REGION_LOG"
  : >"$STUB_FIXTURES/lt-data.log"
  rm -f "$STUB_FIXTURES/user-data.seen" "$STUB_FIXTURES/user-data.mode" "$STUB_FIXTURES/nix-sshopts.seen" \
    "$STUB_FIXTURES/registered" "$STUB_FIXTURES/eu-west-1/registered" "$STUB_FIXTURES/rebooted"
  rm -f "$STUB_FIXTURES"/user-data.*.seen "$STUB_FIXTURES/key-count" "$STUB_FIXTURES/terminated"
  for dir in "$STUB_FIXTURES" "$STUB_FIXTURES/eu-west-1"; do
    rm -rf -- "$dir/templates"
  done
  if [ -n "$hold_step" ]; then
    launch_signalled "$hold_signal" "$hold_step" "$@"
  elif "$EC2" "$@" >"$OUT" 2>"$ERR"; then
    STATUS=0
  else
    STATUS=$?
  fi
  for secret in "$SECRET" "$TS_SECRET" "$TOKEN" "$AUTHKEY"; do
    if grep -F -q -- "$secret" "$OUT" "$ERR" "$STUB_LOG"; then
      fail "secret value appeared in launcher output or a stub's argv ($*)"
    fi
  done
  if grep -F -q 'UserData' "$STUB_LOG"; then
    fail "launch template user-data appeared in a stub's argv ($*)"
  fi
  if [ "$expect_rebuild" != yes ] &&
    grep -E -q '^coldsnap |^aws ec2 (register-image|deregister-image|delete-snapshot|wait image-available) |ec2-base-image' "$STUB_LOG"; then
    fail "launcher built, uploaded, registered or pruned an image when none was expected ($*)"
  fi
  if [ "$1" != up ] && grep -E -q '^(curl|ssh) ' "$STUB_LOG"; then
    fail "launcher called a stub that must not run ($*)"
  fi
  if [ -n "$(ls -A "$TMPDIR")" ]; then
    fail "launcher left a temp file behind ($*)"
  fi
  # Every launch template the launcher made is deleted, in its own region, by the time
  # it exits.
  if [ "$expect_template_left" != yes ]; then
    for dir in "$STUB_FIXTURES" "$STUB_FIXTURES/eu-west-1"; do
      if [ -n "$(ls -A "$dir/templates" 2>/dev/null)" ]; then
        fail "launcher left launch template $(ls "$dir/templates") undeleted ($*)"
      fi
    done
  fi
}

expect_status() {
  [ "$STATUS" -eq "$1" ] || fail "$2: exit $STATUS, want $1: $(cat "$ERR")"
}
expect_nonzero() {
  [ "$STATUS" -ne 0 ] || fail "$1: exit 0, want nonzero"
}
expect_out() {
  grep -E -q -- "$1" "$OUT" || fail "$2: stdout has no line matching /$1/"
}
expect_no_out() {
  if grep -E -q -- "$1" "$OUT"; then fail "$2: stdout has a line matching /$1/"; fi
}
expect_err() {
  grep -E -q -- "$1" "$ERR" || fail "$2: stderr has no line matching /$1/"
}
expect_no_err() {
  if grep -E -q -- "$1" "$ERR"; then fail "$2: stderr has a line matching /$1/"; fi
}
# expect_text <file> <desc> <phrase>: the file has the literal phrase, where its
# line breaks read as spaces, so a sentence may wrap.
expect_text() {
  tr -s '[:space:]' ' ' <"$1" | grep -F -q -- "$3" || fail "$2: no text: $3"
}
expect_log() {
  grep -E -q -- "$1" "$STUB_LOG" || fail "$2: no stub call matching /$1/"
}
expect_no_log() {
  if grep -E -q -- "$1" "$STUB_LOG"; then fail "$2: unexpected stub call matching /$1/"; fi
}
# expect_fixed / expect_no_fixed match a literal substring of the call log.
expect_fixed() {
  grep -F -q -- "$1" "$STUB_LOG" || fail "$2: no stub call containing: $1"
}
expect_no_fixed() {
  if grep -F -q -- "$1" "$STUB_LOG"; then fail "$2: unexpected stub call containing: $1"; fi
}
# expect_region <desc> <region> <literal>...: one ec2 call in the region contains
# every literal. expect_no_region: no ec2 call in the region contains a literal.
expect_region() {
  local desc=$1 region=$2 line lit ok found=no
  shift 2
  while IFS= read -r line; do
    case $line in "$region "*) ;; *) continue ;; esac
    ok=yes
    for lit in "$@"; do
      case $line in *"$lit"*) ;; *) ok=no ;; esac
    done
    if [ "$ok" = yes ]; then
      found=yes
      break
    fi
  done <"$STUB_REGION_LOG"
  [ "$found" = yes ] || fail "$desc: no $region call with: $*"
}
expect_no_region() {
  local desc=$1 region=$2 lit
  shift 2
  for lit in "$@"; do
    if grep -F -- "$region " "$STUB_REGION_LOG" | grep -F -q -- "$lit"; then
      fail "$desc: unexpected $region call containing: $lit"
    fi
  done
}
# expect_order <desc> <pattern>...: each literal pattern first appears in the
# call log after the one before it.
expect_order() {
  local desc=$1 prev=0 cur pat
  shift
  for pat in "$@"; do
    cur=$(grep -F -n -m1 -- "$pat" "$STUB_LOG" | cut -d: -f1)
    if [ -z "$cur" ] || [ "$cur" -le "$prev" ]; then
      fail "$desc: '$pat' is missing or out of order"
      return
    fi
    prev=$cur
  done
}
# expect_terminations <desc> <n>: exactly n terminates for the launched instance.
expect_terminations() {
  local count
  count=$(grep -c -F -- 'terminate-instances --instance-ids i-0launched00000001' "$STUB_LOG")
  [ "$count" -eq "$2" ] || fail "$1: want $2 terminate-instances for i-0launched00000001, got $count"
}
# expect_terminated <desc>: exactly one terminate for the launched instance.
expect_terminated() {
  expect_terminations "$1" 1
}
# expect_userdata <desc> <name>: the user-data of the last launch call (run-instances, or
# create-launch-template inside its template data) carried the name and auth key, was
# read from a mode 0600 file, and never reached a command line, as text or encoded.
expect_userdata() {
  local seen="$STUB_FIXTURES/user-data.seen"
  if [ ! -f "$seen" ]; then
    fail "$1: no launch call received a user-data file"
    return
  fi
  grep -x -F -q "EC2_FLEET_NAME=$2" "$seen" || fail "$1: user-data lacks EC2_FLEET_NAME=$2"
  grep -x -F -q "EC2_FLEET_TS_AUTHKEY=$AUTHKEY" "$seen" || fail "$1: user-data lacks the auth key line"
  [ "$(wc -l <"$seen")" -eq 2 ] || fail "$1: user-data is not exactly two lines"
  [ "$(cat "$STUB_FIXTURES/user-data.mode")" = 600 ] || fail "$1: user-data file was not mode 600"
  if grep -F -q -- "$(base64 -w 0 "$seen")" "$STUB_LOG"; then
    fail "$1: the base64-encoded user-data appeared in a stub's argv"
  fi
}
# expect_attempt_userdata <desc> <call> <name> <key>: the user-data of launch call number
# <call> (run-instances and create-launch-template calls counted together) carried the
# name and key, and had exactly two lines.
expect_attempt_userdata() {
  local seen="$STUB_FIXTURES/user-data.$2.seen"
  if [ ! -f "$seen" ]; then
    fail "$1: launch call $2 received no user-data file"
    return
  fi
  grep -x -F -q "EC2_FLEET_NAME=$3" "$seen" || fail "$1: call $2 user-data lacks EC2_FLEET_NAME=$3"
  grep -x -F -q "EC2_FLEET_TS_AUTHKEY=$4" "$seen" || fail "$1: call $2 user-data lacks EC2_FLEET_TS_AUTHKEY=$4"
  [ "$(wc -l <"$seen")" -eq 2 ] || fail "$1: call $2 user-data is not exactly two lines"
}
inject() {
  : >"$STUB_FIXTURES/fail-$1"
}
clear_faults() {
  local dir
  rm -f "$STUB_FIXTURES"/fail-* "$STUB_FIXTURES"/warn-run-instances "$STUB_FIXTURES"/warn-create-fleet \
    "$STUB_FIXTURES/running-fail-left"
  rm -f "$STUB_FIXTURES/switch-status" "$STUB_FIXTURES/failed-units"
  for dir in "$STUB_FIXTURES" "$STUB_FIXTURES/eu-west-1"; do
    rm -f "$dir"/no-capacity-* "$dir"/other-error-* "$dir"/throttle-* "$dir"/account-throttle "$dir"/quota
    rm -f "$dir"/timeout-* "$dir"/no-id-* "$dir"/fleet-* "$dir"/lt-timeout
    rm -rf -- "$dir/by-token" "$dir/by-launch"
  done
}
# client_token_of <n>: the --client-token of run-instances call number <n>.
client_token_of() {
  grep '^aws ec2 run-instances ' "$STUB_LOG" | sed -n "$1p" | grep -o -- '--client-token [^ ]*' | cut -d' ' -f2
}
# expect_run_count <desc> <n>: run-instances was called exactly n times.
expect_run_count() {
  local count
  count=$(grep -c '^aws ec2 run-instances ' "$STUB_LOG")
  [ "$count" -eq "$2" ] || fail "$1: want $2 run-instances call(s), got $count"
}
# run_placements: one line per run-instances call, in call order: "zone <name>" for a
# placed call, "unplaced" for no placement.
run_placements() {
  grep '^aws ec2 run-instances ' "$STUB_LOG" |
    sed -E -e 's/^.*--user-data file:[^ ]+//' -e 's/ --iam-instance-profile Name=[^ ]+//' \
      -e 's/^ --placement AvailabilityZone=/zone /' -e 's/^$/unplaced/'
}
# expect_placements <desc> <placement>...: the run-instances calls placed as listed.
expect_placements() {
  local desc=$1 want got
  shift
  want=$(printf '%s\n' "$@")
  got=$(run_placements)
  [ "$got" = "$want" ] || fail "$desc: run-instances placements are [${got//$'\n'/; }], want [${want//$'\n'/; }]"
}
# expect_fleet_count <desc> <n>: create-fleet was called exactly n times, each after
# its own create-launch-template call.
expect_fleet_count() {
  local fleets templates
  fleets=$(grep -c '^aws ec2 create-fleet ' "$STUB_LOG")
  templates=$(grep -c '^aws ec2 create-launch-template ' "$STUB_LOG")
  [ "$fleets" -eq "$2" ] || fail "$1: want $2 create-fleet call(s), got $fleets"
  [ "$templates" -eq "$2" ] || fail "$1: want $2 create-launch-template call(s), got $templates"
}
# expect_no_launch <desc>: no launch template, fleet or run-instances call was made.
expect_no_launch() {
  expect_no_log '^aws ec2 (create-launch-template|create-fleet|run-instances) ' "$1 launches nothing"
}
# expect_fleet_regions <desc> <region>...: the create-fleet calls ran in the regions
# listed, in order.
expect_fleet_regions() {
  local desc=$1 want got
  shift
  want=$(printf '%s\n' "$@")
  got=$(grep -E '^[a-z0-9-]+ ec2 create-fleet ' "$STUB_REGION_LOG" | cut -d' ' -f1)
  [ "$got" = "$want" ] || fail "$desc: create-fleet regions are [${got//$'\n'/; }], want [${want//$'\n'/; }]"
}
# fleet_arg <n> <flag>: the word after <flag> in create-fleet call number <n>.
fleet_arg() {
  grep '^aws ec2 create-fleet ' "$STUB_LOG" | sed -n "$1p" | grep -o -- "$2 [^ ]*" | head -n 1 | cut -d' ' -f2
}
# fleet_token_of <n>: the --client-token of create-fleet call number <n>.
fleet_token_of() {
  fleet_arg "$1" --client-token
}
# expect_pools <desc> <n> <pool>...: create-fleet call <n> offered exactly the pools
# listed ("<type> <subnet>"), in order, all from one launch template.
expect_pools() {
  local desc=$1 n=$2 configs want got
  shift 2
  configs=$(fleet_arg "$n" --launch-template-configs)
  want=$(printf '%s\n' "$@")
  got=$(jq -r '.[].Overrides[] | "\(.InstanceType) \(.SubnetId)"' <<<"$configs") || got=
  [ "$got" = "$want" ] || fail "$desc: create-fleet call $n pools are [${got//$'\n'/; }], want [${want//$'\n'/; }]"
  [ "$(jq 'length' <<<"$configs")" = 1 ] || fail "$desc: create-fleet call $n names more than one launch template"
}
# lt_field <n> <field>: field <field> of create-launch-template call <n> in lt-data.log:
# 1 its region, 2 its template name. lt_data <n>: that call's template data without its
# user-data. <n> may be $ for the last call.
lt_field() {
  sed -n "$1p" "$STUB_FIXTURES/lt-data.log" | cut -d' ' -f"$2"
}
lt_data() {
  sed -n "$1p" "$STUB_FIXTURES/lt-data.log" | cut -d' ' -f3-
}
# expect_lt <desc> <n> [<jq option>...] <jq test>: the template data of
# create-launch-template call <n> passes the jq test.
expect_lt() {
  local desc=$1 n=$2 data
  shift 2
  data=$(lt_data "$n")
  if [ -z "$data" ]; then
    fail "$desc: no create-launch-template call $n"
    return
  fi
  jq -e "$@" >/dev/null <<<"$data" || fail "$desc: launch template data fails ${*: -1}: $data"
}
# use_images <before> <after>: the describe-images lists from the named fixtures,
# before a rebuild and after the new AMI is registered.
use_images() {
  cp "$STUB_FIXTURES/$1.json" "$STUB_FIXTURES/images.json" || exit 1
  cp "$STUB_FIXTURES/$2.json" "$STUB_FIXTURES/images-after-register.json" || exit 1
}
# use_eu_images <before> <after>: as use_images, for Ireland's lists.
use_eu_images() {
  cp "$STUB_FIXTURES/eu-west-1/$1.json" "$STUB_FIXTURES/eu-west-1/images.json" || exit 1
  cp "$STUB_FIXTURES/eu-west-1/$2.json" "$STUB_FIXTURES/eu-west-1/images-after-register.json" || exit 1
}
# rebuild_run <ec2 args...>: runs the launcher in a case where an image rebuild
# is expected, which alone allows coldsnap and the image calls.
rebuild_run() {
  expect_rebuild=yes
  run "$@"
  expect_rebuild=no
}
# expect_rebuilt <desc> <toplevel basename>: the rebuild built the image, uploaded
# its file tagged fleet=ec2-base, registered it with the fleet tags and the
# image settings, waited for it, and ran the launch from the new AMI, all before
# any Tailscale call. A spot launch names the AMI in its launch template, an
# on-demand one on the run-instances command line.
expect_rebuilt() {
  local desc=$1 tl=$2 launch_call
  expect_fixed "nix build --no-link --print-out-paths /fixture/flake#ec2-base-image" "$desc builds the base image"
  expect_fixed "coldsnap --region us-west-2 upload --wait --no-progress --tag Key=fleet,Value=ec2-base $STUB_FIXTURES/nixos.raw" "$desc uploads the image file tagged fleet=ec2-base"
  expect_fixed "aws ec2 register-image" "$desc registers the snapshot"
  expect_fixed "--name ec2-base-$tl-" "$desc names the AMI from the toplevel"
  expect_fixed "--architecture x86_64" "$desc registers x86_64"
  expect_fixed "--virtualization-type hvm" "$desc registers hvm"
  expect_fixed "--root-device-name /dev/xvda" "$desc sets the root device name"
  expect_fixed "--ena-support" "$desc enables ENA"
  expect_fixed "--boot-mode legacy-bios" "$desc registers legacy-bios"
  expect_fixed "--block-device-mappings DeviceName=/dev/xvda,Ebs={SnapshotId=snap-0feed00000000001,VolumeType=gp3,DeleteOnTermination=true}" "$desc maps the uploaded snapshot to /dev/xvda"
  expect_fixed "--tag-specifications ResourceType=image,Tags=[{Key=fleet,Value=ec2-base},{Key=fleet-toplevel,Value=$tl}]" "$desc tags the AMI with the toplevel"
  expect_fixed "aws ec2 wait image-available --image-ids ami-registered0000004" "$desc waits for the new AMI"
  if grep -q '^aws ec2 create-launch-template ' "$STUB_LOG"; then
    expect_lt "$desc launches the new AMI" 1 '.ImageId == "ami-registered0000004"'
    launch_call="aws ec2 create-launch-template"
  else
    expect_fixed "--image-id ami-registered0000004" "$desc launches the new AMI"
    launch_call="aws ec2 run-instances"
  fi
  expect_order "$desc orders the image steps before the Tailscale call" \
    "nix build --no-link --print-out-paths /fixture/flake#ec2-base-image" \
    "coldsnap --region us-west-2 upload" \
    "aws ec2 register-image" \
    "aws ec2 wait image-available" \
    "api/v2/oauth/token" \
    "$launch_call"
}

# help: needs no credentials, reads classes from the flake, lists rules.
unset EC2_FLEET_AWS_ENV_FILE
run help
expect_status 0 "help"
expect_out 'fleet boxes in us-west-2 and eu-west-1$' "help names both fleet regions"
expect_out 'commonframe-gate .*c8a\.4xlarge' "help names commonframe-gate with its type"
expect_out 'muniment-runner .*m8a\.2xlarge' "help names muniment-runner with its type"
expect_out 'idleMinutes' "help states the idle rule"
expect_out 'maxHours' "help states the uptime rule"
expect_out 'load average' "help states the load rule"
expect_out 'ssh session' "help states the ssh rule"
expect_out 'busyCommand' "help states the busyCommand rule"
expect_out '128 vCPU' "help states the warden vCPU cap"
expect_out '`ec2 up` refuses a launch that would pass the 128 vCPU cap' "help names the up refusal at the warden cap"
expect_out 'fleet-max-hours' "help states the warden age rule"
expect_out 'ec2 up <class>' "help lists up <class>"
expect_out 'ec2 up --type' "help lists up --type"
expect_out 'ec2 up <class> \[--type <t>\]' "help lists up <class> with --type"
expect_out '^  --type <t> +EC2 instance type for an ad-hoc box; for a class' "help describes --type for a class"
expect_out '--spot' "help lists --spot"
expect_out '--spot-only' "help lists --spot-only"
expect_out '--override-input <input> <flake-url>' "help lists --override-input"
expect_out 'ec2 ls' "help lists ls"
expect_out 'ec2 down <name>' "help lists down"
expect_out 'ec2 help' "help lists help"
expect_log 'nix eval --json /fixture/flake#ec2Classes' "help reads classes from the flake"
expect_out '^  ec2 console <name> +print a fleet box' "help lists console <name>"
# The heartbeat facts the help states, each as one sentence.
r8_facts=(
  "writes \`ec2-fleet-heartbeat <epoch>\` to the serial console every 30 seconds"
  'terminates a running box at least 15 minutes up whose newest heartbeat is over 15 minutes old'
  'stopping or crashing the guard ends the box'
  'powers off a box unreachable (tailnet, sshd) or unable to start work (a user.slice unit) for 30 minutes'
  'works for up to an hour after the box ends'
)
for fact in "${r8_facts[@]}"; do
  expect_text "$OUT" "help states a heartbeat fact" "$fact"
done

# ls: every pending/running fleet=ec2 box, one row each, with prices.
export EC2_FLEET_AWS_ENV_FILE=$ENV_FILE
run ls
expect_status 0 "ls"
expect_out '^NAME +CLASS +TYPE +SPOT +AGE +ON-DEMAND/HR +SPOT/HR$' "ls header"
expect_out '^commonframe-gate-a1b +commonframe-gate +c8a\.4xlarge +yes +3h3[0-9]m +0\.9120000000 +0\.2100$' "ls row for the spot box with newest spot price"
expect_out '^ec2-x9z +adhoc +m8a\.large +no +0h0[3-9]m +0\.1000000000 +0\.0450$' "ls row for the on-demand pending box"
expect_no_out 'old-box|unrelated|i-0fixture00000003|i-0fixture00000004' "ls omits terminated and non-fleet boxes"
expect_log 'ec2 describe-instances' "ls lists instances"
expect_log 'pricing get-products --region us-east-1 --service-code AmazonEC2' "ls asks pricing in us-east-1"
expect_log 'Field=instanceType,Value=c8a\.4xlarge' "ls prices the spot box type"
expect_log 'Field=regionCode,Value=us-west-2' "ls prices in us-west-2"
expect_log 'Field=operatingSystem,Value=Linux' "ls prices Linux"
expect_log 'Field=tenancy,Value=Shared' "ls prices shared tenancy"
expect_log 'Field=preInstalledSw,Value=NA' "ls prices without preinstalled software"
expect_log 'Field=capacitystatus,Value=Used' "ls prices used capacity"
expect_log 'describe-spot-price-history .*--instance-types c8a\.4xlarge' "ls asks spot price for the box type"
expect_log 'describe-spot-price-history .*--availability-zone us-west-2a' "ls asks spot price in the box zone"
expect_log 'describe-spot-price-history .*Linux/UNIX' "ls asks Linux/UNIX spot price"
expect_no_log 'terminate-instances' "ls terminates nothing"

# ls lists the Ireland box after Oregon's rows, priced and spot-priced in eu-west-1.
expect_out '^ec2-irl7k +adhoc +m8a\.large +no +1h1[0-9]m +0\.1300000000 +0\.0510$' "ls row for the Ireland box priced in eu-west-1"
last_west=$(grep -n '^ec2-x9z ' "$OUT" | cut -d: -f1)
irl=$(grep -n '^ec2-irl7k ' "$OUT" | cut -d: -f1)
if [ -z "$last_west" ] || [ -z "$irl" ] || [ "$irl" -le "$last_west" ]; then
  fail "ls lists the Ireland box after all us-west-2 rows"
fi
expect_region "ls describes instances in eu-west-1" eu-west-1 "ec2 describe-instances"
expect_region "ls describes instances in us-west-2" us-west-2 "ec2 describe-instances"
expect_log 'Field=regionCode,Value=eu-west-1' "ls prices the Ireland box in eu-west-1"
expect_region "ls asks Ireland spot price in eu-west-1 for its zone" eu-west-1 \
  "describe-spot-price-history" "--instance-types m8a.large" "--availability-zone eu-west-1b"
expect_no_region "ls asks no Ireland zone in us-west-2" us-west-2 "--availability-zone eu-west-1b"
expect_region "ls asks Oregon spot price in us-west-2 for its zone" us-west-2 \
  "describe-spot-price-history" "--availability-zone us-west-2b"

# ls exits nonzero when any AWS call it depends on fails.
for failing in ec2-describe-instances pricing-get-products ec2-describe-spot-price-history; do
  : >"$STUB_FIXTURES/fail-$failing"
  run ls
  expect_nonzero "ls with $failing failing"
  rm -f "$STUB_FIXTURES/fail-$failing"
done

# ls exits nonzero when one region's call fails alone.
for failing in eu-west-1-ec2-describe-instances eu-west-1-pricing-get-products eu-west-1-ec2-describe-spot-price-history; do
  : >"$STUB_FIXTURES/fail-$failing"
  run ls
  expect_nonzero "ls with $failing failing"
  rm -f "$STUB_FIXTURES/fail-$failing"
done

# ls and down refuse to run without credentials, and call no AWS API.
unset EC2_FLEET_AWS_ENV_FILE
run ls
expect_nonzero "ls without EC2_FLEET_AWS_ENV_FILE"
expect_no_log '.' "ls without EC2_FLEET_AWS_ENV_FILE makes no stub call"
run down commonframe-gate-a1b
expect_nonzero "down without EC2_FLEET_AWS_ENV_FILE"
expect_no_log '.' "down without EC2_FLEET_AWS_ENV_FILE makes no stub call"
export EC2_FLEET_AWS_ENV_FILE=$work/missing.env
run ls
expect_nonzero "ls with a missing env file"
expect_no_log '.' "ls with a missing env file makes no stub call"

# down: terminates the one matching fleet box, and nothing else.
export EC2_FLEET_AWS_ENV_FILE=$ENV_FILE
run down commonframe-gate-a1b
expect_status 0 "down"
expect_log 'ec2 terminate-instances --instance-ids i-0fixture00000001$' "down terminates the matched instance id"
if [ "$(grep -c 'terminate-instances' "$STUB_LOG")" -ne 1 ]; then
  fail "down made more than one terminate-instances call"
fi

run down no-such-box
expect_nonzero "down of an unknown name"
expect_err 'no-such-box' "down of an unknown name names the box"
expect_no_log 'terminate-instances' "down of an unknown name terminates nothing"

run down old-box
expect_nonzero "down of a terminated box"
expect_no_log 'terminate-instances' "down of a terminated box terminates nothing"

# down: a box in either region is terminated in the region it runs in.
run down ec2-irl7k
expect_status 0 "down of the Ireland box"
expect_region "down terminates the Ireland box in eu-west-1" eu-west-1 "terminate-instances --instance-ids i-0ireland0000001"
expect_no_region "down of the Ireland box terminates nothing in us-west-2" us-west-2 "terminate-instances"
if [ "$(grep -c 'terminate-instances' "$STUB_LOG")" -ne 1 ]; then
  fail "down of the Ireland box made more than one terminate-instances call"
fi

run down commonframe-gate-a1b
expect_status 0 "down of the Oregon box"
expect_region "down terminates the Oregon box in us-west-2" us-west-2 "terminate-instances --instance-ids i-0fixture00000001"
expect_no_region "down of the Oregon box terminates nothing in eu-west-1" eu-west-1 "terminate-instances"

# down: one name held by a box in each region terminates nothing.
cp "$STUB_FIXTURES/eu-west-1/instances.json" "$work/ireland-instances.json"
cat >"$STUB_FIXTURES/eu-west-1/instances.json" <<FIXTURE
{"Reservations":[{"Instances":[
  {"InstanceId":"i-0ireland0000002","InstanceType":"c8a.large","CpuOptions":{"CoreCount":1,"ThreadsPerCore":2},"State":{"Name":"running"},"LaunchTime":"$t_irl","Placement":{"AvailabilityZone":"eu-west-1a"},"Tags":[{"Key":"Name","Value":"commonframe-gate-a1b"},{"Key":"fleet","Value":"ec2"},{"Key":"fleet-class","Value":"commonframe-gate"}]}
]}]}
FIXTURE
run down commonframe-gate-a1b
expect_nonzero "down of a name held in both regions"
expect_err 'more than one fleet box named commonframe-gate-a1b' "down of a name held in both regions names the ambiguity"
expect_no_log 'terminate-instances' "down of a name held in both regions terminates nothing"
cp "$work/ireland-instances.json" "$STUB_FIXTURES/eu-west-1/instances.json"

# down: a failed lookup in either region terminates nothing and exits nonzero.
inject eu-west-1-ec2-describe-instances
run down commonframe-gate-a1b
expect_nonzero "down with eu-west-1 describe-instances failing"
expect_no_log 'terminate-instances' "down with eu-west-1 describe-instances failing terminates nothing"
clear_faults
inject us-west-2-ec2-describe-instances
run down ec2-irl7k
expect_nonzero "down with us-west-2 describe-instances failing"
expect_no_log 'terminate-instances' "down with us-west-2 describe-instances failing terminates nothing"
clear_faults

# console: prints a fleet box's serial console. The name is looked up in both
# regions, terminated boxes included. A live match is read with --latest. With no
# live match the newest terminated box is read, and a call without --latest follows
# when the --latest call errors or prints no text.
cp "$STUB_FIXTURES/instances.json" "$work/console-oregon.json"
cp "$STUB_FIXTURES/eu-west-1/instances.json" "$work/console-ireland.json"
cat >"$STUB_FIXTURES/instances.json" <<FIXTURE
{"Reservations":[{"Instances":[
  {"InstanceId":"i-0console000000001","State":{"Name":"running"},"LaunchTime":"$t_running","Placement":{"AvailabilityZone":"us-west-2a"},"Tags":[{"Key":"Name","Value":"live-box"},{"Key":"fleet","Value":"ec2"}]},
  {"InstanceId":"i-0console000000002","State":{"Name":"terminated"},"LaunchTime":"$t_running","Placement":{"AvailabilityZone":"us-west-2a"},"Tags":[{"Key":"Name","Value":"ended-box"},{"Key":"fleet","Value":"ec2"}]},
  {"InstanceId":"i-0console000000003","State":{"Name":"terminated"},"LaunchTime":"$t_old","Placement":{"AvailabilityZone":"us-west-2a"},"Tags":[{"Key":"Name","Value":"gone-box"},{"Key":"fleet","Value":"ec2"}]},
  {"InstanceId":"i-0console000000005","State":{"Name":"running"},"LaunchTime":"$t_running","Placement":{"AvailabilityZone":"us-west-2a"},"Tags":[{"Key":"Name","Value":"twice-box"},{"Key":"fleet","Value":"ec2"}]},
  {"InstanceId":"i-0console000000006","State":{"Name":"terminated"},"LaunchTime":"$t_running","Placement":{"AvailabilityZone":"us-west-2a"},"Tags":[{"Key":"Name","Value":"ghost-box"},{"Key":"fleet","Value":"other"}]},
  {"InstanceId":"i-0console000000008","State":{"Name":"running"},"LaunchTime":"$t_running","Placement":{"AvailabilityZone":"us-west-2a"},"Tags":[{"Key":"Name","Value":"mixed-box"},{"Key":"fleet","Value":"ec2"}]},
  {"InstanceId":"i-0console000000010","State":{"Name":"terminated"},"LaunchTime":"$t_running","Placement":{"AvailabilityZone":"us-west-2a"},"Tags":[{"Key":"Name","Value":"fresh-ended"},{"Key":"fleet","Value":"ec2"}]}
]}]}
FIXTURE
cat >"$STUB_FIXTURES/eu-west-1/instances.json" <<FIXTURE
{"Reservations":[{"Instances":[
  {"InstanceId":"i-0console000000004","State":{"Name":"terminated"},"LaunchTime":"$t_irl","Placement":{"AvailabilityZone":"eu-west-1b"},"Tags":[{"Key":"Name","Value":"gone-box"},{"Key":"fleet","Value":"ec2"}]},
  {"InstanceId":"i-0console000000007","State":{"Name":"running"},"LaunchTime":"$t_running","Placement":{"AvailabilityZone":"eu-west-1b"},"Tags":[{"Key":"Name","Value":"twice-box"},{"Key":"fleet","Value":"ec2"}]},
  {"InstanceId":"i-0console000000009","State":{"Name":"terminated"},"LaunchTime":"$t_irl","Placement":{"AvailabilityZone":"eu-west-1b"},"Tags":[{"Key":"Name","Value":"mixed-box"},{"Key":"fleet","Value":"ec2"}]}
]}]}
FIXTURE
printf 'LIVE-OREGON-CONSOLE\n' >"$STUB_FIXTURES/console-i-0console000000001.latest"
: >"$STUB_FIXTURES/console-i-0console000000002.latest-fail"
printf 'ENDED-BOX-PLAIN-CONSOLE\n' >"$STUB_FIXTURES/console-i-0console000000002"
printf 'GONE-IRELAND-PLAIN-CONSOLE\n' >"$STUB_FIXTURES/eu-west-1/console-i-0console000000004"
printf 'MIXED-LIVE-CONSOLE\n' >"$STUB_FIXTURES/console-i-0console000000008.latest"
printf 'MIXED-ENDED-CONSOLE\n' >"$STUB_FIXTURES/eu-west-1/console-i-0console000000009.latest"
printf 'FRESH-ENDED-LATEST-CONSOLE\n' >"$STUB_FIXTURES/console-i-0console000000010.latest"
printf 'FRESH-ENDED-PLAIN-CONSOLE\n' >"$STUB_FIXTURES/console-i-0console000000010"

export EC2_FLEET_AWS_ENV_FILE=$ENV_FILE
run console live-box
expect_status 0 "console of a live box"
expect_out '^LIVE-OREGON-CONSOLE$' "console of a live box prints its console text"
expect_region "console of a live box reads it with --latest in its region" us-west-2 \
  "get-console-output --instance-id i-0console000000001 --latest"
expect_no_log 'get-console-output --instance-id i-0console000000001 --query' "console of a live box makes no call without --latest"

run console ended-box
expect_status 0 "console of a terminated box"
expect_out '^ENDED-BOX-PLAIN-CONSOLE$' "console of a terminated box prints the call without --latest when --latest errors"
expect_order "console of a terminated box asks with --latest before without it" \
  "get-console-output --instance-id i-0console000000002 --latest" \
  "get-console-output --instance-id i-0console000000002 --query"
expect_region "console of a terminated box asks without --latest in its region" us-west-2 \
  "get-console-output --instance-id i-0console000000002 --query"

run console gone-box
expect_status 0 "console of the newest terminated box"
expect_out '^GONE-IRELAND-PLAIN-CONSOLE$' "console of a terminated box prints the call without --latest when --latest prints no text"
expect_no_out 'None' "console of a terminated box prints no None"
expect_region "console of the newest terminated box reads the Ireland box with --latest" eu-west-1 \
  "get-console-output --instance-id i-0console000000004 --latest"
expect_region "console of the newest terminated box reads the Ireland box without --latest" eu-west-1 \
  "get-console-output --instance-id i-0console000000004 --query"
expect_no_log 'get-console-output --instance-id i-0console000000003' "console of the newest terminated box reads no older box"

# A live box wins over a newer terminated box of the same name.
run console mixed-box
expect_status 0 "console of a name held by a live box and a newer terminated box"
expect_out '^MIXED-LIVE-CONSOLE$' "console of a name held by a live and a terminated box prints the live box's console"
expect_region "console of a name held by a live and a terminated box reads the live box with --latest" us-west-2 \
  "get-console-output --instance-id i-0console000000008 --latest"
expect_no_log 'get-console-output --instance-id i-0console000000009' "console of a name held by a live and a terminated box reads no terminated box"

# A terminated box whose --latest call prints text needs no second call.
run console fresh-ended
expect_status 0 "console of a terminated box whose --latest call prints text"
expect_out '^FRESH-ENDED-LATEST-CONSOLE$' "console of a terminated box prints its --latest text"
expect_no_out 'FRESH-ENDED-PLAIN-CONSOLE' "console of a terminated box whose --latest call prints text prints no other text"
expect_no_log 'get-console-output --instance-id i-0console000000010 --query' "console of a terminated box whose --latest call prints text makes no call without --latest"

run console twice-box
expect_nonzero "console of a name held by two live boxes"
expect_err 'more than one fleet box named twice-box' "console of a name held by two live boxes names the box"
expect_no_log 'get-console-output' "console of a name held by two live boxes reads no console"

run console ghost-box
expect_nonzero "console of a name with no fleet box"
expect_err 'no fleet box named ghost-box' "console of a name with no fleet box names the box"
expect_no_log 'get-console-output' "console of a name with no fleet box reads no console"

run console
expect_nonzero "console without a name"
expect_err 'usage: ec2 console <name>' "console without a name prints the usage"
expect_no_log '.' "console without a name makes no stub call"

inject us-west-2-ec2-describe-instances
run console live-box
expect_nonzero "console with us-west-2 describe-instances failing"
expect_no_log 'get-console-output' "console with us-west-2 describe-instances failing reads no console"
clear_faults

inject eu-west-1-ec2-describe-instances
run console gone-box
expect_nonzero "console of the newest box with eu-west-1 describe-instances failing"
expect_no_log 'get-console-output' "console with eu-west-1 describe-instances failing reads no older box"
clear_faults

: >"$STUB_FIXTURES/console-i-0console000000001.latest-fail"
run console live-box
expect_nonzero "console of a live box whose --latest call fails"
expect_no_log 'get-console-output --instance-id i-0console000000001 --query' "console of a live box whose --latest call fails makes no call without --latest"
rm -f "$STUB_FIXTURES/console-i-0console000000001.latest-fail"

inject us-west-2-ec2-get-console-output
run console ended-box
expect_nonzero "console of a terminated box whose both calls fail"
expect_log 'get-console-output --instance-id i-0console000000002 --query' "console of a terminated box whose both calls fail still asks without --latest"
clear_faults

unset EC2_FLEET_AWS_ENV_FILE
run console live-box
expect_nonzero "console without EC2_FLEET_AWS_ENV_FILE"
expect_no_log '.' "console without EC2_FLEET_AWS_ENV_FILE makes no stub call"
export EC2_FLEET_AWS_ENV_FILE=$ENV_FILE

rm -f "$STUB_FIXTURES"/console-*
cp "$work/console-oregon.json" "$STUB_FIXTURES/instances.json"
cp "$work/console-ireland.json" "$STUB_FIXTURES/eu-west-1/instances.json"

# up: bad arguments are refused before any AWS, Tailscale, ssh or nix build call.
export EC2_FLEET_AWS_ENV_FILE=$ENV_FILE
export EC2_FLEET_TS_ENV_FILE=$TS_ENV_FILE
unset EC2_FLEET_READY_TIMEOUT
for args in "" "--type c8a.large" "--type c8a.large --disk 0" "--type c8a.large --disk 20x" \
  "commonframe-gate --spot" "commonframe-gate extra" "--type c8a.large --disk 20 commonframe-gate" \
  "commonframe-gate --type c8a.large --disk 20" "commonframe-gate --type c8a.large --spot" \
  "commonframe-gate --override-input halmasuit" "commonframe-gate --override-input" \
  "--type c8a.large --disk 20 --override-input halmasuit git+file:///fixture/halmasuit"; do
  run up $args
  expect_nonzero "up $args"
  expect_no_log '^(aws|curl|ssh) |nix build' "up $args calls no AWS, Tailscale, ssh or nix build"
done

run up commonframe-gate --type ""
expect_nonzero "up commonframe-gate with an empty --type"
expect_no_log '^(aws|curl|ssh) |nix build' "up commonframe-gate with an empty --type calls no AWS, Tailscale, ssh or nix build"

run up commonframe-gate --override-input halmasuit ""
expect_nonzero "up with an empty override URL"
expect_no_log '^(aws|curl|ssh) |nix build' "up with an empty override URL calls no AWS, Tailscale, ssh or nix build"

run up nosuch-class
expect_nonzero "up with an unknown class"
expect_err 'unknown class: nosuch-class' "up names the unknown class"
expect_no_log '^(aws|curl|ssh) |nix build' "up with an unknown class calls no AWS, Tailscale, ssh or nix build"

unset EC2_FLEET_TS_ENV_FILE
run up commonframe-gate
expect_nonzero "up without EC2_FLEET_TS_ENV_FILE"
expect_no_log '^(aws|curl|ssh) |run-instances' "up without EC2_FLEET_TS_ENV_FILE launches nothing"
export EC2_FLEET_TS_ENV_FILE=$TS_ENV_FILE

unset EC2_FLEET_AWS_ENV_FILE
run up commonframe-gate
expect_nonzero "up without EC2_FLEET_AWS_ENV_FILE"
expect_no_log '^(aws|curl|ssh) ' "up without EC2_FLEET_AWS_ENV_FILE calls no AWS or Tailscale API"
export EC2_FLEET_AWS_ENV_FILE=$ENV_FILE

export EC2_FLEET_READY_TIMEOUT=soon
run up --type c8a.large --disk 20
expect_nonzero "up with a non-numeric EC2_FLEET_READY_TIMEOUT"
expect_no_fixed 'run-instances' "up with a non-numeric EC2_FLEET_READY_TIMEOUT launches nothing"
unset EC2_FLEET_READY_TIMEOUT

# up with no base AMI: the image is built, registered and launched from, and
# nothing is pruned because the new AMI is the only one.
use_images images-none images-registered-only
rebuild_run up commonframe-gate
expect_status 0 "up with no base AMI"
expect_out '^commonframe-gate-[a-z0-9]{3} ready$' "up with no base AMI prints the ready line"
name=$(sed -n 's/ ready$//p' "$OUT")
expect_rebuilt "up with no base AMI" fixture-toplevel-base
expect_userdata "up with no base AMI" "$name"
expect_no_fixed "deregister-image" "up with no base AMI deregisters nothing"
expect_no_fixed "delete-snapshot" "up with no base AMI deletes no snapshot"
expect_no_fixed "terminate-instances" "up with no base AMI terminates nothing on success"

# up on a toplevel mismatch: the newest AMI tags a different toplevel, so the
# image is rebuilt. The two oldest base AMIs are deregistered and their
# snapshots deleted; the newest AMI and the previous newest are kept.
use_images images-stale images-registered
rebuild_run up commonframe-gate
expect_status 0 "up on a toplevel mismatch"
expect_out '^commonframe-gate-[a-z0-9]{3} ready$' "up on a toplevel mismatch prints the ready line"
name=$(sed -n 's/ ready$//p' "$OUT")
expect_rebuilt "up on a toplevel mismatch" fixture-toplevel-base
expect_userdata "up on a toplevel mismatch" "$name"
expect_fixed "aws ec2 deregister-image --image-id ami-middle00000002" "up on a mismatch deregisters the second-oldest base AMI"
expect_fixed "aws ec2 deregister-image --image-id ami-oldest000000001" "up on a mismatch deregisters the oldest base AMI"
expect_no_fixed "deregister-image --image-id ami-latest00000003" "up on a mismatch keeps the previous newest AMI"
expect_no_fixed "deregister-image --image-id ami-registered0000004" "up on a mismatch keeps the new AMI"
expect_fixed "aws ec2 delete-snapshot --snapshot-id snap-0a1d00000000012" "up on a mismatch deletes the snapshot of the second-oldest AMI"
expect_fixed "aws ec2 delete-snapshot --snapshot-id snap-0a1d00000000011" "up on a mismatch deletes the snapshot of the oldest AMI"
expect_no_fixed "delete-snapshot --snapshot-id snap-0a1d00000000013" "up on a mismatch keeps the snapshot of the previous newest AMI"
expect_no_fixed "delete-snapshot --snapshot-id snap-0feed00000000001" "up on a mismatch keeps the snapshot of the new AMI"
expect_order "up on a mismatch prunes after the new AMI is available and before launch" \
  "aws ec2 wait image-available" \
  "aws ec2 deregister-image --image-id ami-middle00000002" \
  "aws ec2 delete-snapshot --snapshot-id snap-0a1d00000000012" \
  "aws ec2 deregister-image --image-id ami-oldest000000001" \
  "aws ec2 delete-snapshot --snapshot-id snap-0a1d00000000011" \
  "aws ec2 create-launch-template"

# ad-hoc up on a mismatch rebuilds the same way and launches the new AMI.
use_images images-stale images-registered
rebuild_run up --type m8a.large --disk 20
expect_status 0 "ad-hoc up on a toplevel mismatch"
expect_rebuilt "ad-hoc up on a toplevel mismatch" fixture-toplevel-base
expect_no_fixed "nix copy" "ad-hoc up on a mismatch copies nothing"

# A rebuild keeps every base AMI created within the last 24 hours. Three recent
# AMIs carry other toplevels, so none is one of the newest two once the new AMI
# is registered; the prune must still leave all of them and their snapshots.
t_recent1=$(date -u -d '3 hours ago' +%Y-%m-%dT%H:%M:%S.000Z)
t_recent2=$(date -u -d '2 hours ago' +%Y-%m-%dT%H:%M:%S.000Z)
t_recent3=$(date -u -d '1 hour ago' +%Y-%m-%dT%H:%M:%S.000Z)
t_registered=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
recent_rows='{"ImageId":"ami-recent00000001","State":"available","CreationDate":"'$t_recent1'","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-middle"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0a1d00000000021"}}]},
{"ImageId":"ami-recent00000002","State":"available","CreationDate":"'$t_recent2'","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-latest"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0a1d00000000022"}}]},
{"ImageId":"ami-recent00000003","State":"available","CreationDate":"'$t_recent3'","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-other"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0a1d00000000023"}}]}'
printf '{"Images":[\n%s\n]}\n' "$recent_rows" >"$STUB_FIXTURES/images-recent.json"
printf '{"Images":[\n%s,\n%s\n]}\n' "$recent_rows" \
  '{"ImageId":"ami-registered0000004","State":"available","CreationDate":"'$t_registered'","Tags":[{"Key":"fleet","Value":"ec2-base"},{"Key":"fleet-toplevel","Value":"fixture-toplevel-base"}],"BlockDeviceMappings":[{"DeviceName":"/dev/xvda","Ebs":{"SnapshotId":"snap-0feed00000000001"}}]}' \
  >"$STUB_FIXTURES/images-recent-registered.json"
use_images images-recent images-recent-registered
rebuild_run up commonframe-gate
expect_status 0 "up with three base AMIs made in the last 24 hours"
expect_no_fixed "deregister-image" "up with recent base AMIs deregisters no base AMI made in the last 24 hours"
expect_no_fixed "delete-snapshot" "up with recent base AMIs deletes no snapshot of a base AMI made in the last 24 hours"

# An image or snapshot the prune finds already gone is counted as pruned, and the
# launch goes on. A gone-<id> file names the code the stub answers for <id>.
use_images images-stale images-registered
echo InvalidAMIID.Unavailable >"$STUB_FIXTURES/gone-ami-middle00000002"
echo InvalidAMIID.NotFound >"$STUB_FIXTURES/gone-ami-oldest000000001"
echo InvalidSnapshot.NotFound >"$STUB_FIXTURES/gone-snap-0a1d00000000011"
rebuild_run up commonframe-gate
rm -f "$STUB_FIXTURES"/gone-*
expect_status 0 "up when the prune finds images and a snapshot already gone"
expect_out '^commonframe-gate-[a-z0-9]{3} ready$' "up when the prune finds images already gone prints the ready line"
name=$(sed -n 's/ ready$//p' "$OUT")
[ "$(tail -n 1 "$OUT")" = "$name ready" ] || fail "up when the prune finds images already gone: the ready line is not the last stdout line"

# A newest base AMI that is still pending is never launched. Here the newest
# available AMI carries another toplevel, so the image is rebuilt instead.
use_images images-pending-newest images-registered-only
rebuild_run up commonframe-gate
expect_status 0 "up with a pending newest base AMI"
expect_out '^commonframe-gate-[a-z0-9]{3} ready$' "up with a pending newest base AMI prints the ready line"
expect_rebuilt "up with a pending newest base AMI" fixture-toplevel-base
expect_lt "up with a pending newest base AMI never launches it" 1 '.ImageId != "ami-pending000000005"'

# A newest base AMI that is still pending does not hide an older available AMI
# that matches the toplevel: that older AMI is launched and nothing is rebuilt.
use_images images-pending-match images-registered-only
run up commonframe-gate
expect_status 0 "up with a pending newest base AMI and an older matching one"
expect_lt "up launches the older available base AMI, never the pending one" 1 '.ImageId == "ami-available00000006"'

# A failure in the image build, upload, register or AMI wait stops before
# Tailscale and any launch call, and exits nonzero. A failure in the prune also
# stops the launch. A register failure deletes the snapshot it uploaded, since
# no AMI uses it. A failed AMI wait deregisters the AMI it registered and then
# deletes its snapshot.
use_images images-stale images-registered
for fault in nix-image coldsnap ec2-register-image ec2-wait ec2-deregister-image ec2-delete-snapshot; do
  inject "$fault"
  rebuild_run up commonframe-gate
  expect_nonzero "up on a mismatch with $fault failing"
  expect_no_launch "up on a mismatch with $fault failing"
  expect_no_fixed "api/v2" "up on a mismatch with $fault failing asks Tailscale nothing"
  expect_no_fixed "wait instance-running" "up on a mismatch with $fault failing waits for no instance"
  expect_no_fixed "terminate-instances" "up on a mismatch with $fault failing terminates nothing"
  case "$fault" in
    nix-image) expect_no_fixed "coldsnap" "up with nix-image failing uploads nothing" ;;
    coldsnap) expect_no_fixed "register-image" "up with coldsnap failing registers nothing" ;;
    ec2-register-image)
      expect_fixed "aws ec2 delete-snapshot --snapshot-id snap-0feed00000000001" "up with register-image failing deletes the unused snapshot"
      ;;
    ec2-wait)
      expect_order "up with the image wait failing deregisters the new AMI, then deletes its snapshot" \
        "aws ec2 wait image-available --image-ids ami-registered0000004" \
        "aws ec2 deregister-image --image-id ami-registered0000004" \
        "aws ec2 delete-snapshot --snapshot-id snap-0feed00000000001"
      ;;
  esac
  clear_faults
done

# up: a missing security group or AWS lookup stops before launch.
use_images images-full images-registered-only

cp "$STUB_FIXTURES/security-groups-none.json" "$STUB_FIXTURES/security-groups.json"
run up commonframe-gate
expect_nonzero "up with no ec2-sg security group"
expect_err 'no ec2-sg security group' "up with no security group names the missing group"
expect_no_launch "up with no security group"
cp "$STUB_FIXTURES/security-groups-full.json" "$STUB_FIXTURES/security-groups.json"

inject ec2-describe-images
run up commonframe-gate
expect_nonzero "up with describe-images failing"
expect_no_launch "up with describe-images failing"
clear_faults

inject ec2-describe-instance-type-offerings
run up commonframe-gate
expect_nonzero "up with the zone listing failing"
expect_no_launch "up with the zone listing failing"
expect_no_fixed 'api/v2' "up with the zone listing failing asks Tailscale nothing"
clear_faults

inject nix-build
run up commonframe-gate
expect_nonzero "up with nix build failing"
expect_no_launch "up with nix build failing"
expect_no_fixed 'api/v2' "up with nix build failing asks Tailscale nothing"
clear_faults

# up commonframe-gate: spot class, newest AMI, tailnet key, deploy and switch. The spot
# launch is one instant EC2 Fleet request in Oregon, the one region offering the type,
# over a pool for each zone offering it, named by the zone's default subnet. The
# request launches from a launch template made for it, which carries the box's
# settings and user-data and is deleted once the request returns.
use_images images-full images-registered-only
run up commonframe-gate
expect_status 0 "up commonframe-gate"
expect_out '^commonframe-gate-[a-z0-9]{3} ready$' "up commonframe-gate prints the ready line"
name=$(sed -n 's/ ready$//p' "$OUT")
TL=/nix/store/fixture-toplevel-commonframe-gate
tok=$(fleet_token_of 1)
template=$(lt_field 1 2)

expect_fixed "nix build --no-link --print-out-paths /fixture/flake#nixosConfigurations.ec2-commonframe-gate.config.system.build.toplevel" "up builds the class toplevel"
expect_fixed "nix build --no-link --print-out-paths /fixture/flake#nixosConfigurations.ec2-base.config.system.build.toplevel" "up builds the base toplevel to compare"
expect_no_fixed "ec2-base-image" "up on a matching AMI builds no base image"
expect_no_fixed "aws ec2 register-image" "up on a matching AMI registers nothing"
expect_fixed "curl --config - -fsS https://api.tailscale.com/api/v2/oauth/token" "up asks Tailscale for an OAuth token"
expect_fixed "-d $BODY https://api.tailscale.com/api/v2/tailnet/-/keys" "up asks for a key with the exact body"
expect_fixed "aws ec2 describe-instance-type-offerings --output json --location-type availability-zone" "up lists the zones offering the type"
expect_region "up reads Oregon's default subnets" us-west-2 "ec2 describe-subnets" "Name=default-for-az,Values=true"
expect_no_log '^aws ec2 run-instances ' "up commonframe-gate makes no run-instances call"

# The launch template, made in Oregon from a file.
expect_fleet_count "up commonframe-gate" 1
[ "$(lt_field 1 1)" = us-west-2 ] || fail "up commonframe-gate: the launch template was made in $(lt_field 1 1), want us-west-2"
case $template in
  "ec2-fleet-$name-${tok:0:8}") ;;
  *) fail "up commonframe-gate: launch template name $template is not ec2-fleet-$name-<token prefix>" ;;
esac
expect_region "up makes the launch template in us-west-2 from a file, tagged fleet=ec2" us-west-2 \
  "ec2 create-launch-template" "--launch-template-name $template" "--launch-template-data file://" \
  "--tag-specifications ResourceType=launch-template,Tags=[{Key=fleet,Value=ec2},{Key=Name,Value=$name}]"
lt_tok=$(grep '^aws ec2 create-launch-template ' "$STUB_LOG" | grep -o -- '--client-token [^ ]*' | cut -d' ' -f2)
[ -n "$lt_tok" ] && [ "$lt_tok" != "$tok" ] || fail "up commonframe-gate: create-launch-template carries no client token of its own"
expect_lt "up launches the newest base AMI" 1 '.ImageId == "ami-newest00000002"'
expect_lt "up sizes the gp3 root volume and deletes it on termination" 1 \
  '.BlockDeviceMappings == [{"DeviceName": "/dev/xvda", "Ebs": {"VolumeSize": 80, "VolumeType": "gp3", "DeleteOnTermination": true}}]'
expect_lt "up attaches the ec2-fleet group with a public address" 1 \
  '.NetworkInterfaces == [{"DeviceIndex": 0, "AssociatePublicIpAddress": true, "Groups": ["sg-0fixture0000001"]}]'
expect_lt "up requires IMDSv2 with hop limit 1" 1 \
  '.MetadataOptions == {"HttpTokens": "required", "HttpPutResponseHopLimit": 1, "HttpEndpoint": "enabled"}'
expect_lt "up terminates on shutdown" 1 '.InstanceInitiatedShutdownBehavior == "terminate"'
expect_lt "up tags the instance in the template" 1 \
  --arg n "$name" --arg t "$tok" '(.TagSpecifications[] | select(.ResourceType == "instance") | .Tags) == [{"Key": "Name", "Value": $n}, {"Key": "fleet", "Value": "ec2"}, {"Key": "fleet-class", "Value": "commonframe-gate"}, {"Key": "fleet-max-hours", "Value": "24"}, {"Key": "fleet-launch", "Value": $t}]'
expect_lt "up tags the volume in the template" 1 \
  --arg n "$name" '(.TagSpecifications[] | select(.ResourceType == "volume") | .Tags) == [{"Key": "fleet", "Value": "ec2"}, {"Key": "Name", "Value": $n}]'
expect_lt "up launches with no key pair, instance profile or market options in the template" 1 \
  'has("KeyName") or has("IamInstanceProfile") or has("InstanceMarketOptions") or has("InstanceType") | not'
expect_lt "up's template names no subnet, leaving the pools to place the box" 1 '[.NetworkInterfaces[] | has("SubnetId")] | any | not'
expect_userdata "up commonframe-gate" "$name"

# The fleet request: instant, one spot box, price-capacity-optimized, a pool per zone.
expect_region "up asks for one spot box with an instant fleet in us-west-2" us-west-2 \
  "ec2 create-fleet" "--type instant" "--client-token $tok" \
  "--target-capacity-specification TotalTargetCapacity=1,DefaultTargetCapacityType=spot" \
  "--spot-options AllocationStrategy=price-capacity-optimized,InstanceInterruptionBehavior=terminate"
[ "$(fleet_arg 1 --launch-template-configs | jq -r '.[0].LaunchTemplateSpecification | "\(.LaunchTemplateId) \(.Version)"')" = "lt-0oregon000000001 1" ] ||
  fail "up commonframe-gate: the fleet does not launch version 1 of the template it made"
expect_pools "up commonframe-gate offers every zone offering its type, by default subnet" 1 \
  "c8a.4xlarge subnet-0oregon2a" "c8a.4xlarge subnet-0oregon2b" "c8a.4xlarge subnet-0oregon2c"
expect_fixed "ResourceType=fleet,Tags=[{Key=fleet,Value=ec2},{Key=Name,Value=$name}]" "up tags the fleet"
expect_fixed "ResourceType=instance,Tags=[{Key=Name,Value=$name},{Key=fleet,Value=ec2},{Key=fleet-class,Value=commonframe-gate},{Key=fleet-max-hours,Value=24},{Key=fleet-launch,Value=$tok}]" "up tags the instance on the request"
expect_fixed "ResourceType=volume,Tags=[{Key=fleet,Value=ec2},{Key=Name,Value=$name}]" "up tags the volume on the request"
expect_no_fixed "subnet-0private2a" "up offers no subnet that is not its zone's default"
expect_region "up deletes the launch template in us-west-2" us-west-2 \
  "ec2 delete-launch-template --launch-template-name $template"
expect_no_log "Name=tag:fleet-launch" "up commonframe-gate looks up no box by its fleet-launch tag on success"

expect_out '^market spot us-west-2a$' "up prints the spot market line of the zone the fleet launched in"
[ "$(tail -n 1 "$OUT")" = "$name ready" ] || fail "up commonframe-gate: the ready line is not the last stdout line"
expect_order "up orders the launch and deploy steps" \
  "api/v2/oauth/token" \
  "api/v2/tailnet/-/keys" \
  "aws ec2 create-launch-template" \
  "aws ec2 create-fleet" \
  "aws ec2 delete-launch-template --launch-template-name $template" \
  "aws ec2 wait instance-running --instance-ids i-0launched00000001" \
  "joshsymonds@$name true" \
  "nix copy --no-check-sigs --substitute-on-destination --to ssh-ng://joshsymonds@$name $TL" \
  "joshsymonds@$name sudo nix-env -p /nix/var/nix/profiles/system --set $TL" \
  "joshsymonds@$name sudo $TL/bin/switch-to-configuration switch"
expect_no_fixed "switch-to-configuration boot" "up commonframe-gate boots nothing"
expect_no_fixed "systemctl reboot" "up commonframe-gate reboots nothing"
expect_fixed "-o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=$XDG_STATE_HOME/ec2-fleet/known_hosts" "up sets the ssh host-key options"
[ -d "$XDG_STATE_HOME/ec2-fleet" ] || fail "up did not create the ec2-fleet state directory"
grep -F -q "UserKnownHostsFile=$XDG_STATE_HOME/ec2-fleet/known_hosts" "$STUB_FIXTURES/nix-sshopts.seen" || fail "up did not pass the host-key options to nix copy"
# Every launcher ssh call and the nix copy disable mux, so the launcher never
# leaves a ControlMaster connected to a box.
grep -F -q -- "-o ControlMaster=no" "$STUB_FIXTURES/nix-sshopts.seen" || fail "up did not pass ControlMaster=no to nix copy"
grep -F -q -- "-o ControlPath=none" "$STUB_FIXTURES/nix-sshopts.seen" || fail "up did not pass ControlPath=none to nix copy"
mux_calls=$(grep -E '^ssh ' "$STUB_LOG" | grep -F -- "joshsymonds@$name")
[ "$(printf '%s\n' "$mux_calls" | grep -c .)" -eq 3 ] || fail "up made an unexpected number of ssh calls to $name"
while IFS= read -r call; do
  case $call in *"-o ControlMaster=no"*) ;; *) fail "ssh call without ControlMaster=no: $call" ;; esac
  case $call in *"-o ControlPath=none"*) ;; *) fail "ssh call without ControlPath=none: $call" ;; esac
done <<<"$mux_calls"
expect_no_fixed "terminate-instances" "up commonframe-gate terminates nothing on success"

# A spot cache class carries the cache instance profile, its disk and its max hours in
# its launch template.
run up cache-gate
expect_status 0 "up cache-gate"
expect_out '^cache-gate-[a-z0-9]{3} ready$' "up cache-gate prints the ready line"
expect_lt "up cache-gate launches with the cache instance profile" 1 '.IamInstanceProfile == {"Name": "ec2-fleet-cache"}'
expect_lt "up cache-gate sizes its root volume" 1 '.BlockDeviceMappings[0].Ebs.VolumeSize == 200'
expect_lt "up cache-gate tags its max hours" 1 \
  '[.TagSpecifications[] | select(.ResourceType == "instance") | .Tags[] | select(.Key == "fleet-max-hours") | .Value] == ["6"]'
expect_fixed "{Key=fleet-max-hours,Value=6}" "up cache-gate tags its max hours on the request"
expect_no_fixed "--iam-instance-profile" "up cache-gate names no instance profile on a command line"

# up commonframe-gate --type c8a.8xlarge: the class's box on another type. The type's
# zones and scores are read and the fleet offers that type alone, in the region scored
# highest; the name, fleet-class tag, fleet-max-hours and volume size stay the class's.
use_images images-full images-registered-only
run up commonframe-gate --type c8a.8xlarge
expect_status 0 "up commonframe-gate --type c8a.8xlarge"
expect_out '^commonframe-gate-[a-z0-9]{3} ready$' "up commonframe-gate --type prints the ready line"
name=$(sed -n 's/ ready$//p' "$OUT")
expect_log 'describe-instance-type-offerings .*Values=c8a\.8xlarge' "up --type lists the zones offering the type"
expect_region "up --type lists the zones in us-west-2" us-west-2 "describe-instance-type-offerings" "Values=c8a.8xlarge"
expect_region "up --type lists the zones in eu-west-1" eu-west-1 "describe-instance-type-offerings" "Values=c8a.8xlarge"
expect_region "up --type scores the spot regions for the type" us-west-2 \
  "get-spot-placement-scores" "--region-names us-west-2 eu-west-1" "--instance-types c8a.8xlarge --target-capacity 1"
expect_no_log 'pricing get-products' "up --type reads no on-demand price when spot launches"
expect_fleet_regions "up --type launches in us-west-2, scored highest" us-west-2
expect_pools "up --type offers the type in every Oregon zone" 1 \
  "c8a.8xlarge subnet-0oregon2a" "c8a.8xlarge subnet-0oregon2b" "c8a.8xlarge subnet-0oregon2c"
expect_no_log 'c8a\.4xlarge' "up --type calls nothing for the class's own type"
expect_lt "up --type keeps the class volume size" 1 '.BlockDeviceMappings[0].Ebs.VolumeSize == 80'
expect_lt "up --type keeps the class tags" 1 --arg n "$name" \
  '[.TagSpecifications[] | select(.ResourceType == "instance") | .Tags[] | select(.Key != "fleet-launch")] == [{"Key": "Name", "Value": $n}, {"Key": "fleet", "Value": "ec2"}, {"Key": "fleet-class", "Value": "commonframe-gate"}, {"Key": "fleet-max-hours", "Value": "24"}]'
expect_out '^market spot us-west-2a$' "up --type prints the spot market line, naming no other type"
[ "$(tail -n 1 "$OUT")" = "$name ready" ] || fail "up commonframe-gate --type: the ready line is not the last stdout line"
expect_no_fixed "terminate-instances" "up commonframe-gate --type terminates nothing on success"

# up commonframe-gate with overrides: each pair reaches the class toplevel build
# as separate argv words, in order and verbatim. The ec2Classes eval and the base
# build carry no override.
URL_A='git+file:///fixture/halmasuit?rev=0123456789abcdef0123456789abcdef01234567&dir=nix'
URL_B='github:NixOS/nixpkgs/nixos-unstable'
rm -f "$STUB_FIXTURES"/build-*.argv
run up commonframe-gate --override-input halmasuit "$URL_A" --override-input nixpkgs "$URL_B"
expect_status 0 "up commonframe-gate with two overrides"
expect_out '^commonframe-gate-[a-z0-9]{3} ready$' "up commonframe-gate with two overrides prints the ready line"
expect_no_log '^nix eval .*--override-input' "up with overrides evaluates ec2Classes without overrides"
expected_class=$(printf '%s\n' build --no-link --print-out-paths --override-input halmasuit "$URL_A" \
  --override-input nixpkgs "$URL_B" /fixture/flake#nixosConfigurations.ec2-commonframe-gate.config.system.build.toplevel)
[ "$(cat "$STUB_FIXTURES/build-commonframe-gate.argv")" = "$expected_class" ] ||
  fail "up with overrides: class toplevel build argv is not the expected overrides in order"
expected_base=$(printf '%s\n' build --no-link --print-out-paths /fixture/flake#nixosConfigurations.ec2-base.config.system.build.toplevel)
[ "$(cat "$STUB_FIXTURES/build-base.argv")" = "$expected_base" ] ||
  fail "up with overrides: base toplevel build argv carries an override"

# A class launched with an empty override set builds the class toplevel with no
# override words at all.
rm -f "$STUB_FIXTURES"/build-*.argv
run up commonframe-gate
expect_status 0 "up commonframe-gate without overrides"
expected_plain=$(printf '%s\n' build --no-link --print-out-paths /fixture/flake#nixosConfigurations.ec2-commonframe-gate.config.system.build.toplevel)
[ "$(cat "$STUB_FIXTURES/build-commonframe-gate.argv")" = "$expected_plain" ] ||
  fail "up without overrides: class toplevel build argv gained words"

# The fleet places the box in the pool it picks; the market line names that pool's zone,
# read from its subnet. An answer that lists errors for some pools and a box for another
# is a launch: nothing is noted, looked up or terminated.
echo InsufficientInstanceCapacity >"$STUB_FIXTURES/fleet-errors"
echo "c8a.4xlarge subnet-0oregon2c" >"$STUB_FIXTURES/fleet-pick"
run up commonframe-gate
expect_status 0 "up commonframe-gate placed by the fleet in us-west-2c"
expect_out '^market spot us-west-2c$' "up placed in us-west-2c prints the market line of us-west-2c"
expect_out '^commonframe-gate-[a-z0-9]{3} ready$' "up placed in us-west-2c prints the ready line"
name=$(sed -n 's/ ready$//p' "$OUT")
expect_fleet_count "up placed in us-west-2c" 1
expect_no_err 'no spot capacity' "up placed in us-west-2c with errors for other pools notes no capacity refusal"
expect_no_log 'Name=tag:fleet-launch' "up placed in us-west-2c looks up no box"
expect_userdata "up placed in us-west-2c" "$name"
expect_no_fixed "terminate-instances" "up placed in us-west-2c terminates nothing on success"
clear_faults

# Every pool out of spot capacity, and the launch is not spot only: the class's own
# type goes on to on-demand with run-instances, Oregon's zones in sorted order, then one
# launch with no placement, none of them with market options. The template made for
# the fleet is deleted before on-demand starts.
echo InsufficientInstanceCapacity >"$STUB_FIXTURES/fleet-errors"
: >"$STUB_FIXTURES/no-capacity-us-west-2a"
: >"$STUB_FIXTURES/no-capacity-us-west-2b"
: >"$STUB_FIXTURES/no-capacity-us-west-2c"
run up commonframe-gate
expect_status 0 "up commonframe-gate with every spot pool and zone out of capacity"
expect_out '^market on-demand$' "up with every spot pool out of capacity prints the on-demand market line"
expect_out '^commonframe-gate-[a-z0-9]{3} ready$' "up with every spot pool out of capacity prints the ready line"
name=$(sed -n 's/ ready$//p' "$OUT")
expect_err '^ec2: no spot capacity for c8a\.4xlarge in us-west-2 \(InsufficientInstanceCapacity\)$' "up with every spot pool out of capacity names the region and the refusal"
expect_fleet_count "up with every spot pool out of capacity" 1
expect_placements "up with every spot pool out of capacity" \
  "zone us-west-2a" "zone us-west-2b" "zone us-west-2c" "unplaced"
expect_no_fixed "--instance-market-options" "up with every spot pool out of capacity requests no spot from run-instances"
expect_order "up with every spot pool out of capacity deletes the template before on-demand" \
  "aws ec2 create-fleet" "aws ec2 delete-launch-template" "aws ec2 run-instances"
expect_err 'no on-demand capacity for c8a\.4xlarge in us-west-2c$' "up with every zone out of capacity names the on-demand zone skipped"
expect_userdata "up with every spot pool out of capacity" "$name"
expect_attempt_userdata "up with every spot pool out of capacity: the fleet" 1 "$name" "$AUTHKEY"
expect_no_log 'Name=tag:fleet-launch' "up with every spot pool out of capacity looks up no box"
expect_no_fixed "terminate-instances" "up with every spot pool out of capacity terminates nothing on success"
clear_faults

# up --spot-only: every pool out of spot capacity fails the launch with no on-demand
# attempt, and the failure names spot.
echo InsufficientInstanceCapacity >"$STUB_FIXTURES/fleet-errors"
run up commonframe-gate --spot-only
expect_nonzero "up commonframe-gate --spot-only with every spot pool out of capacity"
expect_fleet_count "up commonframe-gate --spot-only with every spot pool out of capacity" 1
expect_run_count "up commonframe-gate --spot-only with every spot pool out of capacity" 0
expect_err 'no region could launch c8a\.4xlarge as spot; nothing was launched' "up commonframe-gate --spot-only with every spot pool out of capacity names spot"
expect_no_out '^market ' "up commonframe-gate --spot-only with every spot pool out of capacity prints no market line"
expect_no_fixed "terminate-instances" "up commonframe-gate --spot-only with every spot pool out of capacity terminates nothing"
clear_faults

# up --spot-only placing on the first try: the spot market line and the ready line.
run up commonframe-gate --spot-only
expect_status 0 "up commonframe-gate --spot-only placing first try"
expect_out '^market spot us-west-2a$' "up commonframe-gate --spot-only placing first try prints the spot market line"
expect_out '^commonframe-gate-[a-z0-9]{3} ready$' "up commonframe-gate --spot-only placing first try prints the ready line"
name=$(sed -n 's/ ready$//p' "$OUT")
[ "$(tail -n 1 "$OUT")" = "$name ready" ] || fail "up commonframe-gate --spot-only placing first try does not end with the ready line"
[ "$(grep -c '^market ' "$OUT")" -eq 1 ] || fail "up commonframe-gate --spot-only placing first try: want exactly one market line"
expect_fleet_count "up commonframe-gate --spot-only placing first try" 1
expect_run_count "up commonframe-gate --spot-only placing first try" 0
expect_userdata "up commonframe-gate --spot-only placing first try" "$name"
expect_no_fixed "terminate-instances" "up commonframe-gate --spot-only placing first try terminates nothing"
clear_faults

# Each capacity refusal create-fleet can list moves the launch on to the next region
# with a note naming the region and the refusal: g4dn.xlarge is offered in both
# regions, and Ireland launches.
for code in InsufficientInstanceCapacity UnfulfillableCapacity Unsupported InsufficientFreeAddressesInSubnet \
  MaxSpotInstanceCountExceeded VcpuLimitExceeded MaxFleetCountExceeded; do
  echo "$code" >"$STUB_FIXTURES/fleet-errors"
  run up --type g4dn.xlarge --disk 40 --spot-only
  expect_status 0 "spot up with Oregon refusing for $code"
  expect_out '^market spot eu-west-1a$' "spot up with Oregon refusing for $code launches in Ireland"
  expect_err "^ec2: no spot capacity for g4dn\\.xlarge in us-west-2 \\($code\\)\$" "spot up with Oregon refusing for $code names the region and the refusal"
  expect_fleet_regions "spot up with Oregon refusing for $code" us-west-2 eu-west-1
  clear_faults
done

# Two capacity refusals are named together, and still move the launch on.
printf 'MaxSpotInstanceCountExceeded\nInsufficientInstanceCapacity\nInsufficientInstanceCapacity\n' >"$STUB_FIXTURES/fleet-errors"
run up --type g4dn.xlarge --disk 40 --spot-only
expect_status 0 "spot up with Oregon refusing for two capacity reasons"
expect_err '^ec2: no spot capacity for g4dn\.xlarge in us-west-2 \(InsufficientInstanceCapacity, MaxSpotInstanceCountExceeded\)$' "spot up with Oregon refusing for two capacity reasons names each once"
expect_fleet_regions "spot up with Oregon refusing for two capacity reasons" us-west-2 eu-west-1
clear_faults

# A refusal that is not for capacity, even beside a capacity one, stops the launch: the
# errors are printed, no other region or on-demand launch is tried, and since the
# answer says nothing was launched, nothing is looked up or terminated.
printf 'InsufficientInstanceCapacity\nInvalidFleetConfiguration\n' >"$STUB_FIXTURES/fleet-errors"
run up --type g4dn.xlarge --disk 40 --spot
expect_nonzero "spot up with Oregon's fleet refused for a reason that is not capacity"
expect_err '^ec2: create-fleet failed in us-west-2$' "spot up with a refusal that is not capacity names the call and region"
expect_err '^InvalidFleetConfiguration: injected InvalidFleetConfiguration$' "spot up with a refusal that is not capacity prints the refusal"
expect_fleet_regions "spot up with a refusal that is not capacity" us-west-2
expect_run_count "spot up with a refusal that is not capacity" 0
expect_no_out '^market ' "spot up with a refusal that is not capacity prints no market line"
expect_no_log 'Name=tag:fleet-launch' "spot up with a refusal that is not capacity looks up no box"
expect_no_fixed "wait instance-running" "spot up with a refusal that is not capacity waits for no instance"
expect_no_fixed "terminate-instances" "spot up with a refusal that is not capacity terminates nothing"
clear_faults

# A class with spot fallback types offers them in one request with its own type, a
# pool for each type in each zone of the region offering it, the class's own type
# first. A zone with no default subnet is skipped with one note. A fallback no region
# offers is skipped with a note, and every type is described for the vCPU cap. A
# region that offers none of the types gets no call: wide-gate's types are Oregon's
# alone, so Ireland is asked only for its offerings and its fleet, and no score is read.
echo "c7a.4xlarge subnet-0oregon2b" >"$STUB_FIXTURES/fleet-pick"
run up wide-gate --spot-only
expect_status 0 "up wide-gate --spot-only placed on a fallback type"
expect_out '^market spot us-west-2b c7a\.4xlarge$' "up wide-gate on a fallback type names the zone and the type in its market line"
expect_out '^wide-gate-[a-z0-9]{3} ready$' "up wide-gate on a fallback type prints the ready line"
expect_fleet_count "up wide-gate on a fallback type" 1
expect_pools "up wide-gate offers every type in every zone with a default subnet" 1 \
  "c8a.4xlarge subnet-0oregon2a" "c8a.4xlarge subnet-0oregon2b" "c8a.4xlarge subnet-0oregon2c" \
  "c7a.4xlarge subnet-0oregon2a" "c7a.4xlarge subnet-0oregon2b"
expect_err '^ec2: us-west-2d has no default subnet; skipping its spot pools$' "up wide-gate notes the zone with no default subnet"
[ "$(grep -c 'us-west-2d has no default subnet' "$ERR")" -eq 1 ] || fail "up wide-gate: want one note for us-west-2d"
expect_err 'no region offers the spot fallback type r9z\.4xlarge; skipping it' "up wide-gate notes the fallback no region offers"
expect_log 'describe-instance-types --output json --instance-types c8a\.4xlarge' "up wide-gate checks the vCPU cap for its own type"
expect_log 'describe-instance-types --output json --instance-types c7a\.4xlarge' "up wide-gate checks the vCPU cap for the fallback type"
expect_no_log 'get-spot-placement-scores' "up wide-gate reads no score for one region"
expect_no_region "up wide-gate makes no launch call in Ireland, which offers none of its types" eu-west-1 \
  "create-launch-template" "create-fleet" "describe-subnets" "describe-images" "describe-security-groups"
expect_no_fixed "terminate-instances" "up wide-gate on a fallback type terminates nothing"
clear_faults

# Every type out of spot capacity: the launch fails, naming the types it offered in the
# region's note and every fallback in the failure.
echo InsufficientInstanceCapacity >"$STUB_FIXTURES/fleet-errors"
run up wide-gate --spot-only
expect_nonzero "up wide-gate --spot-only with every type out of spot capacity"
expect_fleet_count "up wide-gate --spot-only with every type out of spot capacity" 1
expect_err '^ec2: no spot capacity for c8a\.4xlarge c7a\.4xlarge in us-west-2 \(InsufficientInstanceCapacity\)$' "up wide-gate with every type full names the types it offered"
expect_err 'no region could launch c8a\.4xlarge or its fallback types \(c7a\.4xlarge r9z\.4xlarge\) as spot; nothing was launched' "up wide-gate with every type full names its fallbacks"
expect_no_out '^market ' "up wide-gate with every type full prints no market line"
clear_faults

# --type names the one type a class's box runs on, so no fallback type is looked up.
run up wide-gate --type c8a.8xlarge --spot-only
expect_status 0 "up wide-gate --type c8a.8xlarge --spot-only"
expect_out '^market spot us-west-2a$' "up wide-gate --type launches its own type"
expect_no_log 'Values=(c7a|r9z)\.4xlarge' "up wide-gate --type looks up no fallback type"
expect_pools "up wide-gate --type offers its own type alone" 1 \
  "c8a.8xlarge subnet-0oregon2a" "c8a.8xlarge subnet-0oregon2b" "c8a.8xlarge subnet-0oregon2c"
clear_faults

# up --spot-only on a spot-false class is refused before any AWS, Tailscale, ssh or
# nix build call.
run up muniment-runner --spot-only
expect_nonzero "up muniment-runner --spot-only"
expect_err 'not a spot class' "up muniment-runner --spot-only names the refusal"
expect_no_log '^(aws|curl|ssh) |nix build' "up muniment-runner --spot-only calls no AWS, Tailscale, ssh or nix build"

# Ad-hoc --spot-only implies --spot: every pool out of spot capacity fails the launch
# with no on-demand attempt, and the failure names spot.
echo InsufficientInstanceCapacity >"$STUB_FIXTURES/fleet-errors"
run up --type c8a.large --disk 40 --spot-only
expect_nonzero "ad-hoc up --spot-only with every pool out of spot capacity"
expect_pools "ad-hoc up --spot-only with every pool out of spot capacity" 1 \
  "c8a.large subnet-0oregon2a" "c8a.large subnet-0oregon2b"
expect_run_count "ad-hoc up --spot-only with every pool out of spot capacity" 0
expect_err 'no region could launch c8a\.large as spot; nothing was launched' "ad-hoc up --spot-only with every pool out of spot capacity names spot"
expect_no_out '^market on-demand$' "ad-hoc up --spot-only with every pool out of spot capacity prints no on-demand market line"
clear_faults

# Ad-hoc --spot-only placing on the first try requests spot.
run up --type c8a.large --disk 40 --spot-only
expect_status 0 "ad-hoc up --spot-only placing first try"
expect_out '^market spot us-west-2a$' "ad-hoc up --spot-only placing first try prints the spot market line"
expect_fixed "DefaultTargetCapacityType=spot" "ad-hoc up --spot-only placing first try requests spot"
expect_run_count "ad-hoc up --spot-only placing first try" 0
clear_faults

# A region whose zones have no default subnet gets no fleet request: each zone is
# noted, then the region, and with no other region the spot-only launch fails having
# made no launch template and asked Tailscale for nothing.
cp "$STUB_FIXTURES/subnets.json" "$work/oregon-subnets.json"
echo '{"Subnets":[{"SubnetId":"subnet-0private2a","AvailabilityZone":"us-west-2a","DefaultForAz":false}]}' >"$STUB_FIXTURES/subnets.json"
run up commonframe-gate --spot-only
expect_nonzero "up commonframe-gate --spot-only with no default subnet"
expect_err '^ec2: us-west-2a has no default subnet; skipping its spot pools$' "up with no default subnet notes us-west-2a"
expect_err '^ec2: us-west-2c has no default subnet; skipping its spot pools$' "up with no default subnet notes us-west-2c"
expect_err '^ec2: no spot pool in us-west-2 has a default subnet; skipping us-west-2$' "up with no default subnet notes the region"
expect_err 'no region could launch c8a\.4xlarge as spot; nothing was launched' "up with no default subnet fails naming spot"
expect_no_launch "up with no default subnet"
expect_no_fixed "api/v2" "up with no default subnet asks Tailscale nothing"
cp "$work/oregon-subnets.json" "$STUB_FIXTURES/subnets.json"
clear_faults

# A describe-subnets failure stops the launch before any launch template.
inject ec2-describe-subnets
run up commonframe-gate
expect_nonzero "up with describe-subnets failing"
expect_err 'describe-subnets failed in us-west-2' "up with describe-subnets failing names the call and region"
expect_no_launch "up with describe-subnets failing"
clear_faults

# create-fleet fails outright with an error that names no refusal: the request may still
# have started a box, so the launcher looks it up by its Name and fleet-launch tags in
# the region, six tries, finds none, terminates nothing and names the tag and the region.
# No other region or on-demand launch is tried.
: >"$STUB_FIXTURES/fleet-fail"
run up commonframe-gate
tok=$(fleet_token_of 1)
name=$(sed -n 's/^EC2_FLEET_NAME=//p' "$STUB_FIXTURES/user-data.seen" 2>/dev/null)
expect_nonzero "up commonframe-gate with create-fleet failing outright"
expect_err 'UnsupportedOperation' "up with create-fleet failing outright prints the error"
expect_err '^ec2: create-fleet failed in us-west-2$' "up with create-fleet failing outright names the call and region"
expect_fleet_count "up with create-fleet failing outright" 1
expect_run_count "up with create-fleet failing outright" 0
lookups=$(grep -F -- "Name=tag:fleet-launch,Values=$tok" "$STUB_REGION_LOG" | grep -F -c -- "Name=tag:Name,Values=$name")
[ "$lookups" -eq 6 ] || fail "up with create-fleet failing outright: want 6 lookups by Name and fleet-launch tag, got $lookups"
[ "$(grep -c -F 'Name=tag:fleet-launch' "$STUB_REGION_LOG")" -eq "$(grep -c '^us-west-2 .*Name=tag:fleet-launch' "$STUB_REGION_LOG")" ] ||
  fail "up with create-fleet failing outright: a lookup ran outside us-west-2"
expect_err "no instance was found for fleet-launch tag $tok in us-west-2" "up with create-fleet failing outright names the tag and region"
expect_no_fixed "terminate-instances" "up with create-fleet failing outright terminates nothing"
clear_faults

# A create-fleet call that times out after starting a box: the lookup by its tags finds
# the box, terminates it in its region, and the launch exits nonzero.
: >"$STUB_FIXTURES/fleet-timeout"
run up commonframe-gate
tok=$(fleet_token_of 1)
name=$(sed -n 's/^EC2_FLEET_NAME=//p' "$STUB_FIXTURES/user-data.seen" 2>/dev/null)
[ -n "$tok" ] || fail "up with create-fleet timing out after a box started: create-fleet carried no --client-token"
expect_nonzero "up commonframe-gate with create-fleet timing out after a box started"
expect_err 'RequestTimeout' "up with create-fleet timing out prints the error"
expect_fleet_count "up with create-fleet timing out" 1
expect_region "up with create-fleet timing out looks the box up by its tags in us-west-2" us-west-2 \
  "describe-instances" "Name=tag:Name,Values=$name" "Name=tag:fleet-launch,Values=$tok"
expect_region "up with create-fleet timing out terminates the box in us-west-2" us-west-2 \
  "terminate-instances --instance-ids i-0launched00000001"
expect_err "terminating i-0launched00000001, started under fleet-launch tag $tok in us-west-2" "up with create-fleet timing out names the box it ends"
expect_terminated "up with create-fleet timing out"
expect_no_fixed "wait instance-running" "up with create-fleet timing out waits for no instance"
clear_faults

# create-fleet answers with neither an instance nor an error after starting a box: the
# launch fails, and the lookup by its tags finds and terminates the box.
: >"$STUB_FIXTURES/fleet-empty"
run up commonframe-gate
tok=$(fleet_token_of 1)
expect_nonzero "up commonframe-gate with create-fleet answering nothing"
expect_err 'create-fleet in us-west-2 launched nothing and named no error; check for a new fleet=ec2 box' "up with create-fleet answering nothing says so"
expect_region "up with create-fleet answering nothing looks the box up by its tag" us-west-2 \
  "describe-instances" "Name=tag:fleet-launch,Values=$tok"
expect_terminated "up with create-fleet answering nothing"
clear_faults

# create-fleet answers with two boxes for a request of one: the launch fails, and both
# are terminated in one call.
: >"$STUB_FIXTURES/fleet-two"
run up commonframe-gate
expect_nonzero "up commonframe-gate with create-fleet launching two boxes"
expect_err 'create-fleet launched 2 instances in us-west-2; want one' "up with create-fleet launching two boxes names the count"
expect_region "up with create-fleet launching two boxes terminates both in us-west-2" us-west-2 \
  "terminate-instances --instance-ids i-0launched00000001 i-0launched00000002"
expect_terminated "up with create-fleet launching two boxes"
expect_no_fixed "wait instance-running" "up with create-fleet launching two boxes waits for neither"
clear_faults

# create-launch-template times out after making the template: the launch stops before
# create-fleet, and the template is deleted on the way out.
: >"$STUB_FIXTURES/lt-timeout"
run up commonframe-gate
expect_nonzero "up commonframe-gate with create-launch-template timing out"
expect_err '^ec2: create-launch-template failed in us-west-2$' "up with create-launch-template timing out names the call and region"
expect_no_log '^aws ec2 create-fleet ' "up with create-launch-template timing out makes no fleet request"
expect_region "up with create-launch-template timing out deletes the template it made" us-west-2 \
  "delete-launch-template --launch-template-name $(lt_field 1 2)"
expect_no_log 'Name=tag:fleet-launch' "up with create-launch-template timing out looks up no box"
expect_no_fixed "terminate-instances" "up with create-launch-template timing out terminates nothing"
clear_faults

# create-launch-template refused: the delete on the way out finds no template and says
# nothing of it.
inject us-west-2-ec2-create-launch-template
run up commonframe-gate
expect_nonzero "up commonframe-gate with create-launch-template refused"
expect_err '^ec2: create-launch-template failed in us-west-2$' "up with create-launch-template refused names the call and region"
expect_no_log '^aws ec2 create-fleet ' "up with create-launch-template refused makes no fleet request"
expect_no_err 'could not delete launch template' "up with create-launch-template refused does not report the missing template"
clear_faults

# A template that cannot be deleted is named, and the launch goes on: its key is
# single-use and expires within ten minutes.
inject ec2-delete-launch-template
expect_template_left=yes
run up commonframe-gate
expect_template_left=no
expect_status 0 "up commonframe-gate with delete-launch-template refused"
expect_out '^commonframe-gate-[a-z0-9]{3} ready$' "up with delete-launch-template refused prints the ready line"
expect_err "^ec2: could not delete launch template $(lt_field 1 2) in us-west-2; delete it by hand\$" "up with delete-launch-template refused names the template and region"
[ "$(grep -c 'could not delete launch template' "$ERR")" -eq 1 ] || fail "up with delete-launch-template refused: want the template named once"
expect_no_fixed "terminate-instances" "up with delete-launch-template refused terminates nothing"
clear_faults

# A capacity refusal disarms its lookup: Ireland's create-fleet, after Oregon's refusal,
# times out, and the lookup filters on Ireland's request alone, in eu-west-1 alone.
# Each request carries its own token, and both use the launch's one name and key.
echo InsufficientInstanceCapacity >"$STUB_FIXTURES/fleet-errors"
: >"$STUB_FIXTURES/eu-west-1/fleet-timeout"
run up --type g4dn.xlarge --disk 40 --spot
first=$(fleet_token_of 1)
tok=$(fleet_token_of 2)
expect_nonzero "spot up with Ireland's create-fleet timing out"
[ -n "$first" ] && [ -n "$tok" ] && [ "$first" != "$tok" ] || fail "spot up with Ireland's create-fleet timing out: the requests did not carry distinct client tokens"
expect_fleet_regions "spot up with Ireland's create-fleet timing out" us-west-2 eu-west-1
expect_region "spot up with Ireland's create-fleet timing out looks up Ireland's request in eu-west-1" eu-west-1 \
  "describe-instances" "Name=tag:fleet-launch,Values=$tok"
expect_no_region "spot up with Ireland's create-fleet timing out looks up nothing in us-west-2" us-west-2 "Name=tag:fleet-launch"
expect_no_fixed "Values=$first" "spot up with Ireland's create-fleet timing out does not look up Oregon's refused request"
expect_region "spot up with Ireland's create-fleet timing out terminates the box in eu-west-1" eu-west-1 \
  "terminate-instances --instance-ids i-0launched00000001"
expect_terminated "spot up with Ireland's create-fleet timing out"
expect_run_count "spot up with Ireland's create-fleet timing out" 0
name=$(sed -n 's/^EC2_FLEET_NAME=//p' "$STUB_FIXTURES/user-data.1.seen" 2>/dev/null)
expect_attempt_userdata "spot up with Ireland's create-fleet timing out: Oregon" 1 "$name" "$AUTHKEY"
expect_attempt_userdata "spot up with Ireland's create-fleet timing out: Ireland" 2 "$name" "$AUTHKEY"
[ "$(grep -c 'api/v2/tailnet/-/keys' "$STUB_LOG")" -eq 1 ] || fail "spot up with Ireland's create-fleet timing out: want one Tailscale key for the launch"
clear_faults

echo InsufficientInstanceCapacity >"$STUB_FIXTURES/fleet-errors"
run up --type g4dn.xlarge --disk 40 --spot
expect_status 0 "spot up after Oregon's capacity refusal"
expect_no_log 'Name=tag:fleet-launch' "spot up after a capacity refusal and a launch looks up no box"
clear_faults

# A warning on stderr from a create-fleet that launched is shown, and the launched box
# is the one waited on and kept.
: >"$STUB_FIXTURES/warn-create-fleet"
run up commonframe-gate
expect_status 0 "up commonframe-gate with a warning from create-fleet"
expect_err 'stub aws: a warning from create-fleet' "up with a warning from create-fleet shows the warning"
expect_fixed "aws ec2 wait instance-running --instance-ids i-0launched00000001" "up with a warning from create-fleet waits for the launched instance"
expect_no_fixed "terminate-instances" "up with a warning from create-fleet terminates nothing"

# With the launcher's stderr closed, relaying that warning fails after the launch, and
# the launched box is still terminated and its template deleted.
: >"$STUB_LOG"
rm -rf -- "$STUB_FIXTURES/templates"
if "$EC2" up commonframe-gate >"$OUT" 2>&-; then STATUS=0; else STATUS=$?; fi
expect_nonzero "up commonframe-gate with a warning from create-fleet and stderr closed"
expect_terminated "up commonframe-gate with a warning from create-fleet and stderr closed"
[ -z "$(ls -A "$STUB_FIXTURES/templates" 2>/dev/null)" ] || fail "up commonframe-gate with a warning from create-fleet and stderr closed left its launch template"
clear_faults

# On-demand: a zone-scoped throttle skips that zone, like a capacity refusal, and the
# launcher names the zone and the throttle. Here spot has no capacity and on-demand is
# throttled in us-west-2a, so the box launches on demand in us-west-2b.
echo InsufficientInstanceCapacity >"$STUB_FIXTURES/fleet-errors"
: >"$STUB_FIXTURES/throttle-us-west-2a"
run up commonframe-gate
expect_status 0 "up commonframe-gate with spot full and on-demand us-west-2a throttled"
expect_out '^market on-demand$' "up with on-demand us-west-2a throttled prints the on-demand market line"
expect_out '^commonframe-gate-[a-z0-9]{3} ready$' "up with on-demand us-west-2a throttled prints the ready line"
name=$(sed -n 's/ ready$//p' "$OUT")
[ "$(tail -n 1 "$OUT")" = "$name ready" ] || fail "up with on-demand us-west-2a throttled: the ready line is not last"
expect_placements "up with on-demand us-west-2a throttled" "zone us-west-2a" "zone us-west-2b"
expect_err 'on-demand launch throttled in us-west-2a$' "up with on-demand us-west-2a throttled names the zone and the throttle"
expect_userdata "up with on-demand us-west-2a throttled" "$name"
expect_no_fixed "terminate-instances" "up with on-demand us-west-2a throttled terminates nothing on success"
clear_faults

# An account-level throttle names no zone: it is not zone-scoped, so the launch
# stops at the first attempt with the error, launching nothing.
: >"$STUB_FIXTURES/account-throttle"
run up --type m8a.large --disk 20
expect_nonzero "on-demand up with an account-level throttle"
expect_err 'RequestLimitExceeded' "up with an account-level throttle prints the error"
expect_run_count "up with an account-level throttle" 1
expect_no_out '^market ' "up with an account-level throttle prints no market line"
expect_no_fixed "wait instance-running" "up with an account-level throttle waits for no instance"
expect_no_fixed "terminate-instances" "up with an account-level throttle terminates nothing"
clear_faults

# A run-instances call that times out after starting a box: the launcher looks the
# box up by the attempt's client token in its region, terminates it, and exits
# nonzero.
: >"$STUB_FIXTURES/timeout-us-west-2a"
run up --type m8a.large --disk 20
tok=$(client_token_of 1)
[ -n "$tok" ] || fail "up with run-instances timing out after a box started: run-instances carried no --client-token"
expect_nonzero "on-demand up with run-instances timing out after a box started"
expect_err 'RequestTimeout' "up with run-instances timing out after a box started prints the error"
expect_run_count "up with run-instances timing out after a box started" 1
expect_region "up with run-instances timing out after a box started looks up its token in us-west-2" us-west-2 \
  "describe-instances" "Name=client-token,Values=$tok"
expect_region "up with run-instances timing out after a box started terminates the box in us-west-2" us-west-2 \
  "terminate-instances --instance-ids i-0launched00000001"
expect_terminated "up with run-instances timing out after a box started"
clear_faults

# run-instances answers with no id after starting a box: the launch is a failure
# with no launched instance, so the lookup by token finds and terminates the box.
: >"$STUB_FIXTURES/no-id-us-west-2a"
run up --type m8a.large --disk 20
tok=$(client_token_of 1)
[ -n "$tok" ] || fail "up with run-instances returning no id: run-instances carried no --client-token"
expect_nonzero "on-demand up with run-instances returning no id"
expect_err 'run-instances returned no instance id' "up with run-instances returning no id names the missing id"
expect_run_count "up with run-instances returning no id" 1
expect_region "up with run-instances returning no id looks up its token in us-west-2" us-west-2 \
  "describe-instances" "Name=client-token,Values=$tok"
expect_terminated "up with run-instances returning no id"
clear_faults

# An unrecognised run-instances error that started nothing: the lookup makes its six
# tries in us-west-2, finds no box, terminates nothing, and names the token and the
# region on stderr. The message does not say nothing was launched.
: >"$STUB_FIXTURES/other-error-us-west-2a"
run up --type m8a.large --disk 20
tok=$(client_token_of 1)
[ -n "$tok" ] || fail "up with an unrecognised run-instances error: run-instances carried no --client-token"
expect_nonzero "on-demand up with an unrecognised run-instances error"
expect_run_count "up with an unrecognised run-instances error" 1
lookups=$(grep -F -- "Name=client-token,Values=$tok" "$STUB_REGION_LOG" | grep -c '^us-west-2 ')
[ "$lookups" -eq 6 ] || fail "up with an unrecognised run-instances error: want 6 lookups in us-west-2, got $lookups"
[ "$(grep -c -F 'Name=client-token' "$STUB_REGION_LOG")" -eq 6 ] || fail "up with an unrecognised run-instances error: lookups outside us-west-2"
expect_err "no instance was found for client token $tok in us-west-2" "up with an unrecognised run-instances error names the token and region"
expect_no_fixed "terminate-instances" "up with an unrecognised run-instances error terminates nothing"
if grep -F -q 'nothing was launched' "$ERR"; then
  fail "up with an unrecognised run-instances error still says nothing was launched"
fi
clear_faults

# A capacity refusal clears its token: the unrecognised error after it looks up only
# the failed attempt's token, and a launch with no failure looks up nothing.
: >"$STUB_FIXTURES/no-capacity-us-west-2a"
: >"$STUB_FIXTURES/other-error-us-west-2b"
run up --type m8a.large --disk 20
first=$(client_token_of 1)
tok=$(client_token_of 2)
[ -n "$first" ] && [ -n "$tok" ] && [ "$first" != "$tok" ] || fail "up after a capacity refusal: attempts did not carry distinct client tokens"
expect_run_count "up after a capacity refusal" 2
expect_region "up after a capacity refusal looks up the failed attempt's token in us-west-2" us-west-2 \
  "Name=client-token,Values=$tok"
expect_no_region "up after a capacity refusal does not look up the refused attempt's token" us-west-2 \
  "Values=$first"
clear_faults

: >"$STUB_FIXTURES/no-capacity-us-west-2a"
run up --type m8a.large --disk 20
expect_status 0 "on-demand up after a capacity refusal"
expect_no_fixed "Name=client-token" "up after a capacity refusal and a launch looks up no token"
clear_faults

# The on-demand walk's failed attempt is the fifth, in Ireland: each attempt carries
# its own client token, and the lookup filters on the failed attempt's token in
# eu-west-1 alone.
for zone in us-west-2a us-west-2b us-west-2c unplaced; do
  : >"$STUB_FIXTURES/no-capacity-$zone"
done
: >"$STUB_FIXTURES/eu-west-1/timeout-eu-west-1a"
run up --type g4dn.xlarge --disk 40
expect_nonzero "on-demand up with run-instances timing out in eu-west-1a"
expect_run_count "on-demand up with run-instances timing out in eu-west-1a" 5
distinct=$(grep '^aws ec2 run-instances ' "$STUB_LOG" | grep -o -- '--client-token [^ ]*' | sort -u | wc -l)
[ "$distinct" -eq 5 ] || fail "on-demand up with run-instances timing out in eu-west-1a: want 5 distinct client tokens, got $distinct"
tok=$(client_token_of 5)
[ -n "$tok" ] || fail "on-demand up with run-instances timing out in eu-west-1a: run-instances carried no --client-token"
expect_region "on-demand up with run-instances timing out in eu-west-1a looks up the failed token in eu-west-1" eu-west-1 \
  "describe-instances" "Name=client-token,Values=$tok"
expect_no_region "on-demand up with run-instances timing out in eu-west-1a looks up no token in us-west-2" us-west-2 \
  "Name=client-token"
[ "$(grep -c -F 'Name=client-token' "$STUB_REGION_LOG")" -eq 1 ] || fail "on-demand up with run-instances timing out in eu-west-1a: want one lookup"
expect_region "on-demand up with run-instances timing out in eu-west-1a terminates the box in eu-west-1" eu-west-1 \
  "terminate-instances --instance-ids i-0launched00000001"
expect_terminated "on-demand up with run-instances timing out in eu-west-1a"
clear_faults

# The lookup and poll intervals are read as whole seconds, like the ready timeout.
export EC2_FLEET_LOOKUP_INTERVAL=soon
run up commonframe-gate
export EC2_FLEET_LOOKUP_INTERVAL=0
expect_nonzero "up with EC2_FLEET_LOOKUP_INTERVAL not whole seconds"
expect_err 'EC2_FLEET_LOOKUP_INTERVAL must be whole seconds' "up with EC2_FLEET_LOOKUP_INTERVAL not whole seconds names the knob"
expect_no_launch "up with EC2_FLEET_LOOKUP_INTERVAL not whole seconds"
export EC2_FLEET_POLL_INTERVAL=soon
run up commonframe-gate
export EC2_FLEET_POLL_INTERVAL=0
expect_nonzero "up with EC2_FLEET_POLL_INTERVAL not whole seconds"
expect_err 'EC2_FLEET_POLL_INTERVAL must be whole seconds' "up with EC2_FLEET_POLL_INTERVAL not whole seconds names the knob"
expect_no_launch "up with EC2_FLEET_POLL_INTERVAL not whole seconds"

# The region walk: a type offered in both regions gets one fleet request in each
# region in turn, Oregon first while the spot scores tie and its spot price is lower;
# then, for a launch that is not spot only, Oregon's on-demand zones and its unplaced
# attempt, then Ireland's. Ireland's request uses Ireland's AMI, security group and
# default subnets, and runs its AWS calls in eu-west-1.

# Oregon's pools all refused: the spot launch lands in Ireland, in the first pool.
echo InsufficientInstanceCapacity >"$STUB_FIXTURES/fleet-errors"
run up --type g4dn.xlarge --disk 40 --spot
expect_status 0 "spot up with Oregon's pools out of capacity"
expect_out '^market spot eu-west-1a$' "spot up with Oregon's pools out of capacity prints Ireland's market line"
expect_out '^ec2-[a-z0-9]{3} ready$' "spot up with Oregon's pools out of capacity prints the ready line"
name=$(sed -n 's/ ready$//p' "$OUT")
expect_err '^ec2: no spot capacity for g4dn\.xlarge in us-west-2 \(InsufficientInstanceCapacity\)$' "spot up with Oregon's pools out of capacity names Oregon"
expect_fleet_count "spot up with Oregon's pools out of capacity" 2
expect_fleet_regions "spot up with Oregon's pools out of capacity" us-west-2 eu-west-1
expect_pools "Oregon's request offers its zones" 1 \
  "g4dn.xlarge subnet-0oregon2a" "g4dn.xlarge subnet-0oregon2b" "g4dn.xlarge subnet-0oregon2c"
expect_pools "Ireland's request offers its zones, by Ireland's default subnets" 2 \
  "g4dn.xlarge subnet-0ireland1a" "g4dn.xlarge subnet-0ireland1b" "g4dn.xlarge subnet-0ireland1c"
[ "$(lt_field 2 1)" = eu-west-1 ] || fail "spot up with Oregon's pools out of capacity: Ireland's launch template was made in $(lt_field 2 1)"
[ "$(lt_field 1 2)" != "$(lt_field 2 2)" ] || fail "spot up with Oregon's pools out of capacity: both regions' templates share a name"
expect_lt "Ireland's template uses Ireland's AMI" 2 '.ImageId == "ami-irelandnew0002"'
expect_lt "Ireland's template uses Ireland's security group" 2 '.NetworkInterfaces[0].Groups == ["sg-0ireland0000001"]'
[ "$(fleet_arg 2 --launch-template-configs | jq -r '.[0].LaunchTemplateSpecification.LaunchTemplateId')" = lt-0ireland00000001 ] ||
  fail "spot up with Oregon's pools out of capacity: Ireland's fleet does not launch Ireland's template"
expect_region "Ireland deletes its own template" eu-west-1 "ec2 delete-launch-template --launch-template-name $(lt_field 2 2)"
expect_region "Oregon deletes its own template" us-west-2 "ec2 delete-launch-template --launch-template-name $(lt_field 1 2)"
expect_region "Ireland looks up its own AMI" eu-west-1 "ec2 describe-images"
expect_region "Ireland looks up its own security group" eu-west-1 "ec2 describe-security-groups"
expect_region "Ireland reads its own default subnets" eu-west-1 "ec2 describe-subnets"
expect_region "Ireland's launch is waited on in eu-west-1" eu-west-1 "ec2 wait instance-running --instance-ids i-0launched00000001"
expect_no_region "Oregon waits on nothing once its pools are refused" us-west-2 "wait instance-running"
expect_run_count "spot up with Oregon's pools out of capacity" 0
expect_userdata "spot up with Oregon's pools out of capacity" "$name"
expect_attempt_userdata "spot up with Oregon's pools out of capacity: Oregon's request carries the launch's name" 1 "$name" "$AUTHKEY"
expect_no_fixed "terminate-instances" "spot up with Oregon's pools out of capacity terminates nothing on success"
clear_faults

# Ireland's launch fails its ssh probe: the one instance is terminated in eu-west-1.
echo InsufficientInstanceCapacity >"$STUB_FIXTURES/fleet-errors"
inject ssh-probe
export EC2_FLEET_READY_TIMEOUT=0
run up --type g4dn.xlarge --disk 40 --spot
expect_nonzero "spot up with Ireland's ssh probe failing"
expect_terminated "spot up with Ireland's ssh probe failing"
expect_region "Ireland's launch is terminated in eu-west-1" eu-west-1 \
  "ec2 terminate-instances --instance-ids i-0launched00000001"
expect_no_region "Oregon terminates nothing" us-west-2 "terminate-instances"
clear_faults
unset EC2_FLEET_READY_TIMEOUT

# Both regions' pools refused, Oregon cheaper on demand: each region names its own
# refusal, and the box launches on demand in Oregon's first zone.
echo MaxSpotInstanceCountExceeded >"$STUB_FIXTURES/fleet-errors"
echo InsufficientInstanceCapacity >"$STUB_FIXTURES/eu-west-1/fleet-errors"
run up --type g4dn.xlarge --disk 20 --spot
expect_status 0 "spot up with both regions' pools refused"
expect_out '^market on-demand$' "spot up with both regions' pools refused prints the on-demand market line"
expect_out '^ec2-[a-z0-9]{3} ready$' "spot up with both regions' pools refused prints the ready line"
expect_err '^ec2: no spot capacity for g4dn\.xlarge in us-west-2 \(MaxSpotInstanceCountExceeded\)$' "spot up with both regions' pools refused names Oregon's refusal"
expect_err '^ec2: no spot capacity for g4dn\.xlarge in eu-west-1 \(InsufficientInstanceCapacity\)$' "spot up with both regions' pools refused names Ireland's refusal"
[ "$(grep -c 'no spot capacity' "$ERR")" -eq 2 ] || fail "spot up with both regions' pools refused: want exactly two refusal lines"
expect_fleet_regions "spot up with both regions' pools refused" us-west-2 eu-west-1
expect_placements "spot up with both regions' pools refused" "zone us-west-2a"
expect_region "Oregon's on-demand launch uses Oregon's AMI" us-west-2 \
  "ec2 run-instances" "--image-id ami-newest00000002" "--placement AvailabilityZone=us-west-2a"
clear_faults

# Oregon's on-demand vCPU quota is reached: its first on-demand attempt is refused
# with the quota error, the walk skips Oregon's other on-demand attempts, placed and
# unplaced, and launches in Ireland's first zone.
: >"$STUB_FIXTURES/quota"
run up --type g4dn.xlarge --disk 20
expect_status 0 "on-demand up with Oregon's vCPU quota reached"
expect_no_fixed "--iam-instance-profile" "ad-hoc up launches with no instance profile"
expect_out '^market on-demand$' "on-demand up with Oregon's vCPU quota reached prints the on-demand market line"
expect_out '^ec2-[a-z0-9]{3} ready$' "on-demand up with Oregon's vCPU quota reached prints the ready line"
name=$(sed -n 's/ ready$//p' "$OUT")
[ "$(tail -n 1 "$OUT")" = "$name ready" ] || fail "on-demand up with Oregon's vCPU quota reached: the ready line is not last"
expect_err '^ec2: on-demand quota reached for g4dn\.xlarge in us-west-2; skipping its on-demand attempts there$' "on-demand up with Oregon's vCPU quota reached names the market, type and region"
expect_placements "on-demand up with Oregon's vCPU quota reached" "zone us-west-2a" "zone eu-west-1a"
expect_run_count "on-demand up with Oregon's vCPU quota reached" 2
expect_region "Ireland's launch after the quota uses Ireland's AMI and security group" eu-west-1 \
  "ec2 run-instances" "--image-id ami-irelandnew0002" "Groups=sg-0ireland0000001" "--placement AvailabilityZone=eu-west-1a"
expect_userdata "on-demand up with Oregon's vCPU quota reached" "$name"
expect_no_log '^aws ec2 (create-fleet|create-launch-template|get-spot-placement-scores|describe-subnets) ' "on-demand up makes no spot call"
expect_no_fixed "terminate-instances" "on-demand up with Oregon's vCPU quota reached terminates nothing on success"
clear_faults

# On-demand: Oregon's zones and its unplaced attempt refused, so the launch lands
# in Ireland's first zone. The unplaced refusal names its region and the walk goes on.
: >"$STUB_FIXTURES/no-capacity-us-west-2a"
: >"$STUB_FIXTURES/no-capacity-us-west-2b"
: >"$STUB_FIXTURES/no-capacity-us-west-2c"
: >"$STUB_FIXTURES/no-capacity-unplaced"
run up --type g4dn.xlarge --disk 20
expect_status 0 "on-demand up with Oregon's zones and unplaced attempt refused"
expect_out '^market on-demand$' "on-demand up with Oregon's zones and unplaced attempt refused prints the on-demand market line"
expect_out '^ec2-[a-z0-9]{3} ready$' "on-demand up with Oregon's zones and unplaced attempt refused prints the ready line"
name=$(sed -n 's/ ready$//p' "$OUT")
expect_placements "on-demand up with Oregon's zones and unplaced attempt refused" \
  "zone us-west-2a" "zone us-west-2b" "zone us-west-2c" "unplaced" "zone eu-west-1a"
expect_err 'no on-demand capacity for g4dn\.xlarge in us-west-2$' "on-demand up names the refused unplaced attempt by region"
expect_region "Ireland's on-demand launch uses Ireland's AMI and security group" eu-west-1 \
  "ec2 run-instances" "--image-id ami-irelandnew0002" "Groups=sg-0ireland0000001" "--placement AvailabilityZone=eu-west-1a"
expect_userdata "on-demand up with Oregon's zones and unplaced attempt refused" "$name"
expect_no_fixed "terminate-instances" "on-demand up with Oregon's zones and unplaced attempt refused terminates nothing on success"
clear_faults

# Every attempt in both regions refused: the launch stops with nothing launched,
# after every on-demand zone and unplaced attempt of both regions.
for dir in "$STUB_FIXTURES" "$STUB_FIXTURES/eu-west-1"; do
  for zone in us-west-2a us-west-2b us-west-2c eu-west-1a eu-west-1b eu-west-1c; do
    : >"$dir/no-capacity-$zone"
  done
  : >"$dir/no-capacity-unplaced"
done
run up --type g4dn.xlarge --disk 20
expect_nonzero "on-demand up with every attempt in both regions refused"
expect_err 'no region could launch g4dn\.xlarge; nothing was launched' "on-demand up with every attempt refused says nothing was launched"
expect_run_count "on-demand up with every attempt in both regions refused" 8
expect_no_fixed "terminate-instances" "on-demand up with every attempt refused terminates nothing"
clear_faults

# A type only Oregon offers: Ireland is asked for its zones and nothing else.
run up --type g6.xlarge --disk 40
expect_status 0 "on-demand up of a type only Oregon offers"
expect_out '^ec2-[a-z0-9]{3} ready$' "on-demand up of a type only Oregon offers prints the ready line"
expect_placements "on-demand up of a type only Oregon offers" "zone us-west-2a"
expect_region "Ireland is asked which zones offer the type" eu-west-1 \
  "ec2 describe-instance-type-offerings" "Values=g6.xlarge"
[ "$(grep -c '^eu-west-1 ec2 describe-instance-type-offerings ' "$STUB_REGION_LOG")" -eq 1 ] || fail "on-demand up of a type only Oregon offers: want one offering lookup in eu-west-1"
[ "$(grep -c '^eu-west-1 ec2 describe-instances ' "$STUB_REGION_LOG")" -eq 1 ] || fail "on-demand up of a type only Oregon offers: want one fleet describe-instances in eu-west-1"
[ "$(grep -c '^eu-west-1 ' "$STUB_REGION_LOG")" -eq 2 ] || fail "on-demand up of a type only Oregon offers made calls in eu-west-1 other than the offering lookup and the fleet describe"
expect_no_log 'pricing get-products' "on-demand up of a type only Oregon offers looks up no price"

# A type neither region offers: the launch stops before the base AMI, Tailscale or any launch call.
run up --type p5.48xlarge --disk 40
expect_nonzero "up of a type no region offers"
expect_err 'no region offers p5\.48xlarge' "up of a type no region offers names it"
expect_no_fixed "describe-images" "up of a type no region offers looks up no AMI"
expect_no_fixed "api/v2" "up of a type no region offers asks Tailscale nothing"
expect_no_launch "up of a type no region offers"

# Ireland's on-demand g4dn.xlarge is cheaper than Oregon's: Ireland's first zone is
# the first on-demand attempt, and nothing is warned.
cat >"$STUB_FIXTURES/eu-west-1/pricing-g4dn.xlarge.json" <<'FIXTURE'
{"PriceList":["{\"terms\":{\"OnDemand\":{\"X\":{\"priceDimensions\":{\"Y\":{\"pricePerUnit\":{\"USD\":\"0.4000000000\"}}}}}}}"]}
FIXTURE
run up --type g4dn.xlarge --disk 20
expect_status 0 "on-demand up with Ireland cheaper"
expect_out '^ec2-[a-z0-9]{3} ready$' "on-demand up with Ireland cheaper prints the ready line"
expect_placements "on-demand up with Ireland cheaper" "zone eu-west-1a"
expect_region "Ireland's cheaper on-demand launch uses Ireland's AMI and security group" eu-west-1 \
  "ec2 run-instances" "--image-id ami-irelandnew0002" "Groups=sg-0ireland0000001"
if grep -q 'cannot rank' "$ERR"; then fail "on-demand up with Ireland cheaper warned that it cannot rank the regions"; fi

# Ireland's price lookup fails while Ireland is the cheaper: the walk keeps the
# fixed order, Oregon first, prints one warning, and launches in Oregon.
inject eu-west-1-pricing-get-products
run up --type g4dn.xlarge --disk 20
expect_status 0 "on-demand up with Ireland's price lookup failing"
expect_out '^ec2-[a-z0-9]{3} ready$' "on-demand up with Ireland's price lookup failing prints the ready line"
expect_err '^ec2: cannot rank regions by on-demand price for g4dn\.xlarge; trying them in fixed order$' "on-demand up with Ireland's price lookup failing warns once in fixed order"
[ "$(grep -c 'cannot rank' "$ERR")" -eq 1 ] || fail "on-demand up with Ireland's price lookup failing: want exactly one warning"
expect_placements "on-demand up with Ireland's price lookup failing" "zone us-west-2a"
expect_no_fixed "terminate-instances" "on-demand up with Ireland's price lookup failing terminates nothing on success"
clear_faults
cat >"$STUB_FIXTURES/eu-west-1/pricing-g4dn.xlarge.json" <<'FIXTURE'
{"PriceList":["{\"terms\":{\"OnDemand\":{\"X\":{\"priceDimensions\":{\"Y\":{\"pricePerUnit\":{\"USD\":\"0.6120000000\"}}}}}}}"]}
FIXTURE

# Ireland's base AMI is stale: Ireland alone builds and registers an image in
# eu-west-1, and prunes only its own two oldest base AMIs.
use_eu_images images-stale images-registered
echo InsufficientInstanceCapacity >"$STUB_FIXTURES/fleet-errors"
rebuild_run up --type g4dn.xlarge --disk 40 --spot
expect_status 0 "spot up with Ireland's base AMI stale"
expect_out '^market spot eu-west-1a$' "spot up with Ireland's base AMI stale prints Ireland's market line"
expect_out '^ec2-[a-z0-9]{3} ready$' "spot up with Ireland's base AMI stale prints the ready line"
expect_fixed "coldsnap --region eu-west-1 upload --wait --no-progress --tag Key=fleet,Value=ec2-base $STUB_FIXTURES/nixos.raw" "Ireland uploads its image in eu-west-1"
expect_region "Ireland registers its image in eu-west-1" eu-west-1 \
  "ec2 register-image" "--tag-specifications ResourceType=image,Tags=[{Key=fleet,Value=ec2-base},{Key=fleet-toplevel,Value=fixture-toplevel-base}]"
expect_region "Ireland waits for its new AMI in eu-west-1" eu-west-1 "ec2 wait image-available --image-ids ami-irelandnew0005"
expect_region "Ireland prunes its second-oldest AMI in eu-west-1" eu-west-1 "ec2 deregister-image --image-id ami-irestale-mid2"
expect_region "Ireland prunes its oldest AMI in eu-west-1" eu-west-1 "ec2 deregister-image --image-id ami-irestale-old1"
expect_region "Ireland deletes the snapshot of its second-oldest AMI" eu-west-1 "ec2 delete-snapshot --snapshot-id snap-0e1d00000000012"
expect_region "Ireland deletes the snapshot of its oldest AMI" eu-west-1 "ec2 delete-snapshot --snapshot-id snap-0e1d00000000011"
expect_no_region "Ireland keeps its two newest AMIs" eu-west-1 \
  "deregister-image --image-id ami-irestale-new3" "deregister-image --image-id ami-irelandnew0005" "delete-snapshot --snapshot-id snap-0e1d00000000013"
expect_no_region "Oregon's AMIs are untouched when only Ireland rebuilds" us-west-2 \
  "register-image" "deregister-image" "delete-snapshot"
expect_lt "Ireland launches its new AMI" 2 '.ImageId == "ami-irelandnew0005"'
expect_lt "Ireland's new-AMI launch uses Ireland's security group" 2 '.NetworkInterfaces[0].Groups == ["sg-0ireland0000001"]'
expect_order "Ireland's image steps run in order before its launch" \
  "coldsnap --region eu-west-1 upload" \
  "aws ec2 register-image" \
  "aws ec2 wait image-available --image-ids ami-irelandnew0005" \
  "aws ec2 deregister-image --image-id ami-irestale-mid2" \
  "--launch-template-name $(lt_field 2 2)"
clear_faults
use_eu_images images-full images-registered

# The spot walk orders the regions by spot placement score, from one score call in
# us-west-2 that names every offering region and every spot type of the launch. Each
# case sets the scores or prices it needs and restores the default fixtures afterwards.

# Ireland's score is higher: Ireland's request is the first. No price is read.
cat >"$STUB_FIXTURES/scores-g4dn.xlarge.json" <<'FIXTURE'
{"SpotPlacementScores":[{"Region":"us-west-2","Score":3},{"Region":"eu-west-1","Score":7}]}
FIXTURE
run up --type g4dn.xlarge --disk 40 --spot
expect_status 0 "spot up with Ireland's score higher"
expect_out '^market spot eu-west-1a$' "spot up with Ireland's score higher prints Ireland's market line"
expect_out '^ec2-[a-z0-9]{3} ready$' "spot up with Ireland's score higher prints the ready line"
name=$(sed -n 's/ ready$//p' "$OUT")
expect_fleet_regions "spot up with Ireland's score higher" eu-west-1
[ "$(grep -c '^aws ec2 get-spot-placement-scores ' "$STUB_LOG")" -eq 1 ] || fail "spot up with Ireland's score higher: want exactly one score call"
expect_region "spot up with Ireland's score higher asks the scores in us-west-2 for both regions" us-west-2 \
  "ec2 get-spot-placement-scores" "--region-names us-west-2 eu-west-1" "--instance-types g4dn.xlarge" "--target-capacity 1"
[ "$(grep -c '^eu-west-1 .*get-spot-placement-scores' "$STUB_REGION_LOG")" -eq 0 ] || fail "spot up with Ireland's score higher asks a score in eu-west-1"
expect_no_log "describe-spot-price-history" "spot up with Ireland's score higher reads no spot price"
if grep -q 'cannot' "$ERR"; then fail "spot up with Ireland's score higher warned"; fi
expect_no_region "spot up with Ireland's score higher makes no launch call in Oregon" us-west-2 \
  "create-launch-template" "create-fleet" "describe-subnets"
expect_userdata "spot up with Ireland's score higher" "$name"
expect_no_fixed "terminate-instances" "spot up with Ireland's score higher terminates nothing on success"
clear_faults
cat >"$STUB_FIXTURES/scores-g4dn.xlarge.json" <<'FIXTURE'
{"SpotPlacementScores":[{"Region":"us-west-2","Score":5},{"Region":"eu-west-1","Score":5}]}
FIXTURE

# Scores tied and Ireland's spot price lower: Ireland's request is the first. Each
# region's price is read in each of its zones offering the type.
cat >"$STUB_FIXTURES/eu-west-1/spot-g4dn.xlarge.json" <<'FIXTURE'
{"SpotPriceHistory":[{"Timestamp":"2026-10-27T07:00:00+00:00","SpotPrice":"0.1800","AvailabilityZone":"eu-west-1a"}]}
FIXTURE
run up --type g4dn.xlarge --disk 40 --spot
expect_status 0 "spot up with scores tied and Ireland's spot price lower"
expect_out '^market spot eu-west-1a$' "spot up with scores tied and Ireland's spot price lower prints Ireland's market line"
expect_fleet_regions "spot up with scores tied and Ireland's spot price lower" eu-west-1
for zone in us-west-2a us-west-2b us-west-2c; do
  expect_region "scores tied: Oregon's spot price is read in $zone" us-west-2 \
    "describe-spot-price-history" "--instance-types g4dn.xlarge --availability-zone $zone"
done
for zone in eu-west-1a eu-west-1b eu-west-1c; do
  expect_region "scores tied: Ireland's spot price is read in $zone" eu-west-1 \
    "describe-spot-price-history" "--instance-types g4dn.xlarge --availability-zone $zone"
done
if grep -q 'cannot' "$ERR"; then fail "spot up with scores tied and Ireland's spot price lower warned"; fi
clear_faults
cat >"$STUB_FIXTURES/eu-west-1/spot-g4dn.xlarge.json" <<'FIXTURE'
{"SpotPriceHistory":[{"Timestamp":"2026-10-27T07:00:00+00:00","SpotPrice":"0.2400","AvailabilityZone":"eu-west-1a"}]}
FIXTURE

# Scores tied and the spot prices equal: the fixed order holds, Oregon first.
cat >"$STUB_FIXTURES/eu-west-1/spot-g4dn.xlarge.json" <<'FIXTURE'
{"SpotPriceHistory":[{"Timestamp":"2026-10-27T07:00:00+00:00","SpotPrice":"0.2100","AvailabilityZone":"eu-west-1a"}]}
FIXTURE
run up --type g4dn.xlarge --disk 40 --spot
expect_status 0 "spot up with scores tied and spot prices equal"
expect_fleet_regions "spot up with scores tied and spot prices equal" us-west-2
if grep -q 'cannot' "$ERR"; then fail "spot up with scores tied and spot prices equal warned"; fi
clear_faults
cat >"$STUB_FIXTURES/eu-west-1/spot-g4dn.xlarge.json" <<'FIXTURE'
{"SpotPriceHistory":[{"Timestamp":"2026-10-27T07:00:00+00:00","SpotPrice":"0.2400","AvailabilityZone":"eu-west-1a"}]}
FIXTURE

# Scores tied and Ireland's spot price has no history: the price cannot be read, so
# the fixed order holds, Oregon first, with one warning on stderr.
cat >"$STUB_FIXTURES/eu-west-1/spot-g4dn.xlarge.json" <<'FIXTURE'
{"SpotPriceHistory":[]}
FIXTURE
run up --type g4dn.xlarge --disk 40 --spot
expect_status 0 "spot up with Ireland's spot price unreadable"
expect_err '^ec2: cannot break the spot score tie for g4dn\.xlarge by price; trying them in fixed order$' "spot up with Ireland's spot price unreadable warns once in fixed order"
[ "$(grep -c 'cannot break the spot score tie' "$ERR")" -eq 1 ] || fail "spot up with Ireland's spot price unreadable: want exactly one warning"
expect_fleet_regions "spot up with Ireland's spot price unreadable" us-west-2
clear_faults
cat >"$STUB_FIXTURES/eu-west-1/spot-g4dn.xlarge.json" <<'FIXTURE'
{"SpotPriceHistory":[{"Timestamp":"2026-10-27T07:00:00+00:00","SpotPrice":"0.2400","AvailabilityZone":"eu-west-1a"}]}
FIXTURE

# The score lookup fails: the spot walk keeps the fixed order, Oregon's request then
# Ireland's, with one warning on stderr, and launches in Ireland.
inject ec2-get-spot-placement-scores
echo InsufficientInstanceCapacity >"$STUB_FIXTURES/fleet-errors"
run up --type g4dn.xlarge --disk 40 --spot
expect_status 0 "spot up with the score lookup failing"
expect_out '^market spot eu-west-1a$' "spot up with the score lookup failing prints Ireland's market line"
expect_err '^ec2: cannot rank regions by spot placement score for g4dn\.xlarge; trying them in fixed order$' "spot up with the score lookup failing warns in fixed order"
[ "$(grep -c 'cannot rank regions by spot' "$ERR")" -eq 1 ] || fail "spot up with the score lookup failing: want exactly one warning"
expect_fleet_regions "spot up with the score lookup failing" us-west-2 eu-west-1
clear_faults

# The score answer lacks Ireland's score: that counts as a failed lookup, so the
# walk keeps the fixed order and warns once. No price is read.
cat >"$STUB_FIXTURES/scores-g4dn.xlarge.json" <<'FIXTURE'
{"SpotPlacementScores":[{"Region":"us-west-2","Score":3}]}
FIXTURE
run up --type g4dn.xlarge --disk 40 --spot
expect_status 0 "spot up with Ireland's score missing from the answer"
expect_err '^ec2: cannot rank regions by spot placement score for g4dn\.xlarge; trying them in fixed order$' "spot up with Ireland's score missing from the answer warns in fixed order"
[ "$(grep -c 'cannot rank regions by spot' "$ERR")" -eq 1 ] || fail "spot up with Ireland's score missing from the answer: want exactly one warning"
expect_fleet_regions "spot up with Ireland's score missing from the answer" us-west-2
expect_no_log "describe-spot-price-history" "spot up with Ireland's score missing from the answer reads no spot price"
clear_faults
cat >"$STUB_FIXTURES/scores-g4dn.xlarge.json" <<'FIXTURE'
{"SpotPlacementScores":[{"Region":"us-west-2","Score":5},{"Region":"eu-west-1","Score":5}]}
FIXTURE

# Oregon-only types make no score call: commonframe-gate is a spot class and
# c8a.large is an ad-hoc spot type, and both are offered in Oregon alone.
use_images images-full images-registered-only
run up commonframe-gate
expect_status 0 "up commonframe-gate with no score call"
expect_no_log "get-spot-placement-scores" "up commonframe-gate makes no score call"
run up --type c8a.large --disk 40 --spot
expect_status 0 "ad-hoc spot up of an Oregon-only type"
expect_no_log "get-spot-placement-scores" "ad-hoc spot up of an Oregon-only type makes no score call"
clear_faults

# A class with a fallback type both regions offer is scored with all its spot types in
# one call. mixed-gate's own type, c8a.4xlarge, is Oregon's alone, and its fallback
# c8a.8xlarge is offered in both regions. Ireland scores higher, so its request is the
# first, and offers only the type it offers; the market line names the type the box
# runs on. The vCPU cap is checked against the larger type.
run up mixed-gate --spot-only
expect_status 0 "up mixed-gate with Ireland's score higher"
expect_out '^market spot eu-west-1a c8a\.8xlarge$' "up mixed-gate in Ireland names the zone and the fallback type"
expect_out '^mixed-gate-[a-z0-9]{3} ready$' "up mixed-gate prints the ready line"
[ "$(grep -c '^aws ec2 get-spot-placement-scores ' "$STUB_LOG")" -eq 1 ] || fail "up mixed-gate: want exactly one score call"
expect_region "up mixed-gate scores both types in one call" us-west-2 \
  "get-spot-placement-scores" "--region-names us-west-2 eu-west-1 --instance-types c8a.4xlarge c8a.8xlarge --target-capacity 1"
expect_fleet_regions "up mixed-gate" eu-west-1
expect_pools "up mixed-gate's Ireland request offers only the fallback, in Ireland's zones" 1 \
  "c8a.8xlarge subnet-0ireland1a" "c8a.8xlarge subnet-0ireland1b"
expect_log 'describe-instance-types --output json --instance-types c8a\.8xlarge' "up mixed-gate describes the fallback type for the vCPU cap"
clear_faults

# Ireland refuses: Oregon's request offers both types in each of its zones.
echo InsufficientInstanceCapacity >"$STUB_FIXTURES/eu-west-1/fleet-errors"
run up mixed-gate --spot-only
expect_status 0 "up mixed-gate with Ireland's pools refused"
expect_err '^ec2: no spot capacity for c8a\.8xlarge in eu-west-1 \(InsufficientInstanceCapacity\)$' "up mixed-gate names Ireland's refusal for the type it offered"
expect_fleet_regions "up mixed-gate with Ireland's pools refused" eu-west-1 us-west-2
expect_pools "up mixed-gate's Oregon request offers both types" 2 \
  "c8a.4xlarge subnet-0oregon2a" "c8a.4xlarge subnet-0oregon2b" "c8a.4xlarge subnet-0oregon2c" \
  "c8a.8xlarge subnet-0oregon2a" "c8a.8xlarge subnet-0oregon2b" "c8a.8xlarge subnet-0oregon2c"
expect_out '^market spot us-west-2a$' "up mixed-gate in Oregon on its own type prints the zone alone"
clear_faults

# Scores tied: each region's price is the lowest of its types in its zones, from one
# price call per zone naming every type the zone offers. Oregon is cheaper only through
# c8a.4xlarge, which Ireland does not offer, so Oregon goes first.
cat >"$STUB_FIXTURES/scores-c8a.4xlarge+c8a.8xlarge.json" <<'FIXTURE'
{"SpotPlacementScores":[{"Region":"us-west-2","Score":6},{"Region":"eu-west-1","Score":6}]}
FIXTURE
run up mixed-gate --spot-only
expect_status 0 "up mixed-gate with scores tied"
expect_fleet_regions "up mixed-gate with scores tied" us-west-2
for zone in us-west-2a us-west-2b us-west-2c; do
  expect_region "up mixed-gate with scores tied reads both types' prices in $zone" us-west-2 \
    "describe-spot-price-history" "--instance-types c8a.4xlarge c8a.8xlarge --availability-zone $zone"
done
for zone in eu-west-1a eu-west-1b; do
  expect_region "up mixed-gate with scores tied reads Ireland's one type's price in $zone" eu-west-1 \
    "describe-spot-price-history" "--instance-types c8a.8xlarge --availability-zone $zone"
done
if grep -q 'cannot' "$ERR"; then fail "up mixed-gate with scores tied warned"; fi
clear_faults
cat >"$STUB_FIXTURES/scores-c8a.4xlarge+c8a.8xlarge.json" <<'FIXTURE'
{"SpotPlacementScores":[{"Region":"us-west-2","Score":6},{"Region":"eu-west-1","Score":9}]}
FIXTURE

# up --type --disk --spot: ad-hoc spot box, no deploy.
run up --type c8a.large --disk 40 --spot
expect_status 0 "ad-hoc spot up"
expect_out '^ec2-[a-z0-9]{3} ready$' "ad-hoc spot up prints the ready line"
expect_out '^market spot us-west-2a$' "ad-hoc spot up prints the spot market line"
name=$(sed -n 's/ ready$//p' "$OUT")
tok=$(fleet_token_of 1)
expect_fleet_count "ad-hoc spot up" 1
expect_pools "ad-hoc spot up offers its type in every zone offering it" 1 \
  "c8a.large subnet-0oregon2a" "c8a.large subnet-0oregon2b"
expect_fixed "DefaultTargetCapacityType=spot" "ad-hoc --spot requests spot"
expect_lt "ad-hoc up sizes the root volume from --disk" 1 '.BlockDeviceMappings[0].Ebs.VolumeSize == 40'
expect_lt "ad-hoc up tags an adhoc instance with 24 max hours" 1 --arg n "$name" --arg t "$tok" \
  '(.TagSpecifications[] | select(.ResourceType == "instance") | .Tags) == [{"Key": "Name", "Value": $n}, {"Key": "fleet", "Value": "ec2"}, {"Key": "fleet-class", "Value": "adhoc"}, {"Key": "fleet-max-hours", "Value": "24"}, {"Key": "fleet-launch", "Value": $t}]'
expect_fixed "ResourceType=instance,Tags=[{Key=Name,Value=$name},{Key=fleet,Value=ec2},{Key=fleet-class,Value=adhoc},{Key=fleet-max-hours,Value=24},{Key=fleet-launch,Value=$tok}]" "ad-hoc up tags the instance on the request"
expect_lt "ad-hoc up launches with no instance profile" 1 'has("IamInstanceProfile") | not'
expect_fixed "joshsymonds@$name true" "ad-hoc up waits for ssh"
expect_fixed "nix build --no-link --print-out-paths /fixture/flake#nixosConfigurations.ec2-base.config.system.build.toplevel" "ad-hoc up builds the base toplevel to compare"
[ "$(grep -c '^nix build' "$STUB_LOG")" -eq 1 ] || fail "ad-hoc up builds more than the base toplevel"
expect_no_fixed "nix copy" "ad-hoc up copies nothing"
expect_no_fixed "nix-env" "ad-hoc up sets no profile"
expect_no_fixed "switch-to-configuration" "ad-hoc up switches nothing"
expect_no_fixed "nix eval" "ad-hoc up reads no class data"
expect_no_fixed "terminate-instances" "ad-hoc up terminates nothing on success"
expect_userdata "ad-hoc spot up" "$name"

# up --type --disk without --spot: on-demand with run-instances, no market options and
# no spot call.
run up --type m8a.large --disk 20
expect_status 0 "ad-hoc on-demand up"
expect_out '^ec2-[a-z0-9]{3} ready$' "ad-hoc on-demand up prints the ready line"
name=$(sed -n 's/ ready$//p' "$OUT")
expect_fixed "--instance-type m8a.large" "ad-hoc on-demand up sets the instance type"
expect_fixed "--block-device-mappings DeviceName=/dev/xvda,Ebs={VolumeSize=20,VolumeType=gp3,DeleteOnTermination=true}" "ad-hoc on-demand up sizes the root volume from --disk"
expect_fixed "--network-interfaces DeviceIndex=0,AssociatePublicIpAddress=true,Groups=sg-0fixture0000001" "ad-hoc on-demand up attaches the ec2-fleet group with a public address"
expect_fixed "--metadata-options HttpTokens=required,HttpPutResponseHopLimit=1,HttpEndpoint=enabled" "ad-hoc on-demand up requires IMDSv2 with hop limit 1"
expect_fixed "--instance-initiated-shutdown-behavior terminate" "ad-hoc on-demand up terminates on shutdown"
expect_fixed "ResourceType=instance,Tags=[{Key=Name,Value=$name},{Key=fleet,Value=ec2},{Key=fleet-class,Value=adhoc},{Key=fleet-max-hours,Value=24}]" "ad-hoc on-demand up tags the instance"
expect_fixed "ResourceType=volume,Tags=[{Key=fleet,Value=ec2},{Key=Name,Value=$name}]" "ad-hoc on-demand up tags the volume"
expect_fixed "--user-data file://" "ad-hoc on-demand up passes user-data as a file"
expect_no_fixed "--key-name" "ad-hoc on-demand up launches with no key pair"
expect_no_fixed "--instance-market-options" "ad-hoc on-demand up requests no spot"
expect_fixed "--placement AvailabilityZone=us-west-2a" "ad-hoc on-demand up places its first on-demand attempt in the first sorted zone"
expect_log 'describe-instance-type-offerings' "ad-hoc on-demand up lists zones"
expect_out '^market on-demand$' "ad-hoc on-demand up prints the on-demand market line"
expect_run_count "ad-hoc on-demand up" 1
expect_no_log '^aws ec2 (create-fleet|create-launch-template|get-spot-placement-scores|describe-subnets) ' "ad-hoc on-demand up makes no spot call"
expect_userdata "ad-hoc on-demand up" "$name"

# A warning on stderr from a successful run-instances is shown, and is not part
# of the instance id: the launched instance is the one waited on and kept.
: >"$STUB_FIXTURES/warn-run-instances"
run up --type m8a.large --disk 20
expect_status 0 "ad-hoc up with a warning from run-instances"
expect_err 'stub aws: a warning from run-instances' "ad-hoc up with a warning from run-instances shows the warning"
expect_fixed "aws ec2 wait instance-running --instance-ids i-0launched00000001" "ad-hoc up with a warning from run-instances waits for the launched instance"
expect_no_fixed "terminate-instances" "ad-hoc up with a warning from run-instances terminates nothing"

# With the launcher's stderr closed, relaying that warning fails after the
# launch, and the launched instance is still terminated.
: >"$STUB_LOG"
if "$EC2" up --type m8a.large --disk 20 >"$OUT" 2>&-; then STATUS=0; else STATUS=$?; fi
expect_nonzero "ad-hoc up with a warning from run-instances and stderr closed"
expect_terminated "ad-hoc up with a warning from run-instances and stderr closed"
clear_faults

# up muniment-runner: on-demand class with its own disk and max hours.
run up muniment-runner
expect_status 0 "up muniment-runner"
expect_out '^muniment-runner-[a-z0-9]{3} ready$' "up muniment-runner prints the ready line"
name=$(sed -n 's/ ready$//p' "$OUT")
expect_fixed "--instance-type m8a.2xlarge" "up muniment-runner sets its instance type"
expect_fixed "Ebs={VolumeSize=200,VolumeType=gp3,DeleteOnTermination=true}" "up muniment-runner sizes its root volume"
expect_fixed "ResourceType=instance,Tags=[{Key=Name,Value=$name},{Key=fleet,Value=ec2},{Key=fleet-class,Value=muniment-runner},{Key=fleet-max-hours,Value=12}]" "up muniment-runner tags its max hours"
expect_no_fixed "--instance-market-options" "up muniment-runner requests no spot"
expect_fixed "--iam-instance-profile Name=ec2-fleet-cache" "up muniment-runner launches with the cache instance profile"
expect_fixed "--placement AvailabilityZone=us-west-2a" "up muniment-runner places its first on-demand attempt in the first sorted zone"
expect_log 'describe-instance-type-offerings' "up muniment-runner lists zones"
expect_out '^market on-demand$' "up muniment-runner prints the on-demand market line"
expect_run_count "up muniment-runner" 1
expect_fixed "nix copy --no-check-sigs --substitute-on-destination --to ssh-ng://joshsymonds@$name /nix/store/fixture-toplevel-muniment-runner" "up muniment-runner copies its own toplevel"
expect_fixed "joshsymonds@$name sudo /nix/store/fixture-toplevel-muniment-runner/bin/switch-to-configuration switch" "up muniment-runner switches its own toplevel"

# An in-place switch of a cache class that exits 4 with only ec2-s3-cache failed
# keeps the box up cold: one stderr line names the cold cache, and the ready line
# is still last on stdout.
printf '4\n' >"$STUB_FIXTURES/switch-status"
printf 'ec2-s3-cache.service loaded failed failed S3 cache mount\n' >"$STUB_FIXTURES/failed-units"
run up muniment-runner
expect_status 0 "up muniment-runner with the switch exiting 4 and only ec2-s3-cache failed"
expect_err 'cold cache' "up muniment-runner with the switch exiting 4 and only ec2-s3-cache failed names the cold cache"
expect_no_fixed "terminate-instances" "up muniment-runner with the switch exiting 4 and only ec2-s3-cache failed keeps the box"
expect_fixed "systemctl list-units --state=failed --plain --no-legend --no-pager" "up muniment-runner with the switch exiting 4 queries the failed units"
expect_out '^muniment-runner-[a-z0-9]{3} ready$' "up muniment-runner with the switch exiting 4 and only ec2-s3-cache failed prints the ready line"
name2=$(sed -n 's/ ready$//p' "$OUT")
[ "$(tail -n 1 "$OUT")" = "$name2 ready" ] || fail "up muniment-runner with the switch exiting 4 and only ec2-s3-cache failed: the ready line is not last"

# Exit 4 with another unit failed too is a real switch failure: the box dies.
printf 'ec2-s3-cache.service loaded failed failed S3 cache mount\nsshd.service loaded failed failed OpenSSH\n' >"$STUB_FIXTURES/failed-units"
run up muniment-runner
expect_nonzero "up muniment-runner with the switch exiting 4 and another unit failed"
expect_terminated "up muniment-runner with the switch exiting 4 and another unit failed"

# Exit 4 with no failed unit listed is a real switch failure too.
printf '' >"$STUB_FIXTURES/failed-units"
run up muniment-runner
expect_nonzero "up muniment-runner with the switch exiting 4 and no unit failed"
expect_terminated "up muniment-runner with the switch exiting 4 and no unit failed"

# Any other switch exit status is a real switch failure, even when only
# ec2-s3-cache failed.
printf 'ec2-s3-cache.service loaded failed failed S3 cache mount\n' >"$STUB_FIXTURES/failed-units"
printf '1\n' >"$STUB_FIXTURES/switch-status"
run up muniment-runner
expect_nonzero "up muniment-runner with the switch exiting 1"
expect_terminated "up muniment-runner with the switch exiting 1"

# A failed failed-unit query after exit 4 is a real switch failure.
printf '4\n' >"$STUB_FIXTURES/switch-status"
inject ssh-failed-units
run up muniment-runner
expect_nonzero "up muniment-runner with the failed-unit query failing"
expect_terminated "up muniment-runner with the failed-unit query failing"
clear_faults

# A class without cache is a real switch failure even when only ec2-s3-cache
# failed.
printf '4\n' >"$STUB_FIXTURES/switch-status"
printf 'ec2-s3-cache.service loaded failed failed S3 cache mount\n' >"$STUB_FIXTURES/failed-units"
run up commonframe-gate
expect_nonzero "up commonframe-gate with the switch exiting 4 and only ec2-s3-cache failed"
expect_terminated "up commonframe-gate with the switch exiting 4 and only ec2-s3-cache failed"
clear_faults

# up muniment-runner with Ireland offering m8a.2xlarge too, Oregon cheaper, and every
# Oregon on-demand attempt refused: the walk takes Oregon's zones and unplaced
# attempt, then Ireland's first zone.
cat >"$STUB_FIXTURES/eu-west-1/offerings-m8a.2xlarge.json" <<'FIXTURE'
{"InstanceTypeOfferings":[
{"InstanceType":"m8a.2xlarge","Location":"eu-west-1c","LocationType":"availability-zone"},
{"InstanceType":"m8a.2xlarge","Location":"eu-west-1a","LocationType":"availability-zone"},
{"InstanceType":"m8a.2xlarge","Location":"eu-west-1b","LocationType":"availability-zone"}
]}
FIXTURE
cat >"$STUB_FIXTURES/eu-west-1/pricing-m8a.2xlarge.json" <<'FIXTURE'
{"PriceList":["{\"terms\":{\"OnDemand\":{\"X\":{\"priceDimensions\":{\"Y\":{\"pricePerUnit\":{\"USD\":\"0.4500000000\"}}}}}}}"]}
FIXTURE
: >"$STUB_FIXTURES/no-capacity-us-west-2a"
: >"$STUB_FIXTURES/no-capacity-us-west-2b"
: >"$STUB_FIXTURES/no-capacity-us-west-2c"
: >"$STUB_FIXTURES/no-capacity-unplaced"
run up muniment-runner
expect_status 0 "up muniment-runner with Oregon's on-demand walk refused"
expect_out '^market on-demand$' "up muniment-runner with Oregon's on-demand walk refused prints the on-demand market line"
expect_out '^muniment-runner-[a-z0-9]{3} ready$' "up muniment-runner with Oregon's on-demand walk refused prints the ready line"
expect_placements "up muniment-runner with Oregon's on-demand walk refused" \
  "zone us-west-2a" "zone us-west-2b" "zone us-west-2c" "unplaced" "zone eu-west-1a"
expect_region "up muniment-runner's Ireland launch uses Ireland's AMI and security group" eu-west-1 \
  "ec2 run-instances" "--image-id ami-irelandnew0002" "Groups=sg-0ireland0000001" "--placement AvailabilityZone=eu-west-1a"
clear_faults
echo '{"InstanceTypeOfferings":[]}' >"$STUB_FIXTURES/eu-west-1/offerings-m8a.2xlarge.json"
rm -f "$STUB_FIXTURES/eu-west-1/pricing-m8a.2xlarge.json"

# up reboot-probe: a class with reboot = true deploys with switch-to-configuration
# boot, reboots the box and waits for a new boot id, and prints the ready line last.
TL_REBOOT=/nix/store/fixture-toplevel-reboot-probe
run up reboot-probe
expect_status 0 "up reboot-probe"
expect_out '^reboot-probe-[a-z0-9]{3} ready$' "up reboot-probe prints the ready line"
name=$(sed -n 's/ ready$//p' "$OUT")
[ "$(tail -n 1 "$OUT")" = "$name ready" ] || fail "up reboot-probe: the ready line is not the last stdout line"
expect_fixed "nix build --no-link --print-out-paths /fixture/flake#nixosConfigurations.ec2-reboot-probe.config.system.build.toplevel" "up reboot-probe builds its class toplevel"
expect_userdata "up reboot-probe" "$name"
expect_no_fixed "switch-to-configuration switch" "up reboot-probe switches nothing in place"
expect_order "up reboot-probe orders copy, profile, boot id read, boot switch, reboot" \
  "nix copy --no-check-sigs --substitute-on-destination --to ssh-ng://joshsymonds@$name $TL_REBOOT" \
  "joshsymonds@$name sudo nix-env -p /nix/var/nix/profiles/system --set $TL_REBOOT" \
  "joshsymonds@$name cat /proc/sys/kernel/random/boot_id" \
  "joshsymonds@$name sudo $TL_REBOOT/bin/switch-to-configuration boot" \
  "joshsymonds@$name sudo systemctl reboot"
reboot_line=$(grep -F -n -- "joshsymonds@$name sudo systemctl reboot" "$STUB_LOG" | cut -d: -f1)
boot_reads=$(grep -F -c -- "joshsymonds@$name cat /proc/sys/kernel/random/boot_id" "$STUB_LOG")
last_boot_line=$(grep -F -n -- "joshsymonds@$name cat /proc/sys/kernel/random/boot_id" "$STUB_LOG" | tail -n 1 | cut -d: -f1)
if [ "$boot_reads" -ne 2 ] || [ -z "$reboot_line" ] || [ "$last_boot_line" -le "$reboot_line" ]; then
  fail "up reboot-probe: want two boot id reads, the second after the reboot request"
fi
mux_calls=$(grep -E '^ssh ' "$STUB_LOG" | grep -F -- "joshsymonds@$name")
[ "$(printf '%s\n' "$mux_calls" | grep -c .)" -eq 6 ] || fail "up reboot-probe made an unexpected number of ssh calls to $name"
while IFS= read -r call; do
  case $call in *"-o ControlMaster=no"*) ;; *) fail "up reboot-probe: ssh call without ControlMaster=no: $call" ;; esac
  case $call in *"-o ControlPath=none"*) ;; *) fail "up reboot-probe: ssh call without ControlPath=none: $call" ;; esac
done <<<"$mux_calls"
# Every call on the reboot path is bounded on the client side, so a connection
# that never answers or goes silent ends the call.
bounded_calls=$(printf '%s\n' "$mux_calls" | grep -E 'boot_id|switch-to-configuration boot|systemctl reboot')
[ "$(printf '%s\n' "$bounded_calls" | grep -c .)" -eq 4 ] || fail "up reboot-probe: want four reboot-path ssh calls to $name"
while IFS= read -r call; do
  for opt in ConnectTimeout= ServerAliveInterval= ServerAliveCountMax=; do
    case $call in *"-o $opt"*) ;; *) fail "up reboot-probe: reboot-path ssh call without -o $opt: $call" ;; esac
  done
done <<<"$bounded_calls"
expect_no_fixed "terminate-instances" "up reboot-probe terminates nothing on success"

# The reboot request's ssh exit status does not fail the launch: the new boot id
# is the evidence.
inject ssh-reboot
run up reboot-probe
expect_status 0 "up reboot-probe with the reboot request failing"
expect_out '^reboot-probe-[a-z0-9]{3} ready$' "up reboot-probe with the reboot request failing prints the ready line"
expect_no_fixed "terminate-instances" "up reboot-probe with the reboot request failing terminates nothing"
clear_faults

# A box that answers the old boot id to its first two polls after the reboot is
# polled again until a new one answers. Three reads after the reboot request
# prove the wait loops rather than reading once; the launch ends ready. The poll
# interval is 0 in this test, so the polls follow one another at once.
printf '2\n' >"$STUB_FIXTURES/boot-id-lag"
export EC2_FLEET_READY_TIMEOUT=60
run up reboot-probe
expect_status 0 "up reboot-probe with two stale boot id polls"
expect_out '^reboot-probe-[a-z0-9]{3} ready$' "up reboot-probe with two stale boot id polls prints the ready line"
name=$(sed -n 's/ ready$//p' "$OUT")
[ "$(tail -n 1 "$OUT")" = "$name ready" ] || fail "up reboot-probe with two stale boot id polls: the ready line is not the last stdout line"
reboot_line=$(grep -F -n -- "joshsymonds@$name sudo systemctl reboot" "$STUB_LOG" | cut -d: -f1)
polls=$(tail -n +"$((reboot_line + 1))" "$STUB_LOG" | grep -F -c -- "joshsymonds@$name cat /proc/sys/kernel/random/boot_id")
[ "$polls" -eq 3 ] || fail "up reboot-probe with two stale boot id polls: want three polls after the reboot request, got $polls"
expect_no_fixed "terminate-instances" "up reboot-probe with two stale boot id polls terminates nothing"
unset EC2_FLEET_READY_TIMEOUT
rm -f "$STUB_FIXTURES/boot-id-lag"

# A reboot class whose box never reports a new boot id fails within the timeout,
# after the reboot request, and terminates the box.
export EC2_FLEET_READY_TIMEOUT=0
printf '%s\n' "$BOOT_BEFORE" >"$STUB_FIXTURES/boot-id-after"
run up reboot-probe
expect_nonzero "up reboot-probe whose boot id never changes"
expect_terminated "up reboot-probe whose boot id never changes"
expect_no_out ' ready$' "up reboot-probe whose boot id never changes prints no ready line"
expect_fixed "sudo systemctl reboot" "up reboot-probe whose boot id never changes requests the reboot"
printf '%s\n' "$BOOT_AFTER" >"$STUB_FIXTURES/boot-id-after"

# An empty boot id after the reboot is not evidence of a new boot.
: >"$STUB_FIXTURES/boot-id-after"
run up reboot-probe
expect_nonzero "up reboot-probe with an empty boot id after the reboot"
expect_terminated "up reboot-probe with an empty boot id after the reboot"
expect_no_out ' ready$' "up reboot-probe with an empty boot id after the reboot prints no ready line"
printf '%s\n' "$BOOT_AFTER" >"$STUB_FIXTURES/boot-id-after"
unset EC2_FLEET_READY_TIMEOUT

# A failed or empty boot id read before the reboot stops before the switch.
inject ssh-boot-id
run up reboot-probe
expect_nonzero "up reboot-probe with the boot id read failing"
expect_terminated "up reboot-probe with the boot id read failing"
expect_no_fixed "switch-to-configuration" "up reboot-probe with the boot id read failing switches nothing"
expect_no_fixed "systemctl reboot" "up reboot-probe with the boot id read failing reboots nothing"
clear_faults
: >"$STUB_FIXTURES/boot-id-before"
run up reboot-probe
expect_nonzero "up reboot-probe with an empty boot id before the reboot"
expect_terminated "up reboot-probe with an empty boot id before the reboot"
expect_no_fixed "switch-to-configuration" "up reboot-probe with an empty boot id before the reboot switches nothing"
printf '%s\n' "$BOOT_BEFORE" >"$STUB_FIXTURES/boot-id-before"

# A failed boot switch stops before the reboot request and terminates the box.
inject ssh-switch-boot
run up reboot-probe
expect_nonzero "up reboot-probe with the boot switch failing"
expect_terminated "up reboot-probe with the boot switch failing"
expect_no_fixed "systemctl reboot" "up reboot-probe with the boot switch failing reboots nothing"
expect_no_fixed "switch-to-configuration switch" "up reboot-probe with the boot switch failing switches in place"
clear_faults

# Warden operations: a single request must not overlap its own regional fallback.
echo 1 >"$STUB_FIXTURES/running-fail-left"
: >"$STUB_FIXTURES/fail-termination-wait"
run up --type g4dn.xlarge --disk 40 --spot-only
expect_nonzero "draining first region"
expect_fleet_count "no second purchase while draining" 1
expect_region "wait in issuing region" us-west-2 "wait instance-terminated --instance-ids i-0launched00000001"
rm -f "$STUB_FIXTURES/fail-termination-wait"

echo 1 >"$STUB_FIXTURES/running-fail-left"
: >"$STUB_FIXTURES/still-draining"
run up --type g4dn.xlarge --disk 40 --spot-only --operation draining
expect_nonzero "waiter alone cannot establish destruction"
expect_fleet_count "draining instance despite waiter success" 1
rm -f "$STUB_FIXTURES/still-draining"

echo 1 >"$STUB_FIXTURES/running-fail-left"
CHECK_OPERATION=regional run up --type g4dn.xlarge --disk 40 --spot-only --operation regional
expect_status 0 "fallback after destruction"
expect_fleet_regions "fallback after destruction" us-west-2 eu-west-1
first_token=$(fleet_token_of 1)
second_token=$(fleet_token_of 2)
wait_line=$(grep -n 'wait instance-terminated' "$STUB_LOG" | head -1 | cut -d: -f1)
purchase_line=$(grep -n 'ec2 create-fleet ' "$STUB_LOG" | sed -n '2p' | cut -d: -f1)
[ -n "$wait_line" ] && [ -n "$purchase_line" ] && [ "$wait_line" -lt "$purchase_line" ] ||
  fail "fallback before destruction barrier"
run operation regional
expect_status 0 "read durable launch attempts"
jq -e --arg a "$first_token" --arg b "$second_token" '
  .operation == "regional" and .action == "launch" and
  ([.events[] | select(.phase == "issuing") | .token] == [$a,$b]) and
  any(.events[]; .phase == "terminated" and .region == "us-west-2") and
  (.events[-1] | .phase == "ready" and .region == "eu-west-1" and .instance == "i-0launched00000001")
' "$OUT" >/dev/null || fail "incomplete regional operation history"
run up --type g4dn.xlarge --disk 40 --spot-only --operation regional
expect_nonzero "replay after success"
expect_no_log 'create-fleet' "no second dispatch on replay"

: >"$STUB_FIXTURES/fleet-timeout"
run up --type g4dn.xlarge --disk 40 --spot-only --operation ambiguous
expect_nonzero "uncertain purchase"
lost_token=$(fleet_token_of 1)
rm -f "$STUB_FIXTURES/fleet-timeout"
run operation ambiguous
expect_status 0 "recover uncertain operation"
jq -e --arg token "$lost_token" '.events[-1] | .phase == "issuing" and .token == $token and .region == "us-west-2"' "$OUT" >/dev/null ||
  fail "uncertain purchase lost its correlation"
run up --type g4dn.xlarge --disk 40 --spot-only --operation ambiguous
expect_nonzero "refuse blind retry"
expect_no_log 'create-fleet' "no second purchase after timeout"
run operation ../outside
expect_nonzero "reject traversal"

run down commonframe-gate-a1b --operation wrong-id us-west-2 i-original
expect_nonzero "reject same-name replacement"
expect_no_log 'terminate-instances' "replacement untouched"
run down commonframe-gate-a1b --operation wrong-region eu-west-1 i-0fixture00000001
expect_nonzero "reject wrong region"
expect_no_log 'terminate-instances' "wrong region untouched"
run down commonframe-gate-a1b --operation exact us-west-2 i-0fixture00000001
expect_status 0 "retire exact instance"
expect_region "retire verified instance" us-west-2 "terminate-instances --instance-ids i-0fixture00000001"
expect_region "wait for verified instance" us-west-2 "wait instance-terminated --instance-ids i-0fixture00000001"
run operation exact
expect_status 0 "recover retirement"
jq -e '.action == "retire" and (.events[-1] | .phase == "terminated" and .instance == "i-0fixture00000001")' "$OUT" >/dev/null ||
  fail "retirement receipt lost"
run down commonframe-gate-a1b --operation exact us-west-2 i-0fixture00000001
expect_nonzero "reject retirement replay"
expect_no_log 'terminate-instances' "no second retirement"
# End Warden operations

# A box whose running wait fails is terminated once, in its region, and the launch goes
# on to the next region with a fresh name, key and user-data. Oregon's request launches
# a box whose running wait fails once; Ireland's request launches one that reaches
# running, and the launch ends ready with the market line of that box.
echo 1 >"$STUB_FIXTURES/running-fail-left"
run up --type g4dn.xlarge --disk 40 --spot
expect_status 0 "spot up with Oregon's box failing its running wait once"
expect_out '^market spot eu-west-1a$' "spot up with Oregon's box failing its running wait prints the market line of the box that ran"
[ "$(grep -c '^market ' "$OUT")" -eq 1 ] || fail "spot up with Oregon's box failing its running wait: want exactly one market line"
expect_out '^ec2-[a-z0-9]{3} ready$' "spot up with Oregon's box failing its running wait prints the ready line"
name2=$(sed -n 's/ ready$//p' "$OUT")
[ "$(tail -n 1 "$OUT")" = "$name2 ready" ] || fail "spot up with Oregon's box failing its running wait: the ready line is not last"
expect_err '^ec2: i-0launched00000001 did not reach running in us-west-2; terminated it$' "spot up with Oregon's box failing its running wait names the terminated box and region"
expect_fleet_regions "spot up with Oregon's box failing its running wait" us-west-2 eu-west-1
expect_terminated "spot up with Oregon's box failing its running wait"
expect_region "spot up with Oregon's box failing its running wait terminates it in us-west-2" us-west-2 \
  "terminate-instances --instance-ids i-0launched00000001"
expect_no_region "spot up with Oregon's box failing its running wait terminates nothing in eu-west-1" eu-west-1 "terminate-instances"
first_wait=$(grep -F -n -m1 -- 'aws ec2 wait instance-running' "$STUB_LOG" | cut -d: -f1)
term_line=$(grep -F -n -m1 -- 'terminate-instances --instance-ids i-0launched00000001' "$STUB_LOG" | cut -d: -f1)
second_lt=$(grep -E -n '^aws ec2 create-launch-template ' "$STUB_LOG" | sed -n 2p | cut -d: -f1)
if [ -z "$first_wait" ] || [ -z "$term_line" ] || [ -z "$second_lt" ] ||
  [ "$term_line" -le "$first_wait" ] || [ "$second_lt" -le "$term_line" ]; then
  fail "spot up with Oregon's box failing its running wait: want Oregon's running wait, then its terminate, then Ireland's launch template"
fi
name1=$(sed -n 's/^EC2_FLEET_NAME=//p' "$STUB_FIXTURES/user-data.1.seen" 2>/dev/null)
name2_ud=$(sed -n 's/^EC2_FLEET_NAME=//p' "$STUB_FIXTURES/user-data.2.seen" 2>/dev/null)
[ "$name2_ud" = "$name2" ] || fail "spot up with Oregon's box failing its running wait: the ready box is not Ireland's name"
if [ -z "$name1" ] || [ "$name1" = "$name2" ]; then
  fail "spot up with Oregon's box failing its running wait: Ireland's request reuses Oregon's name"
fi
expect_attempt_userdata "spot up with Oregon's box failing its running wait: Oregon" 1 "$name1" "$AUTHKEY"
expect_attempt_userdata "spot up with Oregon's box failing its running wait: Ireland" 2 "$name2" "$AUTHKEY-2"
clear_faults

# Every spot pool and placed attempt refused, so the unplaced on-demand launch is the
# last attempt, and its running wait fails. Nothing is left running: that box is
# terminated once, nothing is printed as the launched box, and the launch exits nonzero.
echo InsufficientInstanceCapacity >"$STUB_FIXTURES/fleet-errors"
: >"$STUB_FIXTURES/no-capacity-us-west-2a"
: >"$STUB_FIXTURES/no-capacity-us-west-2b"
: >"$STUB_FIXTURES/no-capacity-us-west-2c"
echo 1 >"$STUB_FIXTURES/running-fail-left"
run up commonframe-gate
expect_nonzero "up commonframe-gate with the running wait failing on the last attempt"
expect_err 'no region could launch c8a\.4xlarge; nothing was launched' "up with the running wait failing on the last attempt names the exhausted walk"
expect_fleet_count "up with the running wait failing on the last attempt" 1
expect_placements "up with the running wait failing on the last attempt" \
  "zone us-west-2a" "zone us-west-2b" "zone us-west-2c" "unplaced"
expect_terminated "up with the running wait failing on the last attempt"
expect_region "up with the running wait failing on the last attempt terminates its box in us-west-2" us-west-2 \
  "terminate-instances --instance-ids i-0launched00000001"
expect_no_out ' ready$' "up with the running wait failing on the last attempt prints no ready line"
expect_no_out '^market ' "up with the running wait failing on the last attempt prints no market line"
expect_no_fixed "nix copy" "up with the running wait failing on the last attempt copies nothing"
clear_faults

# A failure after a box launched terminates it and exits nonzero. A persistent
# running-wait failure fails every attempt: the fleet's box and each run-instances
# call's box is terminated once, and the walk ends.
export EC2_FLEET_READY_TIMEOUT=0
for fault in running-wait ssh-probe nix-copy ssh-nix-env ssh-switch; do
  inject "$fault"
  run up commonframe-gate
  expect_nonzero "up commonframe-gate with $fault failing"
  if [ "$fault" = running-wait ]; then
    expect_fleet_count "up commonframe-gate with running-wait failing" 1
    expect_run_count "up commonframe-gate with running-wait failing" 4
    expect_terminations "up commonframe-gate with running-wait failing" 5
  else
    expect_terminated "up commonframe-gate with $fault failing"
  fi
  case "$fault" in
    running-wait | ssh-probe) expect_no_fixed "nix copy" "up with $fault failing does not copy" ;;
    nix-copy) expect_no_fixed "nix-env" "up with nix-copy failing does not set the profile" ;;
    ssh-nix-env) expect_no_fixed "switch-to-configuration" "up with ssh-nix-env failing does not switch" ;;
  esac
  clear_faults
done

for fault in running-wait ssh-probe; do
  inject "$fault"
  run up --type c8a.large --disk 40 --spot
  expect_nonzero "ad-hoc up with $fault failing"
  if [ "$fault" = running-wait ]; then
    expect_fleet_count "ad-hoc up with running-wait failing" 1
    expect_run_count "ad-hoc up with running-wait failing" 3
    expect_terminations "ad-hoc up with running-wait failing" 4
  else
    expect_terminated "ad-hoc up with $fault failing"
  fi
  clear_faults
done
# If even the termination wait fails we cannot proceed to on-demand either.
inject ec2-wait
run up commonframe-gate
expect_nonzero "no confirmed termination"
expect_fleet_count "no confirmed termination" 1
expect_run_count "no on-demand purchase without confirmed termination" 0
expect_terminations "terminate once when both waits fail" 1
clear_faults
unset EC2_FLEET_READY_TIMEOUT

# A refused create-fleet or run-instances call launched nothing: the lookup finds no
# box, and nothing is waited on or terminated.
inject ec2-create-fleet
run up commonframe-gate
expect_nonzero "up with create-fleet refused"
expect_err 'AccessDenied' "up with create-fleet refused prints the refusal"
expect_no_fixed "wait instance-running" "up with create-fleet refused waits for nothing"
expect_no_fixed "terminate-instances" "up with create-fleet refused terminates nothing"
expect_run_count "up with create-fleet refused" 0
clear_faults
inject ec2-run-instances
run up --type m8a.large --disk 20
expect_nonzero "up with run-instances refused"
expect_no_fixed "wait instance-running" "up with run-instances refused waits for nothing"
expect_no_fixed "terminate-instances" "up with run-instances refused terminates nothing"
clear_faults

# An interrupt after the launch, during the ssh readiness probe, terminates the
# launched box once and exits nonzero. The probe succeeds once released, so a
# launcher that ignores the signal would finish the launch and exit 0.
for sig in TERM INT HUP; do
  hold_step=ssh-probe
  hold_signal=$sig
  run up commonframe-gate
  hold_step=
  hold_signal=
  expect_nonzero "up commonframe-gate with SIG$sig during the ssh probe"
  expect_terminated "up commonframe-gate with SIG$sig during the ssh probe"
done

# A signal during create-fleet. The held call returns a box: the launcher exits nonzero
# after that one call, before the running wait; it deletes the template, and on_exit
# terminates the box by its id once. INT also goes to the launcher's process group, so
# the call must survive it.
for sig in TERM INT HUP; do
  if [ "$sig" = INT ]; then signal_group=yes; fi
  hold_step=create-fleet
  hold_signal=$sig
  run up commonframe-gate
  hold_step=
  hold_signal=
  signal_group=
  expect_nonzero "up commonframe-gate with SIG$sig during a create-fleet call that launches a box"
  expect_terminated "up commonframe-gate with SIG$sig during a create-fleet call that launches a box"
  expect_fleet_count "up commonframe-gate with SIG$sig during a create-fleet call that launches a box" 1
  expect_region "up commonframe-gate with SIG$sig during a create-fleet call that launches a box deletes the template" us-west-2 \
    "delete-launch-template --launch-template-name $(lt_field 1 2)"
  expect_no_fixed "wait instance-running" "up commonframe-gate with SIG$sig during a create-fleet call that launches a box waits for nothing"
done

# The held create-fleet call is refused for capacity: it launched nothing, so the
# launcher exits after that one call, making no on-demand attempt and terminating
# nothing.
for sig in TERM INT HUP; do
  if [ "$sig" = INT ]; then signal_group=yes; fi
  echo InsufficientInstanceCapacity >"$STUB_FIXTURES/fleet-errors"
  hold_step=create-fleet
  hold_signal=$sig
  run up commonframe-gate
  hold_step=
  hold_signal=
  signal_group=
  clear_faults
  expect_nonzero "up commonframe-gate with SIG$sig during a create-fleet call refused for capacity"
  expect_fleet_count "up commonframe-gate with SIG$sig during a create-fleet call refused for capacity" 1
  expect_run_count "up commonframe-gate with SIG$sig during a create-fleet call refused for capacity" 0
  expect_no_fixed "terminate-instances" "up commonframe-gate with SIG$sig during a create-fleet call refused for capacity"
done

# A signal during create-launch-template: the held call makes the template, the launcher
# exits after it with no fleet request, and the template is deleted on the way out.
for sig in TERM INT HUP; do
  if [ "$sig" = INT ]; then signal_group=yes; fi
  hold_step=create-launch-template
  hold_signal=$sig
  run up commonframe-gate
  hold_step=
  hold_signal=
  signal_group=
  expect_nonzero "up commonframe-gate with SIG$sig during create-launch-template"
  expect_no_log '^aws ec2 create-fleet ' "up commonframe-gate with SIG$sig during create-launch-template makes no fleet request"
  expect_region "up commonframe-gate with SIG$sig during create-launch-template deletes the template" us-west-2 \
    "delete-launch-template --launch-template-name $(lt_field 1 2)"
  expect_no_fixed "terminate-instances" "up commonframe-gate with SIG$sig during create-launch-template terminates nothing"
done

# A signal during an on-demand run-instances call that returns a box: the launcher
# exits nonzero after that one call, before the running wait, and on_exit terminates
# the box by its id once.
for sig in TERM INT HUP; do
  if [ "$sig" = INT ]; then signal_group=yes; fi
  hold_step=run-instances
  hold_signal=$sig
  run up --type m8a.large --disk 20
  hold_step=
  hold_signal=
  signal_group=
  expect_nonzero "on-demand up with SIG$sig during a run-instances call that returns a box"
  expect_terminated "on-demand up with SIG$sig during a run-instances call that returns a box"
  expect_run_count "on-demand up with SIG$sig during a run-instances call that returns a box" 1
  expect_no_fixed "wait instance-running" "on-demand up with SIG$sig during a run-instances call that returns a box"
done

# The held run-instances call is refused for capacity: it launched nothing, so the
# launcher exits after that one call and terminates nothing.
for sig in TERM INT HUP; do
  if [ "$sig" = INT ]; then signal_group=yes; fi
  : >"$STUB_FIXTURES/no-capacity-us-west-2a"
  hold_step=run-instances
  hold_signal=$sig
  run up --type m8a.large --disk 20
  hold_step=
  hold_signal=
  signal_group=
  clear_faults
  expect_nonzero "on-demand up with SIG$sig during a run-instances call refused for capacity"
  expect_run_count "on-demand up with SIG$sig during a run-instances call refused for capacity" 1
  expect_no_fixed "terminate-instances" "on-demand up with SIG$sig during a run-instances call refused for capacity"
done

# A signal during the terminate of a box whose running wait failed. The terminate is
# held, and TERM goes to the launcher and its process group, so the held terminate
# does not finish. The box is still ended: a terminate completes after the hold, and
# the launch exits nonzero.
echo 1 >"$STUB_FIXTURES/running-fail-left"
hold_step=terminate-instances
hold_signal=TERM
signal_group=yes
run up commonframe-gate
hold_step=
hold_signal=
signal_group=
clear_faults
expect_nonzero "up commonframe-gate with SIG TERM during the terminate of a box whose running wait failed"
done_count=$(grep -c -x 'i-0launched00000001' "$STUB_FIXTURES/terminated" 2>/dev/null) || done_count=0
[ "$done_count" -ge 1 ] || fail "up commonframe-gate with SIG TERM during the terminate of a box whose running wait failed: no terminate of i-0launched00000001 completed"
rm -f "$STUB_FIXTURES/terminated"

# A TERM at the first command after the launcher records the box's id still ends
# the box in its own region, and deletes its template. BASH_ENV gives the launcher a
# DEBUG trap that sends the signal the moment launched is set, before anything else
# the launcher does.
cat >"$work/term-after-id.bash" <<'BASHENV'
set -T
trap 'if [ -n "${launched:-}" ] && [ -z "${term_after_id_sent:-}" ]; then term_after_id_sent=1; kill -s TERM "$$"; fi' DEBUG
BASHENV
export BASH_ENV="$work/term-after-id.bash"
run up commonframe-gate
unset BASH_ENV
expect_nonzero "up commonframe-gate with SIG TERM right after the box id is recorded"
expect_terminated "up commonframe-gate with SIG TERM right after the box id is recorded"
grep -q -F -x 'us-west-2 ec2 terminate-instances --instance-ids i-0launched00000001' "$STUB_REGION_LOG" ||
  fail "up commonframe-gate with SIG TERM right after the box id is recorded: no terminate of i-0launched00000001 in us-west-2"

# Two concurrent launches on one host after a base change build the image once.
# The second waits on the region's base image lock, says so on stderr only, and
# launches from the image the first one registered. The first launch's upload is held
# until the second says it is waiting; the second's stderr passes through a reader
# that signals that line.
use_images images-stale images-registered
: >"$STUB_LOG"
: >"$STUB_FIXTURES/lt-data.log"
rm -f "$STUB_FIXTURES/registered" "$STUB_FIXTURES/reached" "$STUB_FIXTURES/release" "$work/err-b" "$work/err-b.fifo" "$work/waiting"
rm -rf -- "$STUB_FIXTURES/templates"
mkfifo "$STUB_FIXTURES/reached" "$STUB_FIXTURES/release" "$work/err-b.fifo" "$work/waiting" || exit 1
exec {reached_fd}<>"$STUB_FIXTURES/reached" {release_fd}<>"$STUB_FIXTURES/release" {waiting_fd}<>"$work/waiting"
: >"$STUB_FIXTURES/hold-coldsnap"
"$EC2" up commonframe-gate >"$work/out-a" 2>"$work/err-a" {reached_fd}>&- {release_fd}>&- {waiting_fd}>&- &
pid_a=$!
# The timeouts here are hang guards: a passing run never reaches them.
read -r -t 60 -u "$reached_fd" _ || fail "concurrent up commonframe-gate: the first launch never started its upload"
while IFS= read -r line; do
  printf '%s\n' "$line" >>"$work/err-b"
  case $line in *'waiting for the base image in us-west-2'*) echo >&"$waiting_fd" ;; esac
done <"$work/err-b.fifo" {reached_fd}>&- {release_fd}>&- &
reader=$!
"$EC2" up commonframe-gate >"$work/out-b" 2>"$work/err-b.fifo" {reached_fd}>&- {release_fd}>&- {waiting_fd}>&- &
pid_b=$!
waited=no
if read -r -t 60 -u "$waiting_fd" _; then waited=yes; fi
printf '\n' >&"$release_fd"
wait "$pid_a"
status_a=$?
wait "$pid_b"
status_b=$?
wait "$reader"
exec {reached_fd}>&- {release_fd}>&- {waiting_fd}>&-
rm -f "$STUB_FIXTURES/hold-coldsnap" "$STUB_FIXTURES/reached" "$STUB_FIXTURES/release" "$work/err-b.fifo" "$work/waiting"
[ "$waited" = yes ] || fail "concurrent up commonframe-gate: the second launch printed no wait line for the base image in us-west-2 on stderr: $(cat "$work/err-b")"
[ "$status_a" -eq 0 ] || fail "concurrent up commonframe-gate, first launch: exit $status_a: $(cat "$work/err-a")"
[ "$status_b" -eq 0 ] || fail "concurrent up commonframe-gate, second launch: exit $status_b: $(cat "$work/err-b")"
grep -q -F 'waiting for the base image' "$work/out-b" && fail "concurrent up commonframe-gate: the wait line went to stdout"
builds=$(grep -c '^aws ec2 register-image ' "$STUB_LOG")
uploads=$(grep -c '^coldsnap ' "$STUB_LOG")
[ "$builds" -eq 1 ] || fail "concurrent up commonframe-gate registered $builds base AMIs, want 1"
[ "$uploads" -eq 1 ] || fail "concurrent up commonframe-gate uploaded $uploads images, want 1"
reused=$(grep -c '"ImageId":"ami-registered0000004"' "$STUB_FIXTURES/lt-data.log")
[ "$reused" -eq 2 ] || fail "concurrent up commonframe-gate launched from the registered AMI $reused times, want 2"
[ -z "$(ls -A "$STUB_FIXTURES/templates" 2>/dev/null)" ] || fail "concurrent up commonframe-gate left a launch template"

# expect_cap_refusal <desc>: the last up stopped at the vCPU cap for the 120-vCPU
# fleet, naming the fleet, the box and the cap, before any Tailscale or image call.
expect_cap_refusal() {
  expect_err 'fleet at 120 vCPU; a c8a\.4xlarge box \(16 vCPU\) would pass the warden.s 128 vCPU cap' "$1 names the fleet total, the box and the cap"
  expect_no_log '^curl ' "$1 calls no Tailscale API"
  expect_no_log '^coldsnap ' "$1 uploads no image"
  expect_no_fixed 'ec2-base-image' "$1 builds no base image"
  expect_no_fixed 'describe-images' "$1 looks up no AMI"
}

# Up past the warden's 128 vCPU cap: the fleet holds 64 + 32 + 16 in Oregon and 8 in
# Ireland (120); a commonframe-gate box (c8a.4xlarge, 16) would make 136. The refusal
# comes before any launch work, for a class and for an ad-hoc box alike.
cp "$STUB_FIXTURES/instances.json" "$work/oregon-instances.json"
cp "$STUB_FIXTURES/eu-west-1/instances.json" "$work/ireland-instances-cap.json"
t_cap=$(date -u -d '30 minutes ago' +%Y-%m-%dT%H:%M:%SZ)
cat >"$STUB_FIXTURES/instances.json" <<FIXTURE
{"Reservations":[{"Instances":[
  {"InstanceId":"i-0cap0000000000001","InstanceType":"c8a.16xlarge","State":{"Name":"running"},"LaunchTime":"$t_cap","CpuOptions":{"CoreCount":32,"ThreadsPerCore":2},"Placement":{"AvailabilityZone":"us-west-2a"},"Tags":[{"Key":"Name","Value":"cap-a"},{"Key":"fleet","Value":"ec2"}]},
  {"InstanceId":"i-0cap0000000000002","InstanceType":"m8a.8xlarge","State":{"Name":"running"},"LaunchTime":"$t_cap","CpuOptions":{"CoreCount":16,"ThreadsPerCore":2},"Placement":{"AvailabilityZone":"us-west-2b"},"Tags":[{"Key":"Name","Value":"cap-b"},{"Key":"fleet","Value":"ec2"}]},
  {"InstanceId":"i-0cap0000000000003","InstanceType":"c8a.4xlarge","State":{"Name":"pending"},"LaunchTime":"$t_cap","CpuOptions":{"CoreCount":8,"ThreadsPerCore":2},"Placement":{"AvailabilityZone":"us-west-2c"},"Tags":[{"Key":"Name","Value":"cap-c"},{"Key":"fleet","Value":"ec2"}]}
]}]}
FIXTURE
cat >"$STUB_FIXTURES/eu-west-1/instances.json" <<FIXTURE
{"Reservations":[{"Instances":[
  {"InstanceId":"i-0cap0000000000004","InstanceType":"m8a.2xlarge","State":{"Name":"running"},"LaunchTime":"$t_cap","CpuOptions":{"CoreCount":4,"ThreadsPerCore":2},"Placement":{"AvailabilityZone":"eu-west-1a"},"Tags":[{"Key":"Name","Value":"cap-d"},{"Key":"fleet","Value":"ec2"}]}
]}]}
FIXTURE
use_images images-full images-registered-only
run up commonframe-gate
expect_nonzero "up past the 128 vCPU cap"
expect_no_launch "up past the 128 vCPU cap"
expect_err '128' "up past the 128 vCPU cap names the cap"
expect_cap_refusal "up past the 128 vCPU cap"
run up --type c8a.4xlarge --disk 20
expect_nonzero "up --type past the 128 vCPU cap"
expect_no_launch "up --type past the 128 vCPU cap"
expect_cap_refusal "up --type past the 128 vCPU cap"
cp "$work/oregon-instances.json" "$STUB_FIXTURES/instances.json"
cp "$work/ireland-instances-cap.json" "$STUB_FIXTURES/eu-west-1/instances.json"

# Every live state counts: running 64 and pending 32 and shutting-down 8 in Oregon,
# stopping 2 and stopped 8 in Ireland, 114 in all. A commonframe-gate box (16) makes
# 130. Each state holds at least 2 vCPU, so dropping any one of them lets the launch pass.
cat >"$STUB_FIXTURES/instances.json" <<FIXTURE
{"Reservations":[{"Instances":[
  {"InstanceId":"i-0state0000000001","InstanceType":"c8a.16xlarge","State":{"Name":"running"},"LaunchTime":"$t_cap","CpuOptions":{"CoreCount":32,"ThreadsPerCore":2},"Placement":{"AvailabilityZone":"us-west-2a"},"Tags":[{"Key":"Name","Value":"live-a"},{"Key":"fleet","Value":"ec2"}]},
  {"InstanceId":"i-0state0000000002","InstanceType":"m8a.8xlarge","State":{"Name":"pending"},"LaunchTime":"$t_cap","CpuOptions":{"CoreCount":16,"ThreadsPerCore":2},"Placement":{"AvailabilityZone":"us-west-2b"},"Tags":[{"Key":"Name","Value":"live-b"},{"Key":"fleet","Value":"ec2"}]},
  {"InstanceId":"i-0state0000000003","InstanceType":"c8a.2xlarge","State":{"Name":"shutting-down"},"LaunchTime":"$t_cap","CpuOptions":{"CoreCount":4,"ThreadsPerCore":2},"Placement":{"AvailabilityZone":"us-west-2c"},"Tags":[{"Key":"Name","Value":"live-c"},{"Key":"fleet","Value":"ec2"}]}
]}]}
FIXTURE
cat >"$STUB_FIXTURES/eu-west-1/instances.json" <<FIXTURE
{"Reservations":[{"Instances":[
  {"InstanceId":"i-0state0000000004","InstanceType":"c8a.large","State":{"Name":"stopping"},"LaunchTime":"$t_cap","CpuOptions":{"CoreCount":1,"ThreadsPerCore":2},"Placement":{"AvailabilityZone":"eu-west-1a"},"Tags":[{"Key":"Name","Value":"live-d"},{"Key":"fleet","Value":"ec2"}]},
  {"InstanceId":"i-0state0000000005","InstanceType":"c8a.2xlarge","State":{"Name":"stopped"},"LaunchTime":"$t_cap","CpuOptions":{"CoreCount":4,"ThreadsPerCore":2},"Placement":{"AvailabilityZone":"eu-west-1b"},"Tags":[{"Key":"Name","Value":"live-e"},{"Key":"fleet","Value":"ec2"}]}
]}]}
FIXTURE
run up commonframe-gate
expect_nonzero "up with the fleet in every live state at 114 vCPU"
expect_no_launch "up with the fleet in every live state at 114 vCPU"
expect_err 'fleet at 114 vCPU; a c8a\.4xlarge box \(16 vCPU\) would pass the warden.s 128 vCPU cap' "up with the fleet in every live state at 114 vCPU names the fleet total"
cp "$work/oregon-instances.json" "$STUB_FIXTURES/instances.json"
cp "$work/ireland-instances-cap.json" "$STUB_FIXTURES/eu-west-1/instances.json"

# Up at exactly 128 vCPU: running and pending boxes of 104 vCPU and a stopped 8-vCPU
# box make 112 counted; a terminated 64-vCPU box and an untagged running 64-vCPU box do
# not count. A commonframe-gate box (16) makes exactly 128, and it launches.
cat >"$STUB_FIXTURES/instances.json" <<FIXTURE
{"Reservations":[{"Instances":[
  {"InstanceId":"i-0exact000000000001","InstanceType":"c8a.16xlarge","State":{"Name":"running"},"LaunchTime":"$t_cap","CpuOptions":{"CoreCount":32,"ThreadsPerCore":2},"Placement":{"AvailabilityZone":"us-west-2a"},"Tags":[{"Key":"Name","Value":"exact-a"},{"Key":"fleet","Value":"ec2"}]},
  {"InstanceId":"i-0exact000000000002","InstanceType":"m8a.8xlarge","State":{"Name":"pending"},"LaunchTime":"$t_cap","CpuOptions":{"CoreCount":16,"ThreadsPerCore":2},"Placement":{"AvailabilityZone":"us-west-2b"},"Tags":[{"Key":"Name","Value":"exact-b"},{"Key":"fleet","Value":"ec2"}]},
  {"InstanceId":"i-0exact000000000003","InstanceType":"c8a.2xlarge","State":{"Name":"running"},"LaunchTime":"$t_cap","CpuOptions":{"CoreCount":4,"ThreadsPerCore":2},"Placement":{"AvailabilityZone":"us-west-2c"},"Tags":[{"Key":"Name","Value":"exact-c"},{"Key":"fleet","Value":"ec2"}]},
  {"InstanceId":"i-0exact000000000004","InstanceType":"c8a.2xlarge","State":{"Name":"stopped"},"LaunchTime":"$t_cap","CpuOptions":{"CoreCount":4,"ThreadsPerCore":2},"Placement":{"AvailabilityZone":"us-west-2a"},"Tags":[{"Key":"Name","Value":"exact-d"},{"Key":"fleet","Value":"ec2"}]},
  {"InstanceId":"i-0exact000000000005","InstanceType":"c8a.16xlarge","State":{"Name":"terminated"},"LaunchTime":"$t_cap","CpuOptions":{"CoreCount":32,"ThreadsPerCore":2},"Placement":{"AvailabilityZone":"us-west-2a"},"Tags":[{"Key":"Name","Value":"exact-e"},{"Key":"fleet","Value":"ec2"}]},
  {"InstanceId":"i-0exact000000000006","InstanceType":"c8a.16xlarge","State":{"Name":"running"},"LaunchTime":"$t_cap","CpuOptions":{"CoreCount":32,"ThreadsPerCore":2},"Placement":{"AvailabilityZone":"us-west-2b"},"Tags":[{"Key":"Name","Value":"exact-f"}]}
]}]}
FIXTURE
echo '{"Reservations":[]}' >"$STUB_FIXTURES/eu-west-1/instances.json"
use_images images-full images-registered-only
run up commonframe-gate
expect_status 0 "up at exactly 128 vCPU"
expect_fleet_count "up at exactly 128 vCPU" 1
tail -n 1 "$OUT" | grep -E -q '^commonframe-gate-[a-z0-9]{3} ready$' || fail "up at exactly 128 vCPU: the ready line is not the last stdout line"
cp "$work/oregon-instances.json" "$STUB_FIXTURES/instances.json"
cp "$work/ireland-instances-cap.json" "$STUB_FIXTURES/eu-west-1/instances.json"

# Up when the fleet's instances or the type's vCPU count cannot be read: the launch
# stops before any Tailscale call, image or launch call.
inject us-west-2-ec2-describe-instances
run up commonframe-gate
expect_nonzero "up with us-west-2 describe-instances failing"
expect_err "cannot describe the fleet's instances in us-west-2" "up with us-west-2 describe-instances failing names the call and region"
expect_no_launch "up with us-west-2 describe-instances failing"
expect_no_log '^curl ' "up with us-west-2 describe-instances failing calls no Tailscale API"
clear_faults

inject eu-west-1-ec2-describe-instances
run up commonframe-gate
expect_nonzero "up with eu-west-1 describe-instances failing"
expect_err "cannot describe the fleet's instances in eu-west-1" "up with eu-west-1 describe-instances failing names the call and region"
expect_no_launch "up with eu-west-1 describe-instances failing"
clear_faults

inject us-west-2-ec2-describe-instance-types
run up commonframe-gate
expect_nonzero "up with describe-instance-types failing"
expect_err 'cannot describe c8a\.4xlarge in us-west-2' "up with describe-instance-types failing names the call and region"
expect_no_launch "up with describe-instance-types failing"
expect_no_log '^curl ' "up with describe-instance-types failing calls no Tailscale API"
clear_faults

# A launch with spot fallback types is checked against its largest type. At 100 vCPU,
# a commonframe-gate box (c8a.4xlarge, 16) passes the cap, and mixed-gate, whose
# fallback c8a.8xlarge holds 32, is refused naming that type. mixed-gate --type
# c8a.4xlarge drops the fallback and passes.
cat >"$STUB_FIXTURES/instances.json" <<FIXTURE
{"Reservations":[{"Instances":[
  {"InstanceId":"i-0mixed000000000001","InstanceType":"c8a.16xlarge","State":{"Name":"running"},"LaunchTime":"$t_cap","CpuOptions":{"CoreCount":32,"ThreadsPerCore":2},"Placement":{"AvailabilityZone":"us-west-2a"},"Tags":[{"Key":"Name","Value":"mixed-a"},{"Key":"fleet","Value":"ec2"}]},
  {"InstanceId":"i-0mixed000000000002","InstanceType":"m8a.8xlarge","State":{"Name":"running"},"LaunchTime":"$t_cap","CpuOptions":{"CoreCount":16,"ThreadsPerCore":2},"Placement":{"AvailabilityZone":"us-west-2b"},"Tags":[{"Key":"Name","Value":"mixed-b"},{"Key":"fleet","Value":"ec2"}]},
  {"InstanceId":"i-0mixed000000000003","InstanceType":"c8a.xlarge","State":{"Name":"pending"},"LaunchTime":"$t_cap","CpuOptions":{"CoreCount":2,"ThreadsPerCore":2},"Placement":{"AvailabilityZone":"us-west-2c"},"Tags":[{"Key":"Name","Value":"mixed-c"},{"Key":"fleet","Value":"ec2"}]}
]}]}
FIXTURE
echo '{"Reservations":[]}' >"$STUB_FIXTURES/eu-west-1/instances.json"
run up mixed-gate
expect_nonzero "up mixed-gate at 100 vCPU"
expect_err 'fleet at 100 vCPU; a c8a\.8xlarge box \(32 vCPU\) would pass the warden.s 128 vCPU cap' "up mixed-gate at 100 vCPU names its largest type"
expect_no_launch "up mixed-gate at 100 vCPU"
expect_no_log '^curl ' "up mixed-gate at 100 vCPU calls no Tailscale API"
run up commonframe-gate
expect_status 0 "up commonframe-gate at 100 vCPU"
expect_fleet_count "up commonframe-gate at 100 vCPU" 1
run up mixed-gate --type c8a.4xlarge
expect_status 0 "up mixed-gate --type c8a.4xlarge at 100 vCPU"
expect_no_log 'c8a\.8xlarge' "up mixed-gate --type c8a.4xlarge looks up no fallback"
cp "$work/oregon-instances.json" "$STUB_FIXTURES/instances.json"
cp "$work/ireland-instances-cap.json" "$STUB_FIXTURES/eu-west-1/instances.json"

if [ "$failures" -ne 0 ]; then
  echo "ec2 stubbed test: $failures check(s) failed" >&2
  exit 1
fi
echo "ec2 stubbed test: all checks passed"
