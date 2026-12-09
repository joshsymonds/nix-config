{
  config,
  hostname,
  lib,
  pkgs,
  ...
}: let
  cfg = config.programs.claudeCode;

  # Hosts that serve orrery's MCP tools: the orreryd --sessions host, and each
  # agent running `orrery node`.
  orreryMcp = (config.services.orreryd.sessions or false) || (config.services.orreryNode.enable or false);

  # nixd for Claude Code's LSP tool, packaged as a one-plugin directory
  # marketplace. Claude Code answers nixd's
  # workspace/configuration requests from the server's `settings`, so the
  # shared nixd settings go there.
  nixdLspPlugin = let
    plugin = {
      name = "nixd-lsp";
      description = "Nix language server (nixd) with this flake's nixpkgs and option sets";
      inherit (pkgs.nixd) version;
      author.name = "Josh Symonds";
    };
    pluginJson =
      plugin
      // {
        lspServers.nixd = {
          command = "${pkgs.nixd}/bin/nixd";
          extensionToLanguage.".nix" = "nix";
          settings.nixd = import ../nixd-settings.nix {
            inherit (config.home) homeDirectory;
            inherit hostname;
            inherit (pkgs.stdenv.hostPlatform) isDarwin;
          };
        };
      };
    marketplaceJson = {
      inherit (plugin) name description;
      owner = plugin.author;
      plugins = [(plugin // {source = "./";})];
    };
  in
    pkgs.runCommand "claude-plugin-nixd-lsp" {} ''
      mkdir -p $out/.claude-plugin
      cp ${pkgs.writeText "plugin.json" (builtins.toJSON pluginJson)} $out/.claude-plugin/plugin.json
      cp ${pkgs.writeText "marketplace.json" (builtins.toJSON marketplaceJson)} $out/.claude-plugin/marketplace.json
    '';

  # Plugins installed from directory marketplaces in the Nix store. Each
  # marketplace holds one plugin of the same name, so each installs as
  # <name>@<name>. settings.json's extraKnownMarketplaces and the runtime
  # plugin state written by activation.claudePluginInstall both come from
  # this list; enablement stays in settings.json's enabledPlugins.
  localMarketplaces = [
    {
      name = "nixd-lsp";
      src = nixdLspPlugin;
      rev = null;
    }
  ];

  # Whether this host runs the ChatGPT/Codex upstream, and therefore whether
  # patchbay publishes the chatgpt/* routes model-profile agents use.
  # `or false` keeps hosts that never import home-manager/patchbay — darwin
  # (ninuan), echelon — evaluating.
  codexUpstream = config.services.patchbay.codexUpstream.enable or false;

  # Generate settings.json with the local marketplaces' entries injected at
  # build time, pointing at their Nix store paths. Keeps a single source of
  # truth between settings.json's extraKnownMarketplaces and the runtime
  # known_marketplaces.json populated by activation.
  settingsJsonBase = builtins.fromJSON (builtins.readFile ./settings.json);

  settingsJsonWithMarketplaces =
    settingsJsonBase
    // {
      extraKnownMarketplaces =
        (settingsJsonBase.extraKnownMarketplaces or {})
        // lib.listToAttrs (map (m:
          lib.nameValuePair m.name {
            source = {
              source = "directory";
              path = toString m.src;
            };
          })
        localMarketplaces);
    };

  mkSettingsJson = name: overlay:
    pkgs.writeText "claude-settings-${name}.json" (builtins.toJSON (
      lib.recursiveUpdate settingsJsonWithMarketplaces overlay
    ));

  # The gateway Claude Code talks to: orrery's gateway when this host runs it
  # (serveClaude, the controller) or uses the controller's over the tailnet
  # (viaController, an agent), else the local patchbay. `or false` keeps
  # hosts that never import home-manager/orrery/gateway.nix or
  # home-manager/patchbay — darwin (ninuan), echelon — evaluating, and null
  # there means "no local gateway", leaving the vendor endpoint in place.
  #
  # The prefix-less base URL selects the personal context on either gateway.
  # A project that bills elsewhere selects its context with a /ctx/<name>
  # base URL in its own .claude/settings.json — activation.claudeAttainContext
  # below stamps the Attain repos.
  claudeBaseUrl =
    if (config.services.orreryGateway.baseUrl or null) != null
    then config.services.orreryGateway.baseUrl
    else if (config.services.patchbay.enable or false)
    then "http://127.0.0.1:${toString config.services.patchbay.port}"
    else null;

  # Per-model effort, rendered into settings.json as modelSettings. Claude
  # Code 2.1.321 treats a user-level top-level effortLevel as legacy: it
  # applies only to a hardcoded list of older models (through opus-5,
  # fable-5-1, mythos-5-1) and to ids its parser does not recognise. Every
  # newer model (fable-5-2, opus-5-5, sonnet-5-5, haiku-5-5) reads
  # modelSettings.<model>.effortLevel and otherwise runs at the model's
  # built-in default — observed 2026-11-09 as a fable-5-2 session starting at
  # medium under effortLevel "high" (see CZe and gEo in the binary).
  #
  # Each model in the registry gets its defaultEffort, and the session model
  # gets the effort settings.json names, so cmswitch's `.model`/`.effortLevel`
  # pair stays the one switch.
  modelEffortSettings =
    lib.mapAttrs' (_: entry: lib.nameValuePair entry.model {effortLevel = entry.defaultEffort;})
    modelRegistry
    // {
      ${settingsJsonBase.model} = {inherit (settingsJsonBase) effortLevel;};
    };

  # The rows of the /model picker: the registry entry that owns each family
  # alias, most capable first, selected by exact id so a row names the same
  # model whatever Claude Code or the server resolves the alias to. Older
  # registry entries stay reachable through `--model` and cmswitch.
  pickerRows = let
    capitalize = s: lib.toUpper (lib.substring 0 1 s) + lib.substring 1 (-1) s;
    row = family: let
      owners = lib.filterAttrs (_: entry: lib.elem family entry.aliases) modelRegistry;
      name =
        if lib.length (lib.attrNames owners) == 1
        then lib.head (lib.attrNames owners)
        else throw "claude-code: exactly one modelRegistry entry must own the '${family}' alias";
      entry = owners.${name};
      version = lib.concatStringsSep "." (lib.tail (lib.splitString "-" name));
    in {
      inherit (entry) model;
      label = capitalize family;
      description = "${capitalize family} ${version} · ${modelEffortSettings.${entry.model}.effortLevel} effort by default";
    };
  in
    map row ["fable" "opus" "sonnet" "haiku"];

  # What a ~/Work/attain session runs: the registry's Fable 5.1 at its
  # default effort, stamped into each Attain repo's project settings by
  # activation.claudeAttainContext (below), where it beats the user-level
  # default in settings.json. Works on either side of patchbay's
  # attainBedrock toggle — the model id is Anthropic-side both ways. Fable
  # 5.1 rather than 5.2: the Attain Bedrock model map has no Fable 5.2
  # inference profile, so 5.2 would fail on the Bedrock Seat.
  #
  # [1m]: behind any base URL that is not api.anthropic.com Claude Code
  # believes the Claude 5 models are 200k whatever the catalog says (verified
  # 2026-09-17, CC 2.1.269); the suffix is stripped client-side and adds the
  # context-1m beta, which is what keeps /context at 1000k there.
  attainModel = modelRegistry."fable-5-1";
  attainSettings = {
    model = "${attainModel.model}[1m]";
    effortLevel = attainModel.defaultEffort;
  };

  # Bedrock has no Message Threads, and patchbay's strip_betas drops only the
  # header, not the body's `thread` field, so attain opts back out while its
  # context rides the Bedrock Seat. The stamp only ever merges keys in, so it
  # writes the value both ways: a stale "0" would outlive turning Bedrock off.
  attainEnv = {
    ANTHROPIC_BASE_URL = "${claudeBaseUrl}/ctx/attain";
    CLAUDE_CODE_TETHER_LIVE =
      if (config.services.patchbay.attainBedrock.enable or false)
      then "0"
      else "1";
  };

  settingsJson = mkSettingsJson "base" (
    {
      env =
        lib.optionalAttrs (claudeBaseUrl != null) {
          ANTHROPIC_BASE_URL = claudeBaseUrl;
          # Report each subagent's agent type in x-claude-code-agent-type,
          # which patchbay's subagents.agent_types policy routes on: the
          # built-in Explore inherits its session's model, so the model alone
          # cannot send it to the small-model Seat.
          CLAUDE_CODE_GATEWAY_HINT_HEADERS = "1";
          # Message Threads (beta message-threads-2026-08-12): send only the
          # new messages each turn against a server-held thread, for TTFT on
          # long contexts. Claude Code gates it off behind any base URL that
          # is not api.anthropic.com before consulting its rollout flag
          # (verified 2026-11-06, CC 2.1.314); this forces it on. The
          # anthropic forward Seat relays the body and header unchanged.
          CLAUDE_CODE_TETHER_LIVE = "1";
        }
        // lib.optionalAttrs (config.services.orreryGateway.viaController or false) {
          # An agent's Claude Code reaches Anthropic only through the
          # controller's orrery gateway, whose forward seats replace the
          # caller's credential with the stored account's token. Claude Code
          # still refuses to send any request while its own OAuth login has
          # expired, which a login it never refreshes eventually does: on
          # 2026-12-03 vermissian's lapsed and every orrery step there died
          # with "this login reached its time limit". A placeholder bearer
          # makes the client skip its OAuth login; the gateway discards it.
          # Only on viaController hosts: patchbay's forward seats pass the
          # caller's credential through, so there it must stay real.
          ANTHROPIC_AUTH_TOKEN = "orrery-gateway";
        }
        // lib.optionalAttrs orreryMcp {
          # On hosts running orreryd --sessions or orrery node, Claude Code calls orrery's
          # step tools over MCP. An interactive session moves an MCP call
          # still running after 120 seconds to the background unless this is
          # 0, and a step caller must wait in the foreground for its step.
          CLAUDE_CODE_MCP_AUTO_BACKGROUND_MS = "0";
        };
      # Auto-compact as a session nears 400k tokens rather than near the 1M
      # window. From 2026-12-01 to 12-08 the requests over 400k were 11% of
      # Opus requests and 25% of Fable's but 45% and 55% of their list cost,
      # in 45 long sessions: each request re-reads the whole context. A
      # setting, not CLAUDE_CODE_AUTO_COMPACT_WINDOW, so a running session
      # can take it from settings.json; the env var would also override the
      # /autocompact dialog.
      autoCompactWindow = 400000;
    }
    # The /model picker lineup, replacing Claude Code's own. Its built-in
    # Fable row gives way to a server-supplied one, and on 2026-11-09 the
    # bootstrap response still offered `claude-fable-5-1[1m]` there to a
    # 2.1.321 client, so the picker could not select Fable 5.2 at all.
    # replaceBuiltInOptions hides the built-in and server-supplied rows
    # (probed the same day) and leaves the Default row plus these.
    // {
      modelSettings = modelEffortSettings;
      modelPicker = {
        replaceBuiltInOptions = true;
        options = pickerRows;
      };
    }
  );

  # ccrender — render the real ~/.claude/settings.json from the HM-deployed
  # settings.base.json, merging in the patchbay caller-key header.
  #
  # The header is a secret, so settings.json cannot be a store symlink. And
  # it must be settings.json rather than launch env: the bg-agent daemon's
  # spare workers spawn with a SCRUBBED env — ANTHROPIC_MODEL,
  # ANTHROPIC_DEFAULT_*_MODEL and ANTHROPIC_CUSTOM_HEADERS are among the
  # vars stripped (observed on CLI 2.1.204 via /proc environ diff,
  # 2026-07-09) — and read settings.json's env block at spawn instead.
  # Without the header there, patchbay's gate refuses every inject/sigv4
  # request from any background session. settings.local.json cannot carry it
  # either: its env block is ignored entirely (probed empirically, same
  # date).
  #
  # Output is a real file replaced atomically, chmod 600: it carries the
  # caller key's VALUE, which is fine in $HOME (a runtime file) and would
  # never be fine in the world-readable Nix store.
  ccrender = pkgs.writeShellApplication {
    name = "ccrender";
    runtimeInputs = [pkgs.jq pkgs.coreutils];
    text = ''
      base="$HOME/.claude/settings.base.json"
      out="$HOME/.claude/settings.json"

      if [ ! -r "$base" ]; then
        echo "ccrender: $base missing or unreadable — is home-manager deployed?" >&2
        exit 1
      fi

      # Merged only on hosts whose Claude Code uses a gateway, orrery's (here or
      # the controller's) or patchbay's, whichever claudeBaseUrl points at: both
      # check X-Patchbay-Key from
      # the same secret. With no gateway the request goes straight to
      # api.anthropic.com and the key must never ride along.
      caller_key=""
      ${lib.optionalString (claudeBaseUrl != null) ''
        key_file=/run/agenix/patchbay-caller-key
        if [ -r "$key_file" ]; then
          caller_key=$(cat "$key_file")
        else
          echo "ccrender: caller key $key_file unreadable (patchbay-caller-key agenix secret not deployed?) — rendering WITHOUT the X-Patchbay-Key header; patchbay will refuse every inject/sigv4 request." >&2
        fi
      ''}

      tmp="$out.ccrender.$$"
      jq --arg caller_key "$caller_key" '
        .env += (
          if $caller_key == "" then {} else {ANTHROPIC_CUSTOM_HEADERS: ("X-Patchbay-Key: " + $caller_key)} end
        )
      ' "$base" > "$tmp"
      chmod 600 "$tmp"
      mv "$tmp" "$out"
      echo "ccrender: $out rendered"
    '';
  };

  # ── Model registry ──────────────────────────────────────────────────────
  # Single source of truth for every Claude Code model this fleet adopts.
  # Drives cmswitch's alias resolution (below), the per-model effort table
  # rendered into settings.json (modelEffortSettings, above) and the
  # generated per-model unpin<Model>LaunchEffort check/assignment in
  # activation.claudeEffortUnpin (further down). Adding a model here is the
  # only step needed for cmswitch to recognise it, for sessions on it to
  # start at its defaultEffort and — if unpinKey is non-null — for
  # activation to clear its launch-default effort pin.
  modelRegistry = {
    "fable-5-2" = {
      # `fable` follows Claude Code's own alias: CC 2.1.321 resolves the bare
      # name to claude-fable-5-2 (native 1M window). No unpinKey: 2.1.321
      # still pins launch effort only for opus-4-7/4-8 and fable-5.
      model = "claude-fable-5-2";
      defaultEffort = "high";
      unpinKey = null;
      aliases = ["fable"];
    };
    "fable-5-1" = {
      # No unpinKey: CC 2.1.257 pins launch effort only for opus-4-7/4-8 and
      # fable-5 (see unpin<Model>LaunchEffort in the binary).
      model = "claude-fable-5-1";
      defaultEffort = "high";
      unpinKey = null;
      aliases = [];
    };
    "fable-5" = {
      # Plain id since CC 2.1.257: its static model table has native_1m for
      # fable-5, so the [1m] marker the 2.1.234-era entry needed is redundant.
      model = "claude-fable-5";
      defaultEffort = "high";
      unpinKey = "unpinFable5LaunchEffort";
      aliases = [];
    };
    "opus-5-5" = {
      # `opus` follows Claude Code's own alias: CC 2.1.280 resolves the bare
      # name to claude-opus-5-5 (native 1M window, 128k output), so cmswitch
      # opus and a `--model opus` session name the same model.
      model = "claude-opus-5-5";
      defaultEffort = "high";
      unpinKey = null;
      aliases = ["opus"];
    };
    "sonnet-5-5" = {
      # `sonnet` follows Claude Code's own alias: CC 2.1.284 resolves the bare
      # name to claude-sonnet-5-5 (native 1M window, 128k output).
      model = "claude-sonnet-5-5";
      defaultEffort = "high";
      unpinKey = null;
      aliases = ["sonnet"];
    };
    "sonnet-5" = {
      model = "claude-sonnet-5";
      defaultEffort = "high";
      unpinKey = null;
      aliases = [];
    };
    "haiku-5-5" = {
      # `haiku` follows Claude Code's own alias: CC 2.1.293 resolves the bare
      # name to claude-haiku-5-5 (native 1M window, 128k output, the first
      # Haiku with an effort setting).
      model = "claude-haiku-5-5";
      defaultEffort = "high";
      unpinKey = null;
      aliases = ["haiku"];
    };
    "haiku-4-5" = {
      model = "claude-haiku-4-5-20251001";
      defaultEffort = "high";
      unpinKey = null;
      aliases = [];
    };
  };

  # Normalize a model name/alias for matching: lowercase, drop spaces/dots/
  # underscores/dashes, then strip a leading "claude" prefix. Mirrored
  # exactly in cmswitch's bash `normalize()` (below) so Nix-side
  # alias-table construction and runtime CLI parsing agree on what counts
  # as "the same name" — e.g. normalize "Claude Opus 5.5" == normalize
  # "opus-5-5" == "opus55".
  normalize = s: let
    lower = lib.toLower s;
    noSeparators = lib.concatStrings (
      builtins.filter (c: !(builtins.elem c [" " "." "_" "-"])) (lib.stringToCharacters lower)
    );
  in
    lib.removePrefix "claude" noSeparators;

  # Flatten modelRegistry into a normalized-alias -> {name; model;
  # defaultEffort;} lookup table. Each entry contributes its attr name, its
  # model string, and any extra aliases — deduped after normalizing, since
  # e.g. normalize "fable-5" and normalize "claude-fable-5" both collide on
  # "fable5". Throws at eval time, naming the offending alias, if two
  # DIFFERENT registry entries would normalize to the same key — plain
  # attrset construction would otherwise silently keep only the last
  # writer, which is exactly the failure mode we don't want from a typo'd
  # alias.
  aliasTable = let
    aliasEntries = lib.concatMap (
      name: let
        entry = modelRegistry.${name};
        candidates = lib.unique (map normalize ([name entry.model] ++ entry.aliases));
      in
        map (alias: {
          inherit alias name;
          value = {
            inherit name;
            inherit (entry) model defaultEffort;
          };
        })
        candidates
    ) (lib.attrNames modelRegistry);
  in
    lib.foldl' (
      acc: e:
        if acc ? ${e.alias} && acc.${e.alias}.name != e.name
        then
          throw
          "modelRegistry: alias '${e.alias}' is claimed by both '${acc.${e.alias}.name}' and '${e.name}' — aliases must be unique after normalization"
        else acc // {${e.alias} = e.value;}
    ) {}
    aliasEntries;

  # Human-readable "known models" listing, shared by cmswitch's usage text
  # and its refusal-path output (empty input, unknown alias).
  modelListingText = lib.concatStringsSep "\n" (
    map (
      name: let
        entry = modelRegistry.${name};
        aliasSuffix =
          if entry.aliases == []
          then ""
          else " (aliases: ${lib.concatStringsSep ", " entry.aliases})";
      in "  ${name} — default effort ${entry.defaultEffort}${aliasSuffix}"
    ) (lib.attrNames modelRegistry)
  );

  # unpin<Model>LaunchEffort keys to clear in activation.claudeEffortUnpin,
  # generated from modelRegistry.*.unpinKey — see that activation script
  # for why this exists at all.
  unpinKeys = builtins.filter (k: k != null) (
    lib.mapAttrsToList (_: entry: entry.unpinKey) modelRegistry
  );
  unpinCheckExpr = lib.concatMapStringsSep " and " (k: ".${k} == true") unpinKeys;
  unpinAssignExpr = lib.concatMapStringsSep " | " (k: ".${k} = true") unpinKeys;

  # Registry-driven model/effort switcher for settings.json. See the
  # extensive comment on the `cmswitch` derivation itself (below) for full
  # behavior: it edits, commits, and deploys the Nix-tracked settings.json.
  cmswitch = pkgs.writeShellApplication {
    name = "cmswitch";
    runtimeInputs = [pkgs.jq pkgs.git pkgs.coreutils];
    text = ''
      # Switch the repo's home-manager/claude-code/settings.json to a
      # different model/effort, commit just that file, deploy via `update`,
      # and bounce the Claude Code background-agent daemon so new work picks
      # up the change.
      #
      # `update`/`claude` are user-profile binaries, not Nix store paths we
      # can reference at build time (this derivation's runtimeInputs only
      # cover jq/git/coreutils) — guard for them explicitly so a missing
      # profile fails fast with a clear message instead of a raw
      # "command not found".
      command -v update >/dev/null 2>&1 || { echo "cmswitch: 'update' not found on PATH — is it deployed for this profile?" >&2; exit 1; }
      command -v claude >/dev/null 2>&1 || { echo "cmswitch: 'claude' not found on PATH." >&2; exit 1; }

      repo="${config.home.homeDirectory}/nix-config"
      settings_file="$repo/home-manager/claude-code/settings.json"

      # The alias table is baked in at build time from modelRegistry, so
      # cmswitch and the Nix-side alias resolution can never drift.
      table='${builtins.toJSON aliasTable}'

      model_listing='${modelListingText}'

      # Mirrors the Nix `normalize` function above exactly: lowercase, drop
      # spaces/dots/underscores/dashes, strip a leading "claude" prefix.
      normalize() {
        local s="''${1,,}"
        s="''${s//[ ._-]/}"
        s="''${s#claude}"
        printf '%s' "$s"
      }

      usage() {
        cat >&2 <<EOF
      usage: cmswitch <model> [effort]
        <model>  a registry name or alias below (matching ignores case, spaces,
                 dots, underscores, dashes, and a leading "claude")
        effort   low | medium | high | xhigh — defaults to the model's own default

      known models:
      $model_listing

      valid efforts: low medium high xhigh
      EOF
      }

      # Reverse-map a settings.json model string back to its canonical
      # registry name, for the no-args status display.
      reverse_lookup() {
        printf '%s' "$table" | jq -r --arg m "$1" \
          'to_entries | map(select(.value.model == $m)) | (.[0].value.name // empty)'
      }

      if [ $# -eq 0 ]; then
        cur_model=$(jq -r '.model // empty' "$settings_file")
        cur_effort=$(jq -r '.effortLevel // empty' "$settings_file")
        if [ -z "$cur_model" ]; then
          echo "model: (unset)"
        else
          canon=$(reverse_lookup "$cur_model")
          if [ -n "$canon" ]; then
            echo "model: $cur_model ($canon)"
          else
            echo "model: $cur_model"
          fi
        fi
        if [ -z "$cur_effort" ]; then
          echo "effortLevel: (unset)"
        else
          echo "effortLevel: $cur_effort"
        fi
        exit 0
      fi

      # Join every arg with spaces, then re-split into words so callers can
      # quote however they like (`cmswitch opus xhigh`, `cmswitch "opus
      # xhigh"`, ...). If the last word normalizes to a known effort level,
      # peel it off; whatever remains (rejoined and normalized) is the
      # model key.
      all_args="$*"
      read -ra words <<< "$all_args"
      word_count=''${#words[@]}
      effort=""
      model_words=("''${words[@]}")
      if [ "$word_count" -gt 0 ]; then
        last_norm=$(normalize "''${words[$((word_count - 1))]}")
        case "$last_norm" in
          low | medium | high | xhigh)
            effort="$last_norm"
            model_words=("''${words[@]:0:$((word_count - 1))}")
            ;;
        esac
      fi
      model_key=$(normalize "''${model_words[*]}")

      # Empty model key (input was only an effort, or only the word
      # "claude") or an alias-table miss: refuse with usage, no side
      # effects.
      if [ -z "$model_key" ]; then
        usage
        exit 2
      fi
      if ! printf '%s' "$table" | jq -e --arg k "$model_key" '.[$k] // empty' >/dev/null 2>&1; then
        usage
        exit 2
      fi

      name=$(printf '%s' "$table" | jq -r --arg k "$model_key" '.[$k].name')
      model=$(printf '%s' "$table" | jq -r --arg k "$model_key" '.[$k].model')
      default_effort=$(printf '%s' "$table" | jq -r --arg k "$model_key" '.[$k].defaultEffort')
      effort="''${effort:-$default_effort}"

      cur_model=$(jq -r '.model // empty' "$settings_file")
      cur_effort=$(jq -r '.effortLevel // empty' "$settings_file")

      if [ "$cur_model" = "$model" ] && [ "$cur_effort" = "$effort" ]; then
        echo "already on $name $effort"
        exit 0
      fi

      tmp="$settings_file.cmswitch.$$"
      jq --indent 2 --arg m "$model" --arg e "$effort" '.model = $m | .effortLevel = $e' "$settings_file" > "$tmp"
      mv "$tmp" "$settings_file"

      # Commit ONLY settings.json — the pathspec on both `add` and `commit`
      # guarantees any other dirty files in the repo are left untouched.
      git -C "$repo" add -- home-manager/claude-code/settings.json
      git -C "$repo" commit -m "claude-code: $name $effort" -- home-manager/claude-code/settings.json
      sha=$(git -C "$repo" rev-parse --short HEAD)

      if ! update; then
        echo "cmswitch: commit $sha is in place but NOT deployed — rerun 'update'." >&2
        exit 1
      fi

      # Bounce the bg-agent daemon so new work picks up the new default —
      # but only if nothing is actively "working" (a bounce would kill
      # in-flight work; leave the daemon up and let it pick up the new
      # default on its own next restart instead).
      working=0
      if [ -d "$HOME/.claude/jobs" ]; then
        for state_file in "$HOME"/.claude/jobs/*/state.json; do
          [ -f "$state_file" ] || continue
          if grep -q '"state": *"working"' "$state_file" 2>/dev/null; then
            working=$((working + 1))
          fi
        done
      fi
      if [ "$working" -gt 0 ]; then
        echo "$working job(s) working — daemon left running; new bg jobs may use the old default until it restarts"
      else
        claude daemon stop --any >/dev/null 2>&1 || true
        echo "daemon bounce requested"
      fi

      echo "''${cur_model:-(unset)} ''${cur_effort:-(unset)} -> $name $effort (commit $sha) deployed"
    '';
  };

  # ── Model profiles ─────────────────────────────────────────────────────────
  # The model-profile definitions and subagent renderer live in ./role-agents.nix
  # so the role-agents check can import the same data this module installs.
  #
  # On the -ro variants: "read-only" here is a denylist plus a prompt-level
  # directive, and that is strictly weaker than the OS-level
  # `sandbox = "read-only"` the deleted Codex executor path used to get.
  # `disallowedTools` removes the editing tools, every MCP server, and the
  # leaf tools (sub-dispatch, messaging, skills), but Bash survives — the read-only contracts (scout, steelman,
  # and reviewers) need git and search inspection, so the variant's body
  # spells out the bounded command set instead. A determined prompt could
  # still talk Bash into writing; the destructive-guard hook is what backstops
  # the worst of that.
  inherit
    (import ./role-agents.nix {inherit lib pkgs;})
    profileAgentEntries
    ;

  # Agents dir as a linkFarm, mirroring skillsDir: the checked-in ./agents
  # definitions plus, on Codex-upstream hosts, generated model-profile agents.
  # Off a Codex-upstream host the chatgpt/* routes are not published, so a
  # profile agent would point at a port nothing listens on.
  agentsDir = let
    staticAgents = lib.attrNames (
      lib.filterAttrs (
        name: type: type == "regular" && lib.hasSuffix ".md" name
      ) (builtins.readDir ./agents)
    );
  in
    pkgs.linkFarm "claude-agents" (
      (map (n: {
          name = n;
          path = ./agents + "/${n}";
        })
        staticAgents)
      ++ lib.optionals codexUpstream profileAgentEntries
    );

  # Skills dir as a linkFarm derivation: nix-managed skills + the
  # team-status skill at an out-of-store writable path so iteration
  # on team-status does not require a rebuild. New skills added under
  # ./skills/ are picked up automatically. Per-host opt-in skills go
  # in programs.claudeCode.extraSkills (host-skills/ on disk, named
  # so they're discoverable but not auto-included on every host).
  skillsDir = let
    nixSkills = lib.attrNames (
      lib.filterAttrs (_: t: t == "directory") (builtins.readDir ./skills)
    );
  in
    pkgs.linkFarm "claude-skills" (
      (map (n: {
          name = n;
          path = ./skills + "/${n}";
        })
        nixSkills)
      ++ (lib.mapAttrsToList (n: p: {
          name = n;
          path = p;
        })
        cfg.extraSkills)
      ++ [
        {
          name = "team-status";
          path = "/home/joshsymonds/.claude-local/skills/team-status";
        }
        {
          name = "harvest-weekly";
          path = "/home/joshsymonds/.claude-local/skills/harvest-weekly";
        }
      ]
    );
in {
  options.programs.claudeCode.hostContext = lib.mkOption {
    type = lib.types.str;
    default = "";
    description = ''
      Per-host markdown rendered to ~/.claude/host.md,
      then imported from CLAUDE.md via @host.md. Used to ground agents about
      which physical machine they're running on (hardware, role, capabilities).
      Empty string produces an empty file; the @-import is harmless in that case.
    '';
  };

  options.programs.claudeCode.memoryImports = lib.mkOption {
    type = lib.types.attrsOf lib.types.path;
    default = {};
    description = ''
      Extra markdown files rendered to ~/.claude/<name> and imported from
      CLAUDE.md via @<name>, after @host.md and @fleet.md. Lets a module
      sourced from a private flake input add global instructions without
      their text appearing in this repository.
      Map entries: file name → source file.
    '';
  };

  options.programs.claudeCode.extraSkills = lib.mkOption {
    type = lib.types.attrsOf lib.types.path;
    default = {};
    description = ''
      Per-host opt-in skills, merged into the skills linkFarm under
      ~/.claude/skills/<name>. Use for skills whose trigger surface only
      exists on one host (e.g., debugging-linux-games on the gaming
      machine) and shouldn't load on hosts where they'd be dead weight.
      Map entries: name → directory containing SKILL.md.
    '';
  };

  options.programs.claudeCode.trustRoots = lib.mkOption {
    type = lib.types.listOf (lib.types.submodule {
      options = {
        path = lib.mkOption {
          type = lib.types.str;
          description = "Folder relative to the home directory.";
        };
        depth = lib.mkOption {
          type = lib.types.ints.positive;
          description = "Levels below the folder whose git roots are trusted too.";
        };
      };
    });
    default = [];
    description = ''
      Folders whose Claude Code projects are trusted in ~/.claude.json, so the
      trust dialog is skipped. Each folder is trusted, and so is each git root
      (a directory holding .git) at levels 1 to depth below it. Applied by the
      claudeTrustRoots activation, which only adds the trust key.
    '';
  };

  config.home = {
    # Install Node.js to enable npm
    packages =
      (with pkgs; [
        nodejs_24
        # Dependencies for hooks and wrappers
        yq
        jq
        ripgrep
        python3
      ])
      ++ [pkgs.claudeCodeCli cmswitch ccrender]
      # cswap is only used on the Linux hosts, and three of its upstream tests
      # fail under the Darwin builder.
      ++ lib.optionals pkgs.stdenv.hostPlatform.isLinux [pkgs.claude-swap];

    # Add npm global bin to PATH for user-installed packages
    sessionPath = lib.mkAfter [
      "$HOME/.npm-global/bin"
    ];

    # Set npm prefix to user directory.
    sessionVariables =
      {
        NPM_CONFIG_PREFIX = "$HOME/.npm-global";
        CLAUDE_CODE_ENABLE_TASKS = "true";
        CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS = "1";
        CLAUDE_CODE_NO_FLICKER = "1";
        CLAUDE_CODE_TMUX_TRUECOLOR = "1";
        # The only reliable way to disable auto-updates for native installs.
        # settings.json autoUpdater.disabled is cosmetic; ~/.claude.json autoUpdates
        # is bypassed by autoUpdatesProtectedForNative for native installMethod.
        DISABLE_AUTOUPDATER = "1";
      }
      // lib.optionalAttrs orreryMcp {
        # The same value as the settings env below, where it reaches Claude
        # Code on hosts with orrery MCP tools.
        CLAUDE_CODE_MCP_AUTO_BACKGROUND_MS = "0";
      };

    # Create and manage the ~/.claude config directory. Runtime state
    # (.credentials.json, ~/.claude.json, projects/, todos/, history.jsonl,
    # plugins/installed_plugins.json) is owned by claude itself.
    file = let
      commandFiles = builtins.readDir ./commands;
      commandEntries =
        lib.filterAttrs (
          name: type: type == "regular" && lib.hasSuffix ".md" name
        )
        commandFiles;
      # CLAUDE.md is written as text (not symlinked) so the trailing
      # @host.md, @fleet.md, and memoryImports resolve relative to ~/.claude
      # rather than the nix store path the symlink would otherwise expose.
      # Per Claude Code's memory docs, relative @-imports resolve relative
      # to the file containing them.
      claudeMdText =
        builtins.readFile ./CLAUDE.md
        + ''


          @host.md
          @fleet.md
        ''
        + lib.concatMapStrings (name: "@${name}\n") (lib.attrNames cfg.memoryImports);

      memoryImportAttrs =
        lib.mapAttrs' (
          name: source: lib.nameValuePair ".claude/${name}" {inherit source;}
        )
        cfg.memoryImports;

      commandFileAttrs =
        lib.mapAttrs' (
          name: _: lib.nameValuePair ".claude/commands/${name}" {source = ./commands/${name};}
        )
        commandEntries;
    in
      lib.mkMerge [
        commandFileAttrs
        memoryImportAttrs
        {
          # ccrender produces the real settings.json from this at activation
          # (see the ccrender comment above for why it can't be a store
          # symlink).
          ".claude/settings.base.json".source = settingsJson;
          ".claude/CLAUDE.md".text = claudeMdText;
          ".claude/host.md".text = cfg.hostContext;
          ".claude/fleet.md".source = ./fleet.md;
          ".claude/agents".source = agentsDir;
          ".claude/skills".source = skillsDir;
          ".claude/hooks/aws-profile-mirror.sh" = {
            source = ./hooks/aws-profile-mirror.sh;
            executable = true;
          };
          ".claude/hooks/destructive-guard.py" = {
            source = ./hooks/destructive-guard.py;
            executable = true;
          };
          ".claude/hooks/private-store-guard.py" = {
            source = ./hooks/private-store-guard.py;
            executable = true;
          };
          ".claude/hooks/usage-summary-refresh.sh" = {
            source = ./hooks/usage-summary-refresh.sh;
            executable = true;
          };
          ".claude/.keep".text = "";
          ".claude/statsig/.keep".text = "";
          ".claude/commands/.keep".text = "";
        }
      ];

    # Unify the stateful dirs under ~/.claude across hosts. Transcripts
    # (projects, sessions, todos, tasks) live local at ~/.claude-local/, and
    # transcript-sync copies them nightly to the NAS, append-only. High-churn
    # small-file state (file-history, shell-snapshots) also stays local at
    # ~/.claude-local/ to spare the NAS btrfs metadata storm. This activation
    # never touches /mnt/claude.
    #
    # Only missing paths are linked. A symlink is kept as it is, including a
    # dangling one into /mnt/claude from before the one-time
    # `transcript-sync localize` cutover, since only localize moves those. A
    # real file or directory is kept with a note.
    #
    # Scoped to the three hosts that actually run Claude Code (gnomon,
    # ultraviolet, vermissian). Out-of-scope hosts skip this activation
    # entirely and keep whatever layout they have.
    activation.claudeUnifiedState = lib.hm.dag.entryBefore ["claudeDirectoryPermissions"] (let
      inScope = builtins.elem hostname ["gnomon" "ultraviolet" "vermissian"];
    in
      if !inScope
      then ''
        echo "claudeUnifiedState: ${hostname} out of scope; skipping." >&2
      ''
      else ''
        # Subshell + trailing `||`: the outer HM activation script runs
        # under `set -e`, so a bare `exit 1` (or any failing command) in
        # here would abort the entire activation and skip linkGeneration /
        # reloadSystemd / etc. The `|| echo` after the closing paren turns
        # a phase failure into a logged skip instead.
        (
        set -euo pipefail

        LOCAL="$HOME/.claude-local"

        # Twins for the transcript dirs and the local-state dirs (cheap,
        # idempotent).
        ${pkgs.coreutils}/bin/mkdir -p "$HOME/.claude" "$LOCAL/projects" "$LOCAL/sessions" "$LOCAL/todos" "$LOCAL/tasks" "$LOCAL/file-history" "$LOCAL/shell-snapshots"

        # Transcript dirs: link each absent one to its local twin. Symlinks
        # are never re-pointed, since a live session may hold files open
        # through one. A real path is left in place with a note.
        for d in projects sessions todos tasks; do
          t="$HOME/.claude/$d"
          if [ -L "$t" ]; then
            continue
          fi
          if [ -e "$t" ]; then
            echo "claudeUnifiedState: $t is a real path, not a symlink; leaving it in place." >&2
          else
            ${pkgs.coreutils}/bin/ln -s "$LOCAL/$d" "$t"
          fi
        done

        # Helper: report whether a path is a non-empty directory.
        has_content() {
          [ -d "$1" ] && [ -n "$(${pkgs.findutils}/bin/find "$1" -mindepth 1 -print -quit 2>/dev/null)" ]
        }

        # A real file-history or shell-snapshots directory with content must
        # be rescued into ~/.claude-local before it is re-pointed.
        needs_rescue=false
        for d in file-history shell-snapshots; do
          tgt="$HOME/.claude/$d"
          if [ -d "$tgt" ] && [ ! -L "$tgt" ] && has_content "$tgt"; then
            needs_rescue=true
            break
          fi
        done

        # If a rescue would run AND an active Claude Code process may still
        # be writing file-history or shell-snapshots under the paths about
        # to be re-pointed, abort quietly: don't fail the rebuild, just
        # no-op so the existing layout stays valid until the user stops
        # claude.
        if [ "$needs_rescue" = true ]; then
          if ${pkgs.procps}/bin/pgrep -u "$USER" -fa 'claude' 2>/dev/null \
              | ${pkgs.gnugrep}/bin/grep -qE '(^| )claude( |$)|/claude( |$)'; then
            echo "claudeUnifiedState: local file-history/shell-snapshots data still present and an active 'claude' process was detected on ${hostname}." >&2
            echo "claudeUnifiedState: stop all Claude Code sessions, then re-run 'update' to finish linking them." >&2
            echo "claudeUnifiedState: no file-history/shell-snapshots links were touched (in-flight writes preserved)." >&2
            exit 0
          fi
        fi

        # Symlink + rescue for file-history and shell-snapshots. If the
        # target is already the right symlink, leave it alone. If it is a
        # real dir with data, rsync into ~/.claude-local (a union by
        # session id), then delete and symlink. If it is missing or an
        # empty dir, just symlink.
        ensure_linked() {
          local target="$1" want="$2"
          if [ -L "$target" ]; then
            cur="$(${pkgs.coreutils}/bin/readlink "$target")"
            if [ "$cur" != "$want" ]; then
              ${pkgs.coreutils}/bin/rm "$target"
              ${pkgs.coreutils}/bin/ln -s "$want" "$target"
            fi
            return
          fi
          if [ -d "$target" ]; then
            if has_content "$target"; then
              echo "claudeUnifiedState: rescuing $target -> $want" >&2
              ${pkgs.rsync}/bin/rsync -a --no-owner --no-group "$target/" "$want/" || true
            fi
            ${pkgs.coreutils}/bin/rm -rf "$target"
          fi
          ${pkgs.coreutils}/bin/mkdir -p "$(${pkgs.coreutils}/bin/dirname "$target")"
          ${pkgs.coreutils}/bin/ln -s "$want" "$target"
        }

        ensure_linked "$HOME/.claude/file-history" "$LOCAL/file-history"
        ensure_linked "$HOME/.claude/shell-snapshots" "$LOCAL/shell-snapshots"
        ) || echo "claudeUnifiedState: phase aborted (see above); the rest of the activation continues." >&2
      '');

    # Render the real settings.json from settings.base.json. Must run after
    # linkGeneration so the new generation's settings.base.json is in place.
    # On a first-ever activation the agenix mount may not exist yet;
    # ccrender degrades to a headerless render with a loud warning and the
    # next activation fixes it.
    activation.claudeSettingsRender = lib.hm.dag.entryAfter ["linkGeneration"] ''
      # Legacy cleanup: settings.json used to be an HM-managed store symlink;
      # remove it so ccrender writes a real file in its place.
      if [ -L "$HOME/.claude/settings.json" ]; then
        run rm "$HOME/.claude/settings.json"
      fi
      run ${ccrender}/bin/ccrender || echo "claudeSettingsRender: ccrender failed — ~/.claude may lack a settings.json until the next activation." >&2
    '';

    # The writable skill working dirs (rosters, ledgers, tokens — state the
    # skills accumulate at runtime) live outside the store at
    # ~/.claude-local/skills/, where the skills linkFarm points. One-shot
    # move from their previous home in the retired ~/.claude-work profile.
    activation.claudeSkillState = lib.hm.dag.entryAfter ["writeBoundary"] ''
      run mkdir -p "$HOME/.claude-local/skills"
      for skill in team-status harvest-weekly; do
        if [ -d "$HOME/.claude-work/$skill" ] && [ ! -e "$HOME/.claude-local/skills/$skill" ]; then
          run mv "$HOME/.claude-work/$skill" "$HOME/.claude-local/skills/$skill"
        fi
      done
    '';

    # Stamp each Attain repo's project settings with the /ctx/attain
    # patchbay context and the attain model/effort (attainSettings above).
    # Which account answers a request is registry policy, but WHICH context
    # a session speaks to is the one fact patchbay cannot know — the base
    # URL carries it, and a project's own .claude/settings.json is where
    # Claude Code reads a per-project base URL from. Deep-merges the stamp
    # into any existing file, preserving everything else; the file stays
    # untracked in the employer repos.
    activation.claudeAttainContext = lib.hm.dag.entryAfter ["writeBoundary"] (
      lib.optionalString (claudeBaseUrl != null) ''
        attain_root="$HOME/Work/attain"
        attain_stamp=${lib.escapeShellArg (builtins.toJSON (attainSettings // {env = attainEnv;}))}
        if [ -d "$attain_root" ]; then
          for project in "$attain_root" "$attain_root"/*/; do
            project="''${project%/}"
            [ -d "$project" ] || continue
            # The root itself (sessions launched at ~/Work/attain) and each
            # git repo under it. Claude Code resolves a session's project
            # root to the enclosing repo, so launches anywhere inside a repo
            # read that repo's file.
            if [ "$project" != "$attain_root" ] && [ ! -e "$project/.git" ]; then
              continue
            fi
            sfile="$project/.claude/settings.json"
            run mkdir -p "$project/.claude"
            [ -f "$sfile" ] || echo '{}' > "$sfile"
            # jq's `*` is a recursive merge, so the stamp's keys win and every
            # other key (permissions, worktree, ...) survives.
            if ! ${pkgs.jq}/bin/jq -e --argjson s "$attain_stamp" '(. * $s) == .' "$sfile" >/dev/null 2>&1; then
              ${pkgs.jq}/bin/jq --argjson s "$attain_stamp" '. * $s' "$sfile" > "$sfile.tmp" && mv "$sfile.tmp" "$sfile"
            fi
          done
        fi
      ''
    );

    activation.claudeDirectoryPermissions = lib.hm.dag.entryAfter ["writeBoundary" "claudeUnifiedState"] ''
      set -euo pipefail
      for dir in ".claude" ".claude/bin" ".claude/commands" ".claude/hooks" ".claude/projects" ".claude/statsig" ".claude/todos"; do
        # Skip symlinks: projects/todos are links to their ~/.claude-local
        # twins, or, on a host not yet through `transcript-sync localize`,
        # into the NAS bucket, owned by anonuid=1024 (all_squash), which
        # the user can't chmod.
        if [ -d "$HOME/$dir" ] && [ ! -L "$HOME/$dir" ]; then
          chmod 755 "$HOME/$dir"
        fi
      done
      if [ ! -d "$HOME/.claude/debug" ]; then
        mkdir -p "$HOME/.claude/debug"
        chmod 755 "$HOME/.claude/debug"
      fi

      # Remove vim mode if previously set in Claude Code preferences
      # (~/.claude.json).
      prefs="$HOME/.claude.json"
      if [ -f "$prefs" ] && ${pkgs.jq}/bin/jq -e '.editorMode == "vim"' "$prefs" >/dev/null 2>&1; then
        ${pkgs.jq}/bin/jq 'del(.editorMode)' "$prefs" > "$prefs.tmp" && mv "$prefs.tmp" "$prefs"
      fi
    '';

    # Shimmer as a default user-scope MCP server. Claude Code reads
    # user-scope MCP from ~/.claude.json's top-level `mcpServers` (NOT
    # settings.json, which only gates MCP permissions) — verified against
    # `claude mcp add -s user` on 2.1.x. The file is runtime-mutable
    # (OAuth, caches), so we MERGE (never overwrite) and only rewrite when
    # the entry differs — idempotent, preserves any other servers.
    # Reachable only from tailnet machines authed as your Tailscale user;
    # off-tailnet hosts just show it unavailable (harmless).
    activation.claudeShimmerMcp = lib.hm.dag.entryAfter ["claudeDirectoryPermissions"] ''
      set -euo pipefail
      SHIMMER_MCP='{"type":"http","url":"https://ultraviolet.tail82223.ts.net:8443/mcp"}'
      prefs="$HOME/.claude.json"
      [ -f "$prefs" ] || echo '{}' > "$prefs"
      if ! ${pkgs.jq}/bin/jq -e --argjson s "$SHIMMER_MCP" \
          '.mcpServers.shimmer == $s' "$prefs" >/dev/null 2>&1; then
        ${pkgs.jq}/bin/jq --argjson s "$SHIMMER_MCP" \
          '.mcpServers = ((.mcpServers // {}) + {shimmer: $s})' \
          "$prefs" > "$prefs.tmp" && mv "$prefs.tmp" "$prefs"
      fi
    '';

    # Mentat's own MCP server (the phone bridge: send_sms, open_on_phone) beside
    # shimmer, same merge discipline: .claude.json is runtime-mutable, so MERGE and
    # only rewrite when the entry differs. mentatd is unauthenticated behind
    # tailscale serve on 8485, so this only works from tailnet machines.
    activation.claudeMentatMcp = lib.hm.dag.entryAfter ["claudeShimmerMcp"] ''
      set -euo pipefail
      MENTAT_MCP='{"type":"http","url":"https://ultraviolet.tail82223.ts.net:8485/mcp"}'
      prefs="$HOME/.claude.json"
      [ -f "$prefs" ] || echo '{}' > "$prefs"
      if ! ${pkgs.jq}/bin/jq -e --argjson s "$MENTAT_MCP" \
          '.mcpServers.mentat == $s' "$prefs" >/dev/null 2>&1; then
        ${pkgs.jq}/bin/jq --argjson s "$MENTAT_MCP" \
          '.mcpServers = ((.mcpServers // {}) + {mentat: $s})' \
          "$prefs" > "$prefs.tmp" && mv "$prefs.tmp" "$prefs"
      fi
    '';

    # Orrery's MCP server (`orrery mcp`, default socket, no arguments) beside
    # the other user-scope servers, on hosts running orreryd --sessions. Same
    # merge discipline as shimmer and mentat, with two differences: a missing
    # .claude.json is created inside the umask-077 subshell so it is 0600 from
    # its first byte (the file carries OAuth state), and the rewrite uses the
    # codex cleanup's careful temp-file pattern (below).
    activation.claudeOrreryMcp = lib.mkIf orreryMcp (lib.hm.dag.entryAfter ["claudeDirectoryPermissions"] ''
      set -euo pipefail
      ORRERY_MCP='{"type":"stdio","command":"${config.programs.orrery.package}/bin/orrery","args":["mcp"]}'
      prefs="$HOME/.claude.json"
      if [ ! -f "$prefs" ] || ! ${pkgs.jq}/bin/jq -e --argjson s "$ORRERY_MCP" \
          '.mcpServers.orrery == $s' "$prefs" >/dev/null 2>&1; then
        (
          tmp="$prefs.orrery-mcp.$$"
          trap '${pkgs.coreutils}/bin/rm -f "$tmp"' EXIT
          (
            umask 077
            if [ -f "$prefs" ]; then
              ${pkgs.jq}/bin/jq --argjson s "$ORRERY_MCP" \
                '.mcpServers = ((.mcpServers // {}) + {orrery: $s})' "$prefs"
            else
              echo '{}' | ${pkgs.jq}/bin/jq --argjson s "$ORRERY_MCP" \
                '.mcpServers = ((.mcpServers // {}) + {orrery: $s})'
            fi > "$tmp"
          )
          if [ -f "$prefs" ]; then
            ${pkgs.coreutils}/bin/chmod --reference="$prefs" "$tmp"
          fi
          mv "$tmp" "$prefs"
        )
      fi
    '');

    # Retire the Codex MCP server from the runtime prefs. The non-Claude
    # model profiles are subagent definitions now (see the profile
    # agent block above), so nothing dispatches through mcp__codex__* any more.
    # But the activation that used to live here MERGED the server into
    # ~/.claude.json — runtime-mutable user prefs Nix never regenerates.
    # Dropping the generator alone would orphan the entry, and every session
    # would go on spawning the Codex MCP server forever. So delete exactly
    # that one key, preserving everything else in the file and its
    # permissions. Idempotent, silent when absent.
    activation.claudeCodexMcpCleanup = lib.hm.dag.entryAfter ["claudeShimmerMcp"] ''
      set -euo pipefail
      prefs="$HOME/.claude.json"
      if [ -f "$prefs" ] && ${pkgs.jq}/bin/jq -e '.mcpServers | has("codex")' "$prefs" >/dev/null 2>&1; then
        # Subshell so the cleanup trap is scoped to this rewrite and cannot
        # outlive it into the rest of the activation script. The umask is
        # inside its own subshell because the SHELL creates $tmp for the
        # redirect, before jq or chmod --reference ever run: .claude.json
        # carries OAuth state, and it must not exist world-readable even for
        # that instant. Any failure under set -e removes $tmp rather than
        # stranding a half-written copy of the prefs next to the original.
        (
          tmp="$prefs.codex-cleanup.$$"
          trap '${pkgs.coreutils}/bin/rm -f "$tmp"' EXIT
          (umask 077; ${pkgs.jq}/bin/jq 'del(.mcpServers.codex)' "$prefs" > "$tmp")
          ${pkgs.coreutils}/bin/chmod --reference="$prefs" "$tmp"
          mv "$tmp" "$prefs"
        )
        echo "claudeCodexMcpCleanup: removed .mcpServers.codex from $prefs" >&2
      fi
    '';

    # Clear the per-model "launch effort pin". When a new model ships
    # (Opus 4.7/4.8, Fable 5), Claude Code pins it to a conservative
    # launch-default effort and IGNORES the persisted effortLevel from
    # settings.json until the user bumps effort for that model once — an
    # acknowledgement recorded as unpin<Model>LaunchEffort in .claude.json
    # (NOT settings.json). The resolver reads it at session start:
    # pinned -> launch default; unpinned -> settings.json effortLevel.
    #
    # Our settings.json is re-rendered from the Nix-managed base at every
    # activation (see ccrender), so anything the interactive unpin (/effort)
    # writes into it is transient. We set the flags here so settings.json's
    # effortLevel stays authoritative. Same merge discipline as
    # claudeShimmerMcp: .claude.json is runtime-mutable, so MERGE and only
    # rewrite when a flag is missing. The check/assignment expressions below
    # are generated from modelRegistry's unpinKey field (see that
    # `let`-block definition); new models pick up automatically once added
    # there.
    activation.claudeEffortUnpin = lib.hm.dag.entryAfter ["claudeDirectoryPermissions"] ''
      set -euo pipefail
      prefs="$HOME/.claude.json"
      [ -f "$prefs" ] || echo '{}' > "$prefs"
      if ! ${pkgs.jq}/bin/jq -e \
          '${unpinCheckExpr}' \
          "$prefs" >/dev/null 2>&1; then
        ${pkgs.jq}/bin/jq \
          '${unpinAssignExpr}' \
          "$prefs" > "$prefs.tmp" && mv "$prefs.tmp" "$prefs"
      fi
    '';

    # Mark the folders in programs.claudeCode.trustRoots as trusted, and each git
    # root within their depth, so Claude Code skips the trust dialog there.
    # Trust is keyed by absolute path in ~/.claude.json, which is runtime-mutable,
    # so only the hasTrustDialogAccepted key is merged, and the file is rewritten
    # only when a key would change. The rewrite follows claudeCodexMcpCleanup:
    # a temp file created under umask 077, the original's mode copied to it, then
    # an atomic rename. Invalid JSON is left alone with a warning. The rewrite
    # sits on the left of `||`, where bash ignores set -e, so its steps are
    # chained with && to stop at the first failure before the rename. Hosts that
    # list no folders get no entry at all.
    activation.claudeTrustRoots = lib.mkIf (cfg.trustRoots != []) (
      lib.hm.dag.entryAfter ["claudeMentatMcp" "claudeCodexMcpCleanup" "claudeEffortUnpin"] ''
        prefs="$HOME/.claude.json"
        if [ ! -f "$prefs" ]; then
          : # Claude Code has not written its prefs yet; nothing to trust.
        elif ! ${pkgs.jq}/bin/jq empty "$prefs" >/dev/null 2>&1; then
          echo "claudeTrustRoots: $prefs is not valid JSON; leaving it unchanged." >&2
        else
          dirs=()
          while read -r depth rel; do
            base="$HOME/$rel"
            [ -d "$base" ] || continue
            dirs+=("$base")
            # A git root is a .git directory, or a .git file for a worktree.
            # Levels 1 to depth below the folder are -mindepth 2 to depth + 1.
            while IFS= read -r dotgit; do
              dirs+=("''${dotgit%/.git}")
            done < <(${pkgs.findutils}/bin/find "$base" -mindepth 2 -maxdepth "$((depth + 1))" \( -type d -o -type f \) -name .git -not -path '*/.git/*')
          done < <(printf '%s' ${lib.escapeShellArg (builtins.toJSON cfg.trustRoots)} | ${pkgs.jq}/bin/jq -r '.[] | "\(.depth) \(.path)"')
          dirs_json=$(${pkgs.jq}/bin/jq -n '$ARGS.positional' --args "''${dirs[@]}")
          if ! ${pkgs.jq}/bin/jq -e --argjson d "$dirs_json" \
              '[$d[] as $p | .projects[$p].hasTrustDialogAccepted == true] | all' "$prefs" >/dev/null 2>&1; then
            (
              tmp="$prefs.trust-roots.$$"
              trap '${pkgs.coreutils}/bin/rm -f "$tmp"' EXIT
              (umask 077; ${pkgs.jq}/bin/jq --argjson d "$dirs_json" \
                'reduce $d[] as $p (.; .projects[$p].hasTrustDialogAccepted = true)' "$prefs" > "$tmp") &&
                ${pkgs.coreutils}/bin/chmod --reference="$prefs" "$tmp" &&
                mv "$tmp" "$prefs"
            ) || echo "claudeTrustRoots: could not update $prefs; leaving it unchanged." >&2
          fi
        fi
      ''
    );

    # Declaratively install the localMarketplaces plugins. Rather than shell
    # out to `claude plugin install` (which wants to modify settings.json —
    # futile when ccrender re-renders it from the Nix base at every
    # activation), we populate the runtime state by hand, per marketplace:
    #   - known_marketplaces.json: <name> → directory source at its store path
    #   - plugins/cache/<name>/<name>/<version>: symlink to the store path
    #   - installed_plugins.json: <name>@<name> entry pointing at the cache
    # Claude reads these on session start and sees each plugin as installed
    # and enabled (enablement is declared in settings.json). Idempotent:
    # re-running activation after a flake update rewrites the marketplace
    # path and the cache symlink to the new store path.
    activation.claudePluginInstall = lib.hm.dag.entryAfter ["claudeDirectoryPermissions"] (''
        set -euo pipefail

        NOW="$(date -u +%Y-%m-%dT%H:%M:%S.000Z)"
        mkdir -p "$HOME/.claude/plugins"
        KM="$HOME/.claude/plugins/known_marketplaces.json"
        INSTALLED="$HOME/.claude/plugins/installed_plugins.json"
        [ -f "$KM" ] || echo '{}' > "$KM"
        [ -f "$INSTALLED" ] || echo '{"version":2,"plugins":{}}' > "$INSTALLED"

        # Prune marketplaces this flake no longer declares. A directory source
        # in the Nix store whose name is not in localMarketplaces came from an
        # earlier generation: drop its known_marketplaces entry, its
        # <name>@<name> installed record, and its plugin cache. Only plain
        # names (no slash, no leading dot) qualify, so the rm below cannot
        # reach outside cache/.
        DECLARED=${lib.escapeShellArg (builtins.toJSON (map (m: m.name) localMarketplaces))}
        STALE=$(${pkgs.jq}/bin/jq -r --argjson declared "$DECLARED" '
          to_entries[]
          | select(.value.source.source == "directory")
          | select((.value.source.path // "") | startswith("/nix/store/"))
          | select(.key | test("^[A-Za-z0-9][A-Za-z0-9._-]*$"))
          | select(.key as $k | any($declared[]; . == $k) | not)
          | .key' "$KM")
        for STALE_NAME in $STALE; do
          ${pkgs.jq}/bin/jq --arg name "$STALE_NAME" 'del(.[$name])' "$KM" > "$KM.tmp" && mv "$KM.tmp" "$KM"
          ${pkgs.jq}/bin/jq --arg id "$STALE_NAME@$STALE_NAME" 'del(.plugins[$id])' "$INSTALLED" > "$INSTALLED.tmp" && mv "$INSTALLED.tmp" "$INSTALLED"
          rm -rf "$HOME/.claude/plugins/cache/$STALE_NAME"
        done
      ''
      + lib.concatMapStrings (m: ''

        NAME="${m.name}"
        SRC="${m.src}"
        VERSION=$(${pkgs.jq}/bin/jq -r .version "$SRC/.claude-plugin/plugin.json")
        CACHE_PARENT="$HOME/.claude/plugins/cache/$NAME/$NAME"
        CACHE_DIR="$CACHE_PARENT/$VERSION"

        # 1. known_marketplaces.json
        ${pkgs.jq}/bin/jq \
          --arg name "$NAME" \
          --arg path "$SRC" \
          --arg now "$NOW" \
          '.[$name] = {
            source: {source: "directory", path: $path},
            installLocation: $path,
            lastUpdated: $now
          }' "$KM" > "$KM.tmp" && mv "$KM.tmp" "$KM"

        # 2. plugin cache — symlink to the Nix store path. Replace any
        # existing dir or mismatched symlink so the cache always reflects
        # the current flake pin.
        mkdir -p "$CACHE_PARENT"
        if [ -L "$CACHE_DIR" ] || [ -e "$CACHE_DIR" ]; then
          rm -rf "$CACHE_DIR"
        fi
        ln -s "$SRC" "$CACHE_DIR"

        # 3. installed_plugins.json — record <name>@<name> pointing at the
        # cache symlink. Preserve installedAt if a prior entry exists;
        # always refresh lastUpdated, and gitCommitSha when the
        # marketplace comes from a git input.
        ${pkgs.jq}/bin/jq \
          --arg id "$NAME@$NAME" \
          --arg version "$VERSION" \
          --arg installPath "$CACHE_DIR" \
          --arg now "$NOW" \
          --argjson rev ${lib.escapeShellArg (builtins.toJSON m.rev)} \
          '.plugins[$id] = [{
            scope: "user",
            installPath: $installPath,
            version: $version,
            installedAt: (.plugins[$id][0].installedAt // $now),
            lastUpdated: $now
          } + (if $rev == null then {} else {gitCommitSha: $rev} end)]' \
          "$INSTALLED" > "$INSTALLED.tmp" && mv "$INSTALLED.tmp" "$INSTALLED"
      '')
      localMarketplaces);

    # Place a wrapper script at ~/.local/bin/claude that execs the Nix-patched binary.
    # This satisfies Claude's native installMethod check (file exists at expected path)
    # while ensuring the patchelf'd binary always runs. A regular file can't be silently
    # replaced by Claude's auto-updater (which uses ln -sf for symlinks).
    # Runs after plugin install since that step can trigger Claude's self-installer.
    activation.claudeNativeWrapper = lib.hm.dag.entryAfter ["claudePluginInstall"] ''
      set -euo pipefail
      rm -rf "$HOME/.local/share/claude/versions"
      rm -f "$HOME/.local/bin/claude"
      mkdir -p "$HOME/.local/bin"
      printf '#!/bin/sh\nexec %s "$@"\n' "${pkgs.claudeCodeCli}/bin/claude" > "$HOME/.local/bin/claude"
      chmod +x "$HOME/.local/bin/claude"
    '';
  };
}
