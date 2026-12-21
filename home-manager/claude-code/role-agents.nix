# The model-profile data for role agents: which non-Claude model profiles exist,
# what each one is named, and how it is rendered as a Claude Code subagent (and
# as its Pi twin).
#
# Imported by home-manager/claude-code/default.nix (which installs the agents),
# by home-manager/pi/default.nix (which installs the Pi twins), and by
# tests/role-agents.nix (which checks the rendered output). Nothing here reads
# `config`, so the check can import it without evaluating a host.
{
  lib,
  pkgs,
  orchestratorProcessExtension ? "${import ../pi/tool-packages {inherit lib pkgs;}}/orchestrator-processes/index.ts",
}: rec {
  # ── Profile agents ─────────────────────────────────────────────────────────
  # The model profiles ship as Claude Code SUBAGENT DEFINITIONS, not as model
  # parameters. The Agent tool's `model:` argument is enum-locked
  # (sonnet/opus/haiku/fable/inherit), so a profile's model and effort reach
  # the wire only through a subagent's frontmatter. The dispatcher dispatches a
  # profile by subagent_type and passes the real contract by path in the
  # prompt, so these bodies stay deliberately generic and minimal.
  #
  # A profile runs its Claude model when set, otherwise its gateway route.
  # Pi always uses the route's upstream model. chatgpt-models.nix owns the
  # routes and their speeds; only fast seats need Pi's codex-fast extension.
  roleProfiles = {
    astra-low = {
      route = "chatgpt/astra";
      effort = "low";
    };
    astra-medium = {
      route = "chatgpt/astra";
      effort = "medium";
    };
    astra-high = {
      route = "chatgpt/astra";
      effort = "high";
    };
    # Implementer entry profile: Haiku 5.5 at medium effort on Claude Code,
    # Luna at medium effort on Pi. Tiltyard's Haiku screen (2026-10-07,
    # ops/haiku55-screen, the same 56 scenarios x 2) measured Haiku first-try
    # green flat at 62-66% from low to xhigh effort, level with Sonnet 5.5
    # high's 66%; with one resumed retry, Haiku medium reached 92% against
    # Sonnet's 98%, at roughly a fifth to an eighth of the list cost per green.
    # Medium matched high's green rate at half the cost and wall time.
    "haiku-medium" = {
      claudeModel = "claude-haiku-5-5";
      route = "chatgpt/luna";
      effort = "medium";
    };
    # Scout profile: Haiku 5.5 at high effort, the setting the reviewer
    # corpus graded (0.810 against a 0.806 bar; Sonnet 5.5 high 0.922).
    "haiku-high" = {
      claudeModel = "claude-haiku-5-5";
      route = "chatgpt/luna";
      effort = "high";
    };
    # Sonnet 5.6 at high effort on Claude Code, Luna at high effort on Pi.
    # Tiltyard's Sonnet screen (2026-10-05,
    # ops/sonnet55-screen, the 56 audited scenarios x 2 of the GPT-6 screen)
    # measured Sonnet 5.5 high at 66% green on the first attempt, against
    # 62% for gpt-6-luna high and 66% for gpt-6-sol low, with a 75 s median
    # cell. It stopped on 6 of 8 under-specified probes where Luna stopped on
    # none, and never blocked a real task. It replaced Luna on Claude Code
    # when the Codex allowance stopped covering Luna's load, and was the
    # implementer and scout entry until Haiku 5.5; finding-verifier and the
    # reviewers still enter here.
    "sonnet-high" = {
      claudeModel = "claude-sonnet-5-6";
      route = "chatgpt/luna";
      effort = "high";
    };
    # Test-runner profile: Sonnet 5.6 at low effort on Claude Code, Luna at
    # low effort on Pi.
    "sonnet-low" = {
      claudeModel = "claude-sonnet-5-6";
      route = "chatgpt/luna";
      effort = "low";
    };
    # Orchestrator profile: Opus 5.6 at high effort on Claude Code, Sol at high
    # effort on Pi. Tiltyard's 2.7 comparison (47 items, 3 replicates)
    # scored Opus 5.5 0.907-0.909 against Sol's 0.927-0.935, a difference not
    # significant at n=47.
    "opus-high" = {
      claudeModel = "claude-opus-5-6";
      route = "chatgpt/sol";
      effort = "high";
    };
    # Asset implementer profile: Opus 5.6 at xhigh effort on Claude Code, Sol
    # at xhigh effort on Pi. Common Frame's bpy modelling is visual work where
    # builders report Opus well ahead of Sonnet, and opus-high's writing agent
    # is the Orchestrator variant, so a modelling leaf needs its own profile.
    "opus-xhigh" = {
      claudeModel = "claude-opus-5-6";
      route = "chatgpt/sol";
      effort = "xhigh";
    };
    # Steelman profile: Fable 5.2 on Claude Code, Astra on Pi. Fable is
    # reserved for this role alone (its weekly sub-limit is small).
    "fable-high" = {
      claudeModel = "claude-fable-5-2";
      route = "chatgpt/astra";
      effort = "high";
    };
  };

  # Route key -> the Seat's upstream identity (model id, optional speed),
  # owned by the patchbay module. The model id labels the Claude Code agent
  # and names the Pi twin's provider model, so a profile never hardcodes a model
  # generation; the speed decides whether the Pi twin loads the fast
  # extension.
  chatgptModels = import ../patchbay/chatgpt-models.nix;
  routeModel = route: chatgptModels.${route}.model;
  routeFast = route: chatgptModels.${route} ? speed;

  # The Pi-side counterpart of a fast Seat: a before_provider_request hook
  # that asks the openai-codex provider for the priority tier. Referenced by
  # store path from the profile frontmatter, so only fast profiles ever load it.
  codexFastExtension = ../pi/codex-fast.ts;

  # The tools a leaf never needs: a leaf returns its result to the agent that
  # dispatched it and nothing else. With these present, workers messaged the
  # Director (`main`/`team-lead`) instead of returning, stopped other tasks,
  # and loaded skills — including the dispatcher's own orchestration stages — on
  # every dispatch (mentat session b9a95fb7, 2026-09-25..29: ~520 worker
  # SendMessages to the Director, 258 Skill loads). The rest reach outside the
  # dispatch: phone notifications, cloud routines, scheduled prompts, design
  # projects, and host-rendered findings that would bypass the dispatcher.
  # Every profile except the Orchestrator's is a leaf.
  # A leaf keeps its editing tools and loses only these.
  leafDenylist = ["Agent" "SendMessage" "ListAgents" "TaskStop" "Skill" "EnterWorktree" "ExitWorktree" "PushNotification" "RemoteTrigger" "CronCreate" "CronDelete" "CronList" "DesignSync" "ReportFindings"];

  # The Orchestrator's profile is the one Claude Code profile that
  # dispatches and stops children. It sends no messages (see its directive).
  orchestratorProfile = "opus-high";
  orchestratorAgentDeny = ["SendMessage" "ListAgents"];

  # The Director spawns the Orchestrator as a named teammate, so its final
  # message is already delivered to the Director when it finishes. Mid-effort
  # messages each wake the Director on its full context (379 of them in the
  # session cited above).
  #
  # Claude Code routes a resumed child's reply to the session lead, not to the
  # teammate that resumed it: a probe on 2026-09-29 sent a finished luna-low
  # child a continuation from a sol-high teammate, and the reply arrived only
  # at the Director. So the same-thread continuation is performed here as
  # a fresh dispatch into the same workspace, and SendMessage is never used.
  orchestratorDirective = [
    "You are an Orchestrator. Follow the contract and effort brief given in your prompt exactly."
    ""
    "Your final message is your report, and it reaches the Director when you finish."
    "Each child you dispatch with the Agent tool returns its result to you. A"
    "resumed child would reply to the Director instead of you, so perform a"
    "same-thread continuation as a fresh dispatch to the same profile and"
    "workspace, carrying the complete brief, the child's prior report, and the"
    "failing output. It counts as the continuation attempt, not a new one."
  ];

  # Orrery dispatches its own work. All its profiles are leaves, even the
  # one that delegates when called from an interactive Claude Code session.
  profileAgentParts = profile: let
    spec = roleProfiles.${profile};
  in {
    inherit (spec) effort;
    # Keep [1m] for older fleet clients during rollout. 2.1.354 also accepts
    # it on native 1M models. The compaction setting is independent.
    model =
      if spec ? claudeModel
      then "${spec.claudeModel}[1m]"
      else spec.route;
    description = spec.claudeModel or spec.route;
    deny = leafDenylist;
    body = ["You are a model-profile agent. Follow the contract and brief given in your prompt exactly."];
  };

  # The description is quoted because it contains a colon; an unquoted YAML
  # plain scalar cannot carry ": ".
  mkProfileAgent = profile: let
    parts =
      profileAgentParts profile
      // lib.optionalAttrs (profile == orchestratorProfile) {
        deny = orchestratorAgentDeny;
        body = orchestratorDirective;
      };
  in
    pkgs.writeText "role-agent-${profile}.md" (lib.concatStringsSep "\n" (
      [
        "---"
        "name: ${profile}"
        ''description: "Model profile: ${parts.description} at ${parts.effort} effort via patchbay"''
        "model: ${parts.model}"
        "effort: ${parts.effort}"
        "disallowedTools: ${lib.concatStringsSep ", " parts.deny}"
        "---"
        ""
      ]
      ++ parts.body
      ++ [""]
    ));

  # The Orrery controller selects the native harness and upstream model together.
  # Codex has no Claude plugin tools and Orrery disables subagents at launch.
  mkProfileRole = profile: let
    parts = profileAgentParts profile;
    native = lib.hasPrefix "chatgpt/" parts.model;
  in {
    harness =
      if native
      then "codex"
      else "claude";
    model =
      if native
      then routeModel parts.model
      else parts.model;
    inherit (parts) effort;
    prompt = lib.concatStringsSep "\n" parts.body;
    tools.deny =
      if native
      then ["Agent" "Task"]
      else parts.deny;
  };

  # Every profile agent as an Orrery role keyed by agent name.
  profileRoles = lib.genAttrs (lib.attrNames roleProfiles) mkProfileRole;

  # Every profile agent, as linkFarm entries.
  profileAgentEntries = map (profile: {
    name = "${profile}.md";
    path = mkProfileAgent profile;
  }) (lib.attrNames roleProfiles);

  # ── Pi twins of the Orchestrator's children ────────────────────────────────
  # The agents a Pi Orchestrator may dispatch: each role's profile. Nested
  # dispatch is opt-in independently of extension loading, and it reaches
  # exactly these targets, not arbitrary agents.
  piOrchestratorChildren = [
    "fable-high"
    "haiku-high"
    "haiku-medium"
    "opus-high"
    "sonnet-high"
    "sonnet-low"
  ];

  # pi-subagents uses Pi frontmatter rather than Claude's patchbay fields.
  # Leaf agents keep extensions off except the fast-tier hook. Orchestrators
  # need task-state and process tools as well as ownership-scoped nested Agent;
  # do not expose pi-tasks' separate RPC dispatch/control tools. Skills remain
  # explicit contract-path loads.
  mkPiProfileAgent = profile: let
    inherit (roleProfiles.${profile}) route effort;
    model = "openai-codex/${routeModel route}";
    fast = routeFast route;
    orchestrator = profile == orchestratorProfile;
  in
    pkgs.writeText "pi-role-agent-${profile}.md" (lib.concatStringsSep "\n" (
      [
        "---"
        "name: ${profile}"
        ''description: "Model profile: ${model} at ${effort} thinking${lib.optionalString fast ", fast tier"}"''
        "model: ${model}"
        "thinking: ${effort}"
        ''tools: "${
            if orchestrator
            then "*, ext:pi-tasks/TaskCreate, ext:pi-tasks/TaskGet, ext:pi-tasks/TaskList, ext:pi-tasks/TaskUpdate, ext:pi-processes"
            else "*"
          }"''
        (
          if orchestrator
          then ''extensions: ["pi-tasks", "${orchestratorProcessExtension}"]''
          else if fast
          then ''extensions: ["${codexFastExtension}"]''
          else "extensions: false"
        )
        "skills: false"
      ]
      ++ lib.optional orchestrator ''allowed_subagents: "${lib.concatStringsSep ", " piOrchestratorChildren}"''
      ++ [
        "---"
        ""
      ]
      ++ (
        if orchestrator
        then [
          "You are an Orchestrator. Follow the contract and phase brief exactly."
          "Dispatch children with run_in_background: true and record the returned IDs."
          "Join them with get_subagent_result(wait: true) before returning your report."
          "Nested children do not notify you; completing your run stops them."
          "For commands, use process start with turn notifications for results you need."
          "After starting a process, end your turn to yield; the harness keeps this run"
          "open until a native turn notification resumes you or all owned work ends."
          "Use notify.logMatches for readiness; context/ignore do not request a turn."
          "Never sleep, poll, or dispatch a model just to wait. Stop owned servers"
          "when finished, join nested children, then return your final report."
          "Use the scoped Agent tools, never shell-launched models or a parent proxy."
        ]
        else ["You are a model-profile agent. Follow the contract and brief given in your prompt exactly."]
      )
      ++ [""]
    ));

  piProfileAgentEntries = map (profile: {
    name = "${profile}.md";
    path = mkPiProfileAgent profile;
  }) (lib.attrNames roleProfiles);
}
