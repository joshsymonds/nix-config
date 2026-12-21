// Claude Code 2.1.354 exposes the viewed transcript on AbovePrompt, not
// AgentRow. Steward accepts the whole roster and writes the focused model
// for the main status line as part of rendering it.
let focused, columns, lastInput, lastUpdate = 0;
let pending = Promise.resolve(new Map());

async function rows($) {
  const agents = await $.agent.list();
  const tasks = agents.filter(a => a.hasRow || a.id === focused).map(a => ({
    id: a.id, type: a.kind, name: a.name, status: a.taskStatus,
    label: a.label, description: a.description, cwd: a.cwd,
    model: a.model, effort: a.effort, contextWindowSize: a.contextWindowSize,
    tokenCount: a.tokenCount, focused: a.id === focused,
  }));
  if (!tasks.length && !lastInput) return new Map();
  const stdin = JSON.stringify({ session_id: await $.session.id(), columns, tasks });
  const now = await $.clock.now();
  // One invocation for all rows. Refresh idle agents before Steward's
  // 30-second cache expires. Serialize writes across focus changes.
  if (stdin === lastInput && now - lastUpdate < 15000) return pending;
  lastInput = tasks.length ? stdin : undefined;
  lastUpdate = now;
  pending = pending.then(async () => {
    const { stdout, exitCode } = await $.process.run(["steward", "subagent-statusline"], { stdin });
    const result = new Map();
    if (exitCode === 0) {
      for (const line of stdout.trim().split("\n").filter(Boolean)) {
        const { id, content } = JSON.parse(line);
        result.set(id, content);
      }
    }
    return result;
  }).catch(() => new Map());
  return pending;
}

export function register(on) {
  on("ui.render", { component: "AbovePrompt", surface: "terminal" }, async ($, e, next) => {
    if (focused !== e.props.view?.agentId) {
      focused = e.props.view?.agentId;
      await rows($);
    }
    return next(e);
  });

  on("ui.render", { component: "AgentRow", surface: "terminal" }, async ($, e, next) => {
    columns = e.props.columns;
    const body = (await rows($)).get(e.props.id);
    return body ? next({ ...e, props: { ...e.props, body } }) : next(e);
  });

  // The last row disappearing does not itself issue an AgentRow event.
  on("ui.render", { component: "StatusLine", surface: "terminal" }, async ($, e, next) => {
    if (lastInput) await rows($);
    return next(e);
  });
}
