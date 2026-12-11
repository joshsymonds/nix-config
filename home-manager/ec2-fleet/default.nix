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
  #   retire <name>: `ec2 down <name>`.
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
        echo "usage: orrery-fleet-class launch <class> | retire <name> | list <class>" >&2
        exit 2
      }

      [ $# -eq 2 ] || usage
      case "$1" in
        launch)
          out=$(mktemp)
          trap 'rm -f -- "$out"' EXIT
          ec2 up "$2" --spot-only 2>&1 | tee "$out" >&2
          name=$(sed -n "s/^\($2-[a-z0-9]*\) ready$/\1/p" "$out" | tail -n 1)
          if [ -z "$name" ]; then
            echo "orrery-fleet-class: ec2 up printed no ready line for class $2" >&2
            exit 1
          fi
          printf '%s\n' "$name"
          ;;
        retire)
          ec2 down "$2"
          ;;
        list)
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
