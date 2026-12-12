{
  lib,
  buildGoModule,
  fetchFromGitHub,
  fetchurl,
}:
buildGoModule (finalAttrs: {
  pname = "cliproxyapi";
  version = "8.0.36";

  src = fetchFromGitHub {
    owner = "router-for-me";
    repo = "CLIProxyAPI";
    tag = "v${finalAttrs.version}";
    hash = "sha256-H2DO3Bz2RhNzk7SHAqN2V2YX3rAjSRdx9vQJJe5+ax8=";
  };

  # Built from source rather than the upstream release binary so this patch
  # can ride along. The Codex backend accepts service_tier=priority (Fast
  # mode) on HTTP POST /responses but serves it at the standard tier; only the
  # Responses websocket transport honors it, and upstream uses that transport
  # only when the downstream is a websocket too (router-for-me/CLIProxyAPI
  # #4586, closed as not planned). The patch routes a priority request —
  # patchbay's Claude-format `speed: fast`, which the Claude→Codex translator
  # already maps to priority, included — over the websocket executor from any
  # downstream, when the auth enables websockets. Carries its own tests.
  patches = [./priority-over-websocket.patch];

  # 8.0.36's embedded general catalog predates gpt-6.3-astra. Registration
  # runs before the asynchronous catalog refresh can be relied on. Embed the
  # same snapshot that Home Manager supplies to the refresher.
  passthru.modelCatalog = fetchurl {
    url = "https://raw.githubusercontent.com/router-for-me/models/b30df53b3983d148b88c6cd3e35437ba1f5ea1ee/models.json";
    hash = "sha256-0EpPZwG54/hRNR7wE+uQwbFaM16tKX4o1TJ+g70cxcg=";
  };
  postPatch = ''
    cp ${finalAttrs.passthru.modelCatalog} internal/registry/models/models.json
  '';

  vendorHash = "sha256-r3yWkdMcM40G9jV7MxW/qNv3E9WrHavFilW24quEf+8=";

  subPackages = ["cmd/server"];

  ldflags = [
    "-s"
    "-w"
    "-X main.Version=${finalAttrs.version}"
  ];

  # Exercise cold-start registration with no network or credential files.
  # The full upstream suite requires network access.
  checkPhase = ''
    runHook preCheck
    cp ${./catalog_test.go} sdk/cliproxy/pinned_catalog_test.go
    go test -v -run '^TestPinnedCodexCatalog$' ./sdk/cliproxy
    runHook postCheck
  '';

  postInstall = ''
    mv "$out/bin/server" "$out/bin/cli-proxy-api"
    install -Dm644 config.example.yaml "$out/share/doc/cliproxyapi/config.example.yaml"
  '';

  meta = {
    description = "Proxy that exposes CLI-agent subscriptions (ChatGPT Codex, Gemini, Claude) as OpenAI/Anthropic-compatible API endpoints";
    homepage = "https://github.com/router-for-me/CLIProxyAPI";
    changelog = "https://github.com/router-for-me/CLIProxyAPI/releases/tag/v${finalAttrs.version}";
    license = lib.licenses.mit;
    platforms = lib.platforms.unix;
    mainProgram = "cli-proxy-api";
  };
})
