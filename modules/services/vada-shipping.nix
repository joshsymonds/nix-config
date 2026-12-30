{
  # Root is reset at boot. Keep the operator-managed fleet helpers and private
  # source bindings on /persist, outside the Nix store.
  systemd.tmpfiles.rules = [
    "L /etc/vada-shipping - - - - /persist/etc/vada-shipping/standing"
  ];
}
