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
  # The controller probes the same gateway its sessions use.
  gatewayArgs = lib.optionalString config.services.orreryGateway.serveClaude " --gateway ${config.services.orreryGateway.baseUrl}";

  # The controller's relay admits the hosts.toml agents. It binds the
  # controller's tailnet address, so only the controller passes these flags.
  relayArgs = lib.optionalString isController " --relay-listen ${fleet.addresses.${fleet.controller}}:${toString fleet.relayPort} --fleet-secret ${fleet.secretFile}";

  orreryd-start = pkgs.writeShellScript "orreryd-start" ''
    set -eu
    exec ${config.programs.orrery.package}/bin/vadad${lib.optionalString sessions " --sessions --holder-scope /run/current-system/sw/bin/systemd-run"}${pushArgs}${metricsArgs}${gatewayArgs}${relayArgs}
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

  toolPath = lib.makeBinPath [pkgs.tmux pkgs.claudeCodeCli];
  # Session steps run the user's and the system's tools, not just tmux and claude.
  # /run/wrappers/bin comes before the system profile so `sudo` resolves to the
  # setuid wrapper, as in a login shell: a release step that runs `update` under
  # vadad's PATH otherwise finds the store's non-setuid sudo and fails.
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

  # Every host that runs work runs `vada node`, which binds the daemon socket
  # and notices.sock. An agent runs it in place of vadad. The controller runs
  # both, its node in the controller form against vadad's sessions.sock.
  node = config.services.orreryNode.enable;

  # vadad's sessions.sock, beside the daemon socket under XDG_RUNTIME_DIR.
  # systemd expands %t to the user's runtime directory in ExecStart.
  sessionSocket = "%t/orrery/sessions.sock";

  # `vada node` runs --host-status-cmd with no arguments and no shell, so it
  # gets a store path to a wrapper that execs the tmux status widget as JSON.
  hostStatusCmd = pkgs.writeShellScript "orrery-host-status" ''
    exec ${config.programs.tmux-status.package}/bin/tmux-status --json
  '';
in {
  imports = [./fleet.nix ./gateway.nix];

  options.services.orreryFleet.hostStatusCmd = lib.mkOption {
    type = lib.types.str;
    readOnly = true;
    default = "${hostStatusCmd}";
    description = "Store path of this host's status command (`tmux-status --json`), passed as --host-status-cmd to `vada node`.";
  };

  options.services.orreryd.sessions = lib.mkEnableOption "vadad's headless engine session service";

  # Passed to vadad as --push-host. Null leaves vadad's default, ntfy.sh.
  options.services.orreryd.pushHost = lib.mkOption {
    type = lib.types.nullOr lib.types.str;
    default = null;
    description = "Push host vadad accepts, passed as --push-host. Null keeps vadad's default, ntfy.sh.";
  };

  # Passed to vadad as --metrics-listen, a loopback IP literal with a port.
  # Null leaves vadad's default, which serves no metrics.
  options.services.orreryd.metricsListen = lib.mkOption {
    type = lib.types.nullOr lib.types.str;
    default = null;
    description = "Loopback address vadad serves /metrics on, passed as --metrics-listen. Null keeps vadad's default, which serves no metrics.";
  };

  config.xdg.configFile."orrery/hosts.toml" = lib.mkIf isController {text = hostsToml;};

  # The machine's Gradle settings for vadad's runs. vadad merges them into its Gradle home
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
            logger.warn("Vada: waiting for another Gradle build on this host (''${file})")
            channel.lock()
        }
        Runtime.runtime.addShutdownHook(new Thread({ channel.close() }))
        System.setProperty('orrery.buildLock', 'held')
    }
  '';

  # Vada's own home-manager module defines the orrery-node unit from these
  # fleet options. The controller's node takes the controller form, which dials
  # vadad's sessions.sock with no relay and no secret; an agent's takes the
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
    Unit.Description = "Vada daemon";
    # The controller's relay binds a tailnet IP that tailscaled may not have
    # assigned when the user manager starts. Unlimited restarts at 5 s outlast
    # that wait.
    Unit.StartLimitIntervalSec = lib.mkIf isController 0;
    Service = {
      ExecStart = "${orreryd-start}";
      # vadad sends READY=1 once sessions.sock listens (or once its store
      # opens without sessions). 900 s is a chosen ceiling, not a worst case:
      # 36 holders at 30 s each to re-adopt would take 1080 s. A timed-out
      # start is retried; holders keep running in their own scopes, so the
      # retry has fewer to re-adopt.
      Type = "notify";
      TimeoutStartSec = 900;
      Restart = "always";
      RestartSec = lib.mkIf isController 5;
      # Each session's holder, with its agents and gates, runs in its own
      # orrery-hold-<session>.scope under app.slice, so the orreryd unit holds
      # vadad alone and needs no memory cap of its own. OOMPolicy=continue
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
