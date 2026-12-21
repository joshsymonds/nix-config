import { test, expect } from "claude-code/testing";

test("Steward receives the viewed agent and clears it on return", async ($, on) => {
  const agent = { id: "a", kind: "local_agent", model: "claude-opus-5-6", hasRow: true, taskStatus: "running" };
  const calls = [];
  on("session.id", () => ({ value: "session" }));
  on("clock.now", () => ({ value: 1000 }));
  on("agent.list", () => ({ value: [agent] }));
  on("process.run", (_, e) => {
    calls.push([e.argv, JSON.parse(e.init.stdin)]);
    return { value: { exitCode: 0, stdout: '{"id":"a","content":"Opus"}\n', stderr: "" } };
  });
  const site = { plugin: "steward-agents", surface: "terminal" };
  await $.ui.mount({ ...site, component: "AgentRow", props: { ...agent, columns: 80, rowIds: ["a"] } });
  for (const view of [{ agentId: "a" }, {}]) {
    await $.ui.mount({ ...site, component: "AbovePrompt", props: { view } });
  }
  expect(calls.map(([, input]) => input.tasks[0].focused)).toEqual([false, true, false]);
  expect(calls[0][0]).toEqual(["steward", "subagent-statusline"]);
  expect(calls[0][1].session_id).toBe("session");
  expect(calls[0][1].tasks[0].model).toBe(agent.model);
});
