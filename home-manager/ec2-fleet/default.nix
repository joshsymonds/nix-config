{
  config,
  pkgs,
  ...
}: let
  secretEnv = {
    EC2_FLEET_AWS_ENV_FILE = config.age.secrets."ec2-fleet-aws".path;
    EC2_FLEET_TS_ENV_FILE = config.age.secrets."tailscale-fleet-oauth".path;
    EC2_FLEET_TOFU_PASSPHRASE_FILE = config.age.secrets."ec2-fleet-tofu-passphrase".path;
  };

  # The launch, retire and list commands of a launched class in orrery's
  # classes.toml. orrery's node runs them with its own environment, not a login
  # shell's, so this sets the secret paths ec2 reads. The paths name
  # ${XDG_RUNTIME_DIR}, which the user manager sets for the node.
  #   launch <class>: `ec2 up <class> --spot-only` (never on-demand); its output
  #     goes to stderr and the new box's name is the last line of stdout.
  #   Protected calls append a single-use operation ID to launch, or an
  #   operation ID, expected region and instance ID to retire. The controller
  #   can recover the provider tokens via operation even after a disconnect.
  #   Older clients still use retire <name> and launch <class> while draining.
  #   list <class>: the names of the class's pending and running boxes, one a
  #     line. It fails when `ec2 ls` fails, so a failed list is never empty.
  orreryFleetClass = pkgs.writeShellApplication {
    name = "orrery-fleet-class";
    runtimeInputs = [pkgs.ec2 pkgs.gawk pkgs.gnused pkgs.coreutils];
    text = ''
      export EC2_FLEET_AWS_ENV_FILE="${secretEnv.EC2_FLEET_AWS_ENV_FILE}"
      export EC2_FLEET_TS_ENV_FILE="${secretEnv.EC2_FLEET_TS_ENV_FILE}"
      export EC2_FLEET_TOFU_PASSPHRASE_FILE="${secretEnv.EC2_FLEET_TOFU_PASSPHRASE_FILE}"

      usage() {
        echo "usage: orrery-fleet-class launch <class> [op] | retire <name> [op region instance] | operation <op> | list <class>" >&2
        exit 2
      }

      [ $# -ge 2 ] || usage
      case "$1" in
        launch)
          args=()
          case $# in
            2) ;;
            3) args=(--operation "$3") ;;
            *) usage ;;
          esac
          out=$(mktemp)
          trap 'rm -f -- "$out"' EXIT
          ec2 up "$2" --spot-only "''${args[@]}" 2>&1 | tee "$out" >&2
          name=$(sed -n "s/^\($2-[a-z0-9]*\) ready$/\1/p" "$out" | tail -n 1)
          if [ -z "$name" ]; then
            echo "orrery-fleet-class: ec2 up printed no ready line for class $2" >&2
            exit 1
          fi
          printf '%s\n' "$name"
          ;;
        retire)
          case $# in
            2) ec2 down "$2" ;;
            5) ec2 down "$2" --operation "$3" "$4" "$5" ;;
            *) usage ;;
          esac
          ;;
        operation)
          [ $# -eq 2 ] || usage
          ec2 operation "$2"
          ;;
        list)
          [ $# -eq 2 ] || usage
          listing=$(ec2 ls)
          awk -v class="$2" 'NR > 1 && $2 == class { print $1 }' <<<"$listing"
          ;;
        *)
          usage
          ;;
      esac
    '';
  };
in {
  # The ec2 fleet launcher and the agenix user secrets it reads. Imported only
  # by hosts that launch fleet boxes. The fleet boxes themselves (base config in
  # hosts/ec2/base.nix) carry no agenix secrets; only boxes of a class with
  # `cache = true` carry the ec2-fleet-cache IAM role.
  age.secrets = {
    "ec2-fleet-aws".file = ../../secrets/user/ec2-fleet-aws.age;
    "tailscale-fleet-oauth".file = ../../secrets/user/tailscale-fleet-oauth.age;
    "ec2-fleet-tofu-passphrase".file = ../../secrets/user/ec2-fleet-tofu-passphrase.age;
  };

  home = {
    packages = [pkgs.ec2 orreryFleetClass];

    sessionVariables = secretEnv;
  };
}
