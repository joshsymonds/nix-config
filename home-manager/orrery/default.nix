{
  config,
  hostname,
  lib,
  pkgs,
  ...
}: let
  fleet = config.services.orreryFleet;
  isController = hostname == fleet.controller;
  sessions = config.services.orreryd.sessions;
  pushHost = config.services.orreryd.pushHost;
  pushArgs = lib.optionalString (pushHost != null) " --push-host ${pushHost}";
  metricsListen = config.services.orreryd.metricsListen;
  metricsArgs = lib.optionalString (metricsListen != null) " --metrics-listen ${metricsListen}";
  # The gateway orreryd sends Claude traffic through, on the same host as
  # claude-code's claudeBaseUrl. `or false` keeps hosts without gateway.nix
  # evaluating as they do today.
  gatewayArgs = lib.optionalString (config.services.orreryGateway.serveClaude or false) " --gateway http://127.0.0.1:${toString config.services.orreryGateway.port}";

  # The controller's relay admits the hosts.toml agents. It binds the
  # controller's tailnet address, so only the controller passes these flags.
  relayArgs = lib.optionalString isController " --relay-listen ${fleet.addresses.${fleet.controller}}:${toString fleet.relayPort} --fleet-secret ${fleet.secretFile}";

  orreryd-start = pkgs.writeShellScript "orreryd-start" ''
    set -eu
    exec ${config.programs.orrery.package}/bin/orreryd${lib.optionalString sessions " --sessions --holder-scope /run/current-system/sw/bin/systemd-run"}${pushArgs}${metricsArgs}${gatewayArgs}${relayArgs}
  '';

  # The controller's hosts.toml: the agents it dials, in fleet order. Only the
  # controller reads it, so only the controller gets the file.
  hostsToml =
    ''
      name = "${fleet.controller}"
      default = "${fleet.defaultHost}"
    ''
    + lib.concatMapStrings (agent: ''

      [[hosts]]
      name = "${agent}"
      address = "${fleet.addresses.${agent}}:${toString fleet.agentPort}"
    '')
    fleet.agents;

  # The controller's classes.toml: the machines a project runner may send a
  # run to. orrery-gate is the one EC2 gate box (most = 1, the cost setting;
  # spot only), launched, listed and retired from vermissian through
  # orrery-fleet-class (home-manager/ec2-fleet). home is gnomon, which takes
  # runs from vermissian only into the CPUs and memory its node reports free;
  # drop it here to keep orrery's runs off gnomon. ultraviolet is in no
  # class's reach: it is the controller.
  classesToml = ''
    [[classes]]
    name = "orrery-gate"
    address = "orrery@{name}"
    reach = ["vermissian", "gnomon"]
    launcher = "vermissian"
    launch = ["orrery-fleet-class", "launch", "orrery-gate"]
    retire = ["orrery-fleet-class", "retire"]
    list = ["orrery-fleet-class", "list", "orrery-gate"]
    limit = 1800
    most = 1

    [[classes]]
    name = "home"
    address = "{name}"
    hosts = ["gnomon"]
    reach = ["vermissian"]
  '';

  # The gate pool never bounds gate runs: hardware does. Remote gates queue on
  # the orrery-gate box for its own slots (nproc/20 full checks, nproc/8 light).
  # 64 members sits above what runs here at once.
  # Their member commands are `true`, so wake, status and admit do nothing.
  trueBin = "${pkgs.coreutils}/bin/true";
  gateMembers = 64;
  poolsFile = ''
    [pools.gate]
    host = "${hostname}"
    cap = ${toString gateMembers}
    members = [${lib.concatMapStringsSep ", " (i: "\"gate-${toString i}\"") (lib.range 1 gateMembers)}]
    wake = ["${trueBin}"]
    wake_limit = 5
    status = ["${trueBin}"]
    status_limit = 5
    admit = ["${trueBin}"]
    admit_limit = 5
  '';

  toolPath = lib.makeBinPath [pkgs.tmux pkgs.claudeCodeCli];
  # Session steps run the user's and the system's tools, not just tmux and claude.
  # /run/wrappers/bin comes before the system profile so `sudo` resolves to the
  # setuid wrapper, as in a login shell: a release step that runs `update` under
  # orreryd's PATH otherwise finds the store's non-setuid sudo and fails.
  sessionPath = lib.concatStringsSep ":" [
    toolPath
    "/etc/profiles/per-user/${config.home.username}/bin"
    "/run/wrappers/bin"
    "/run/current-system/sw/bin"
  ];
  path =
    if sessions
    then sessionPath
    else toolPath;

  # Every host that runs work runs `orrery node`, which binds the daemon socket
  # and notices.sock. An agent runs it in place of orreryd; the controller runs
  # both, its node in the controller form against orreryd's sessions.sock.
  node = config.services.orreryNode.enable;

  # orreryd's sessions.sock, beside the daemon socket under XDG_RUNTIME_DIR.
  # systemd expands %t to the user's runtime directory in ExecStart.
  sessionSocket = "%t/orrery/sessions.sock";

  # orrery node runs --host-status-cmd with no arguments and no shell, so it
  # gets a store path to a wrapper that execs the tmux status widget as JSON.
  hostStatusCmd = pkgs.writeShellScript "orrery-host-status" ''
    exec ${config.programs.tmux-status.package}/bin/tmux-status --json
  '';
in {
  imports = [./fleet.nix];

  options.services.orreryFleet.hostStatusCmd = lib.mkOption {
    type = lib.types.str;
    readOnly = true;
    default = "${hostStatusCmd}";
    description = "Store path of this host's status command (`tmux-status --json`), passed as --host-status-cmd to orrery node.";
  };

  options.services.orreryd.sessions = lib.mkEnableOption "orreryd's headless engine session service";

  # Passed to orreryd as --push-host. Null leaves orreryd's default, ntfy.sh.
  options.services.orreryd.pushHost = lib.mkOption {
    type = lib.types.nullOr lib.types.str;
    default = null;
    description = "Push host orreryd accepts, passed as --push-host. Null keeps orreryd's default, ntfy.sh.";
  };

  # Passed to orreryd as --metrics-listen, a loopback IP literal with a port.
  # Null leaves orreryd's default, which serves no metrics.
  options.services.orreryd.metricsListen = lib.mkOption {
    type = lib.types.nullOr lib.types.str;
    default = null;
    description = "Loopback address orreryd serves /metrics on, passed as --metrics-listen. Null keeps orreryd's default, which serves no metrics.";
  };

  config.xdg.configFile."orrery/pools.toml".text = poolsFile;
  config.xdg.configFile."orrery/hosts.toml" = lib.mkIf isController {text = hostsToml;};
  config.xdg.configFile."orrery/classes.toml" = lib.mkIf isController {text = classesToml;};

  # The machine's Gradle settings for orreryd's runs. orreryd merges them into its Gradle home
  # and writes org.gradle.daemon=false last; the engine names no project's tuning itself.
  config.xdg.configFile."orrery/gradle/gradle.properties".text = ''
    kotlin.compiler.execution.strategy=in-process
    org.gradle.workers.max=8
  '';
  config.xdg.configFile."orrery/gradle/init.d/orrery-build-lock.gradle".text = ''
    import java.nio.channels.FileChannel
    import java.nio.file.StandardOpenOption

    if (System.getProperty('orrery.buildLock') == null) {
        def file = new File(gradle.gradleUserHomeDir, 'orrery-build.lock')
        def channel = FileChannel.open(file.toPath(), StandardOpenOption.CREATE, StandardOpenOption.WRITE)
        if (channel.tryLock() == null) {
            logger.warn("orrery: waiting for another Gradle build on this host (''${file})")
            channel.lock()
        }
        Runtime.runtime.addShutdownHook(new Thread({ channel.close() }))
        System.setProperty('orrery.buildLock', 'held')
    }
  '';

  # The test-run sandbox's machine file: read-only caches so offline Go and nix builds work inside a
  # sandbox with no network, and a seed copied into its private cache.
  config.xdg.configFile."orrery/test-runs.toml".text = ''
    read_only = ["~/go/pkg/mod", "~/.cache/orrery/mod", "~/.cache/nix/tarball-cache-v2"]
    seed = ["~/.cache/nix/fetcher-cache-v4.sqlite"]
  '';

  # orrery's own home-manager module defines the orrery-node unit from these
  # fleet options. The controller's node takes the controller form, which dials
  # orreryd's sessions.sock with no relay and no secret; an agent's takes the
  # remote form, through the controller's relay.
  config.programs.orrery.node = lib.mkIf node (
    {
      enable = true;
      inherit (fleet) controller;
      host = hostname;
      roots = fleet.agentRoots;
      environment = ["PATH=${sessionPath}"];
      inherit (fleet) hostStatusCmd;
    }
    // (
      if isController
      then {inherit sessionSocket;}
      else {inherit (fleet) addresses relayPort agentPort secretFile;}
    )
  );

  config.systemd.user.services.orreryd = lib.mkIf (isController || !node) {
    Unit.Description = "orrery daemon";
    # The controller's relay binds a tailnet IP that tailscaled may not have
    # assigned when the user manager starts. Unlimited restarts at 5 s outlast
    # that wait.
    Unit.StartLimitIntervalSec = lib.mkIf isController 0;
    Service = {
      ExecStart = "${orreryd-start}";
      # orreryd sends READY=1 once sessions.sock listens (or once its store
      # opens without sessions). 900 s is a chosen ceiling, not a worst case:
      # 36 holders at 30 s each to re-adopt would take 1080 s. A timed-out
      # start is retried; holders keep running in their own scopes, so the
      # retry has fewer to re-adopt.
      Type = "notify";
      TimeoutStartSec = 900;
      Restart = "always";
      RestartSec = lib.mkIf isController 5;
      # Each session's holder, with its agents and gates, runs in its own
      # orrery-hold-<session>.scope under app.slice, so orreryd's unit holds
      # orreryd alone and needs no memory cap of its own. OOMPolicy=continue
      # keeps the unit running if the kernel kills a process in it (the
      # default, stop, would end the unit).
      OOMPolicy = "continue";
      Environment = [
        "TMUX_TMPDIR=%t"
        "PATH=${path}"
      ];
    };
    Install.WantedBy = ["default.target"];
  };
}
