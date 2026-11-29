# The orrery gateway on loopback, exposed on the tailnet through `tailscale
# serve` at the controller's tailnet name, port 4111. Every agent's Claude Code
# sends its traffic there, so the controller injects the credentials and keeps
# the usage ledger. The gateway still checks each caller's X-Patchbay-Key.
{
  config,
  pkgs,
  ...
}: let
  gateway = config.home-manager.users.joshsymonds.services.orreryGateway;
in {
  # shimmer-tailnet-serve runs `tailscale serve reset`, which wipes every serve
  # mapping on this node. So this unit orders after it and is partOf it, and
  # re-adds its mapping whenever that unit re-runs, as orrery-tailnet-serve
  # does. The gateway is a user unit, so this system unit waits for its
  # loopback port instead of ordering on it.
  systemd.services.orrery-gateway-tailnet-serve = {
    description = "Tailscale serve front for the orrery gateway";
    after = [
      "tailscaled.service"
      "shimmer-tailnet-serve.service"
    ];
    requires = ["tailscaled.service"];
    wants = ["shimmer-tailnet-serve.service"];
    partOf = ["shimmer-tailnet-serve.service"];
    wantedBy = ["multi-user.target"];

    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };

    script = ''
      for i in $(seq 1 30); do
        if ${pkgs.iproute2}/bin/ss -ltn 2>/dev/null | grep -q '127.0.0.1:${toString gateway.port}'; then
          break
        fi
        sleep 1
      done
      for i in $(seq 1 10); do
        if ${pkgs.tailscale}/bin/tailscale serve --bg --https=${toString gateway.tailnetPort} ${toString gateway.port}; then
          exit 0
        fi
        sleep 2
      done
      echo "orrery-gateway-tailnet-serve: tailscale serve kept failing" >&2
      exit 1
    '';
  };
}
