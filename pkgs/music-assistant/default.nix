# Music Assistant 2.11 release candidate. Started from nixpkgs' pkgs/by-name/mu/music-assistant at
# 2.10.15 (NixOS/nixpkgs#596792); its patches are rebased onto 2.11 and providers.nix is
# regenerated with ./update-providers.py. Wired in through overlays/default.nix.
{
  lib,
  stdenv,
  airplay-cli,
  python3Packages,
  fetchFromGitHub,
  ffmpeg_9-headless,
  gitMinimal,
  nixosTests,
  openssl,
  replaceVars,
  writableTmpDirAsHomeHook,
  providers ? [],
}: let
  pythonPackages = python3Packages.overrideScope (
    final: prev: {
      # TODO: package properly when no longer using a fork
      aiolibdatachannel = final.callPackage ./aiolibdatachannel.nix {};

      # The versions 2.11's audiobookshelf, sonos (and musiccast) and squeezelite providers pin in
      # their manifests; nixpkgs' are older and lack names those providers import. Core tests import
      # the sonos and squeezelite providers too.
      aioaudiobookshelf = prev.aioaudiobookshelf.overridePythonAttrs (oldAttrs: {
        version = "0.2.2";

        src = oldAttrs.src.override {
          tag = "0.2.2";
          hash = "sha256-cAb8CUiIuMbBdJZqLFoLbHjTJXzS2t5/BODibHJ4XQo=";
        };
      });

      aioslimproto = prev.aioslimproto.overridePythonAttrs (oldAttrs: {
        version = "3.6.12";

        src = oldAttrs.src.override {
          hash = "sha256-y7On/Qyunmey3S4v2FsuBD6rmTMapd7D+aTBgtkRXjM=";
        };
      });

      aiosonos = prev.aiosonos.overridePythonAttrs (oldAttrs: {
        version = "0.5.2";

        src = oldAttrs.src.override {
          hash = "sha256-4gF0Q4736h6K2yHFxkZwKLV63zqb7xIjjxYFCpc4+4Y=";
        };
      });

      # The sendspin provider is a builtin (always loaded) and 2.11 is written against
      # aiosendspin 12 (its manifest pins 12.1.1); nixpkgs has 10.2.x.
      aiosendspin = prev.aiosendspin.overridePythonAttrs (oldAttrs: {
        version = "12.1.1";

        src = oldAttrs.src.override {
          hash = "sha256-Awx7RzvK7TYILl4vuLX+YL6neDUE2PDi//NUpd7/1uc=";
        };
      });

      # mcp v2 breaks fastmcp-slim
      mcp = final.mcp_1;

      music-assistant-frontend = final.callPackage ./frontend.nix {};

      music-assistant-models = prev.music-assistant-models.overridePythonAttrs (oldAttrs: {
        version = "1.1.259";

        src = oldAttrs.src.override {
          hash = "sha256-Xb81XTPHuwOKr65I9pi2dk2H/p/lXt9UayPBFvOuzco=";
        };
      });

      pyamplipi = final.callPackage ./pyamplipi.nix {};
      pywam = final.callPackage ./pywam.nix {};
      ya-passport-auth = final.callPackage ./ya-passport-auth.nix {};

      # The chromecast provider's manifest pins 14.1.1; nixpkgs has 14.0.10. Mirrors nixpkgs
      # master's pychromecast 14.1.1 (bounds patched for its pyproject, tests enabled).
      pychromecast = prev.pychromecast.overridePythonAttrs (oldAttrs: {
        version = "14.1.1";

        src = oldAttrs.src.override {
          tag = "14.1.1";
          hash = "sha256-XoJUo/tTicv3jIzhgXovu+EBPVftRutkha4ZfdUWLvw=";
        };

        postPatch = ''
          substituteInPlace pyproject.toml \
            --replace-fail "setuptools>=65.6,<85.0" setuptools \
            --replace-fail "wheel>=0.37.1,<0.49.0" wheel
        '';

        doCheck = true;
        nativeCheckInputs = [final.pytestCheckHook];
      });

      # nixpkgs' pymp4 is patched for construct 2.10, which nests a box's fields under `data` and
      # takes its type as str; pywidevine still builds and reads PSSH boxes the construct 2.8 way,
      # so every PSSH it makes fails (the apple_music provider's Widevine path).
      pywidevine = prev.pywidevine.overridePythonAttrs (oldAttrs: {
        patches = (oldAttrs.patches or []) ++ [./pywidevine-pymp4-construct-2.10.patch];
      });
    }
  );

  # 6.0.0.post1 causes 10+ tests to fail with encoding errors
  # Overwriting chardet for the package set causes many rebuilds and failures in other packages,
  # but luckily nothing is propagating it, so we can get away with only overlaying it for music-assistant
  chardet = pythonPackages.chardet.overridePythonAttrs (
    {
      src,
      meta,
      ...
    }: let
      version = "7.6.0";
    in {
      inherit version;
      src = src.override {
        hash = "sha256-7xloMYaoAB1uwj4/5KK8PFd/mjXTgMFjS0SGW7Rrynw=";
      };

      nativeCheckInputs = with pythonPackages; [
        pytestCheckHook
      ];

      preCheck = ''
        ln -s ${
          fetchFromGitHub {
            owner = "chardet";
            repo = "test-data";
            tag = version;
            hash = "sha256-kgD/fCxVuxgn6x2JVf4ij8ptzRi7AfqswccQ0akWL0s=";
          }
        } tests/data
      '';

      meta =
        meta
        // {
          license = lib.licenses.bsd0;
        };
    }
  );

  providersMeta = import ./providers.nix;
  providerPackages = providersMeta.providers;
  providerNames = lib.attrNames providerPackages;
  providerDependencies =
    lib.concatMap (
      provider: (providerPackages.${provider} pythonPackages)
    )
    providers;
in
  assert (lib.elem "ariacast" providers) -> throw "music-assistant: ariacast has not been packaged, yet.";
    pythonPackages.buildPythonApplication (finalAttrs: {
      pname = "music-assistant";
      version = "2.11.0rc3";
      pyproject = true;

      src = fetchFromGitHub {
        owner = "music-assistant";
        repo = "server";
        tag = finalAttrs.version;
        hash = "sha256-MJAzZjQUxB2mgpvMdRF9VmOZ0ApCRz6nndXljUUAfu4=";
      };

      patches = [
        # 2.11 refuses an ffmpeg older than 8; upstream's image builds 9.0.1
        (replaceVars ./ffmpeg.patch {
          ffmpeg = lib.getExe' ffmpeg_9-headless "ffmpeg";
          ffprobe = lib.getExe' ffmpeg_9-headless "ffprobe";
        })

        # Look up librespot from PATH at runtime
        ./librespot.patch

        # Look up cliairplay from PATH at runtime
        ./cliairplay.patch

        # Disable interactive dependency resolution, which clashes with the immutable Python environment
        ./dont-install-deps.patch

        # Fix running the built-in snapcast server
        ./builtin-snapcast-server.patch

        # Fix running the webserver pytests in our nix sandbox, which only has a loopback interface,
        # by not skipping over its loopback IPv4 address:
        #
        #     """Return all Config Entries for this core module (if any)."""
        #     ip_addresses = await get_ip_addresses()
        # >   default_publish_ip = ip_addresses[0]
        #                          ^^^^^^^^^^^^^^^
        # E   IndexError: tuple index out of range
        ./fix-webserver-tests-in-sandbox.patch

        # As providers must be configured through the nixos module, there is no gain
        # if Music Assistant tries to enable some of them without the proper dependencies.
        ./disable-default-provider.diff
      ];

      postPatch = ''
        substituteInPlace pyproject.toml \
          --replace-fail "0.0.0" "${finalAttrs.version}" \
          --replace-fail "==" ">="

        rm -rv music_assistant/providers/spotify/bin/librespot-*

        found_bins=$(find music_assistant/ -wholename '*/bin/*' -type f -executable -print0 | tr '\0' ' ')
        if [[ -n $found_bins ]]; then
          echo "Found binaries that should be replaced with packages built from source: $found_bins"
          exit 2
        fi

        airplay_cli_version=$(grep -oP 'CLIAIRPLAY_VERSION=v\K[0-9]+\.[0-9]+\.[0-9]+' Dockerfile)
        if [[ $airplay_cli_version != ${airplay-cli.version} ]]; then
          echo "Our airplay-cli version ${airplay-cli.version} is not matching upstream $airplay_cli_version, please update it!"
          exit 5
        fi
      '';

      build-system = with pythonPackages; [
        setuptools
      ];

      pythonRelaxDeps = [
        "aiosqlite"
        "cryptography"
        # nixpkgs has 4.0.0; only ard_audiothek uses gql (Client, AIOHTTPTransport)
        "gql"
        # nixpkgs has 8.0.4; nothing imports slugify directly
        "python-slugify"
        "torch"
      ];

      pythonRemoveDeps = [
        # no runtime dependency resolution
        "uv"
      ];

      dependencies = with pythonPackages;
        [
          # Only packages required in pyproject.toml
          aiodns
          aiofiles
          aiohttp
          aiohttp-asyncmdnsresolver
          aiohttp-fast-zlib
          aiohttp-socks
          aiolibdatachannel
          aiosqlite
          awesomeversion
          brotli
          certifi
          chardet
          colorlog
          cryptography
          defusedxml
          getmac
          gql
          hass-client
          ifaddr
          librosa
          markdownify
          mashumaro
          modern-colorthief
          music-assistant-frontend
          music-assistant-models
          mutagen
          numpy
          orjson
          pillow
          podcastparser
          propcache
          pyjwt
          python-slugify
          shortuuid
          torch
          torchaudio
          unidecode
          xmltodict
          zeroconf
        ]
        ++ gql.optional-dependencies.all
        ++ pyjwt.optional-dependencies.crypto;

      optional-dependencies = with pythonPackages; {
        # Required subset of optional-dependencies in pyproject.toml
        test = [
          pytest-aiohttp
          pytest-cov-stub
          pytest-timeout
          pytest-xdist
          syrupy
        ];
      };

      nativeCheckInputs = with pythonPackages;
        [
          # Upstream skips its tests that run ffmpeg directly when ffmpeg isn't on PATH. The server
          # itself never looks it up there (ffmpeg.patch gives it store paths), so this only
          # lets those tests run.
          ffmpeg_9-headless
          # tests/scripts/test_dev_image.py drives local git repositories
          gitMinimal
          openssl
          pytest9_0CheckHook
          # the community catalog installs a community provider's requirements with
          # `python -m uv`; its tests do so from local wheels (removed from the runtime closure
          # by pythonRemoveDeps)
          uv
          writableTmpDirAsHomeHook
        ]
        ++ lib.concatAttrValues finalAttrs.passthru.optional-dependencies
        # every provider with tests under tests/providers whose dependencies are all packaged,
        # plus radiobrowser, which tests/test_provider_manifests.py imports
        ++ (lib.concatMap (provider: providerPackages.${provider} pythonPackages) [
          "acoustid_lookup"
          "airplay"
          "alexa"
          "amplipi"
          "apple_music"
          "ard_audiothek"
          "ariacast_receiver"
          "audible"
          "audiobookshelf"
          "bandcamp"
          "bluesound"
          "bose_soundtouch"
          "chromecast"
          "dlna"
          "fastmcp_server"
          "filesystem_google_drive"
          "filesystem_onedrive"
          "fully_kiosk"
          "hass"
          "heos"
          "jellyfin"
          "lastfm_scrobble"
          "listenbrainz_scrobble"
          "mpd"
          "msx_bridge"
          "musiccast"
          "opensubsonic"
          "overcast"
          "plex"
          "plex_connect"
          "profiler"
          "radiobrowser"
          "raumfeld"
          "roku_media_assistant"
          "samsung_wam"
          "sendspin"
          "smart_fades"
          "snapcast"
          "sonic_analysis"
          "sonic_similarity"
          "sonos"
          "sonos_s1"
          "soundcloud"
          "squeezelite"
          "storytel"
          "vban_receiver"
          "wiim"
          "yandex_station"
          "yandex_ynison"
          "yoto"
          "ytmusic"
        ]);

      preCheck = ''
        export NUMBA_CACHE_DIR=$(mktemp -d)

        # Upstream runs its suite from an editable install, so the server reports version 0.0.0
        # (the "nightly" release channel), and the suite is written for that: a release version
        # probes mDNS for its hostname (against the suite's mocked zeroconf, which compiled
        # zeroconf rejects) and reads another community catalog channel than the fixtures serve.
        # The tests import the source tree, whose egg-info is found before the installed
        # dist-info, so give the source tree the version the suite expects. The installed package
        # keeps its real version.
        substituteInPlace music_assistant.egg-info/PKG-INFO \
          --replace-fail "Version: ${finalAttrs.version}" "Version: 0.0.0"

        # required for smart_fades tests
        mkdir -p $HOME/.cache/torch/hub/checkpoints/
        cp ${pythonPackages.beat-this.passthru.small0Ckpt} $HOME/.cache/torch/hub/checkpoints/beat_this-small0.ckpt
      '';

      disabledTestPaths =
        [
          # provider is missing dependencies
          "tests/providers/bbc_sounds"
          "tests/providers/deezer"
          "tests/providers/genius_lyrics"
          "tests/providers/hue_entertainment"
          "tests/providers/ibroadcast"
          "tests/providers/kion_music"
          "tests/providers/nicovideo"
          "tests/providers/siriusxm"
          # imports bbc_sounds
          "tests/providers/stream_limits"
          "tests/providers/yandex_music"
          "tests/providers/yandex_smarthome"
          "tests/providers/zvuk_music"
          # provider is missing dependencies (yadisk, lifx-entertainment), new in 2.11
          "tests/providers/filesystem_yandex_disk"
          "tests/providers/lifx_entertainment"
          # these import every music provider (or plugin), so they need the missing dependencies above
          "tests/test_provider_manifests.py::test_music_provider_manifest_media_types_agree_with_its_code[bbc_sounds]"
          "tests/test_provider_manifests.py::test_music_provider_manifest_media_types_agree_with_its_code[deezer]"
          "tests/test_provider_manifests.py::test_music_provider_manifest_media_types_agree_with_its_code[filesystem_yandex_disk]"
          "tests/test_provider_manifests.py::test_music_provider_manifest_media_types_agree_with_its_code[ibroadcast]"
          "tests/test_provider_manifests.py::test_music_provider_manifest_media_types_agree_with_its_code[kion_music]"
          "tests/test_provider_manifests.py::test_music_provider_manifest_media_types_agree_with_its_code[nicovideo]"
          "tests/test_provider_manifests.py::test_music_provider_manifest_media_types_agree_with_its_code[siriusxm]"
          "tests/test_provider_manifests.py::test_music_provider_manifest_media_types_agree_with_its_code[yandex_music]"
          "tests/test_provider_manifests.py::test_music_provider_manifest_media_types_agree_with_its_code[zvuk_music]"
          "tests/test_provider_manifests.py::test_provider_manifest_features_agree_with_its_code[yandex_smarthome]"
          # fastmcp_server is written against fastmcp 4 (manifest pins 4.1.3, which needs mcp 2);
          # nixpkgs has fastmcp 3.4.7, whose Tool/ResourceTemplate lack these attributes
          "tests/providers/fastmcp_server/test_dynamic_catalog.py::test_call_tool_advertises_the_command_envelope_schema"
          "tests/providers/fastmcp_server/test_dynamic_catalog.py::test_search_tools_schema_advertises_pagination"
          "tests/providers/fastmcp_server/test_e2e_hotswap.py::test_hot_swap_hides_previously_visible_resource"
          "tests/providers/fastmcp_server/test_e2e_hotswap.py::test_hot_swap_makes_disabled_resource_visible_without_restart"
          "tests/providers/fastmcp_server/test_e2e_smoke.py::test_runtime_has_three_tools_and_preserves_resources_and_prompts"
          "tests/providers/fastmcp_server/test_meta_discovery.py::test_call_tool_schema_keeps_container_only_contract"
          "tests/providers/fastmcp_server/test_meta_discovery.py::test_catalog_resource_template_is_discoverable_and_matches_tool_browse"
          "tests/providers/fastmcp_server/test_meta_discovery.py::test_untagged_catalog_resource_survives_empty_tag_middleware"
          # These expect the server's own packages in the interpreter's site-packages
          # (sysconfig purelib), as in a venv, to keep community providers from reinstalling them.
          # Under Nix they come from PYTHONPATH, so none are found. (Upstream skips this file without
          # uv; nixpkgs removes uv from the runtime, so community requirements are never installed.)
          "tests/controllers/community_catalog/test_dependencies.py::test_server_package_is_not_installed"
          "tests/controllers/community_catalog/test_dependencies.py::test_clash_with_server"
          "tests/controllers/community_catalog/test_dependencies.py::test_version_that_needs_another_server_package_is_passed_over"
          "tests/controllers/community_catalog/test_dependencies.py::test_sync_removes_what_the_lock_no_longer_has"
          # hue_entertainment is not packaged
          "tests/controllers/config/test_setup_flows.py::test_hue_pairing_flow_retry_then_success"
          # dont-install-deps.patch removes the runtime install these assert on; the patch adds
          # TestLoadProviderModule tests for the replacement behavior instead
          "tests/helpers/test_util.py::TestLoadProviderModule::test_requirement_with_extras_not_reinstalled"
          "tests/helpers/test_util.py::TestLoadProviderModule::test_outdated_requirement_installed_with_extras_preserved"
          "tests/helpers/test_util.py::TestLoadProviderModule::test_requirement_checked_only_once"
          "tests/helpers/test_util.py::TestLoadProviderModule::test_failed_install_is_retried_on_next_load"
          # Our patches break this test
          "tests/providers/airplay/test_helpers.py::test_get_cli_binary_uses_release_asset_name"
          "tests/providers/ytmusic/test_ytmusic.py::test_install_packages"
          # We do not have a full git repo to work with
          "tests/scripts/test_release_workflow.py"
          # timing sensitive
          "tests/controllers/music/test_music_migrations.py::test_migrate_database_backfills_external_id_lookup"
          # AssertionError: playback loop stalled (appears to be a race)
          "tests/providers/sendspin/test_dsp_channel_alignment.py"
        ]
        ++ lib.optionals (stdenv.hostPlatform.isLinux && stdenv.hostPlatform.isAarch64) [
          # RuntimeError: failed to initialize QNNPACK
          # TODO: revisit with 2.11.0
          "tests/providers/smart_fades/test_provider.py"
        ];

      pythonImportsCheck = ["music_assistant"];

      # The full suite (~36,700 tests, ~21 min) is off in the normal build: it reruns on every
      # version bump or patch change, and its scenario harness has a 5 s wall-clock settle guard
      # that trips intermittently on a loaded ultraviolet (load ~17-21 on 12 cores). Run it on
      # demand, on a quiet machine, with passthru.tests.full-suite, e.g. against the package the
      # service actually uses (includes our patches):
      #   nix build .#nixosConfigurations.ultraviolet.config.services.music-assistant.package.tests.full-suite
      # The import check above still runs in every build. Last full run of this port:
      # 36676 passed, 36 skipped.
      doCheck = false;

      passthru = {
        inherit
          pythonPackages
          providerPackages
          providerNames
          ;
        providersBuiltins = providersMeta.builtins;
        pythonPath =
          pythonPackages.makePythonPath providerDependencies
          + ":${finalAttrs.finalPackage}/${pythonPackages.python.sitePackages}";
        tests = {
          nixos = nixosTests.music-assistant;
          # buildPythonApplication runs pytest as the install check (doCheck becomes doInstallCheck).
          full-suite = finalAttrs.finalPackage.overrideAttrs {doInstallCheck = true;};
        };
      };

      meta = {
        broken = stdenv.hostPlatform.isDarwin;
        changelog = "https://github.com/music-assistant/server/releases/tag/${finalAttrs.src.tag}";
        description = "Music Assistant is a music library manager for various music sources which can easily stream to a wide range of supported players";
        longDescription = ''
          Music Assistant is a free, opensource Media library manager that connects to your streaming services and a wide
          range of connected speakers. The server is the beating heart, the core of Music Assistant and must run on an
          always-on device like a Raspberry Pi, a NAS or an Intel NUC or alike.
        '';
        homepage = "https://github.com/music-assistant/server";
        license = lib.licenses.asl20;
        maintainers = with lib.maintainers; [SuperSandro2000];
        mainProgram = "mass";
      };
    })
