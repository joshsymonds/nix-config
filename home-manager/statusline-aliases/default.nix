{...}: {
  xdg.configFile."statusline-aliases/aliases.toml".text = ''
    # Shared alias + env-classification table for the statusline.
    # Read by both `steward resolve` (used by starship custom modules)
    # and by the Steward statusline directly.

    # --- Hosts ---------------------------------------------------------
    [hosts.ultraviolet]
    label = "uv"

    [hosts.bluedesert]
    label = "bd"

    [hosts.echelon]
    label = "ec"

    [hosts.ninuan]
    label = "nn"

    [hosts.vermissian]
    label = "vm"

    # --- k8s contexts --------------------------------------------------
    # [k8s."some-context"]
    # label = "prod"
    # env = "prod"

    # --- AWS profiles --------------------------------------------------
    # [aws."acme-prod-administrator"]
    # label = "acme prod"
    # env = "prod"

    # --- gcloud projects -----------------------------------------------
    # [gcloud."some-project"]
    # label = "proj"

    # --- env classifier fallback (substring match, case-insensitive) ---
    [env_patterns]
    prod = ["prod", "production"]
    staging = ["stag", "staging"]
    dev = ["dev", "sandbox", "sbx", "test"]
  '';
}
