// Behavior test for plugins/local-llm-routing.js: load the plugin with a fake
// OpenCode context, then replay the registered transforms and hooks against fake
// registries that follow the v2 editors. Needs node. The last tests also run the
// real nix evaluator, so they need nix and are skipped without it.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const pluginPath = path.join(root, "plugins", "local-llm-routing.js");
const plugin = (await import(pluginPath)).default;
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "llm-routing-test-"));
process.on("exit", () => fs.rmSync(tmp, { recursive: true, force: true }));

const ENV_KEYS = ["OPENCODE_LOCAL_LLM_PROFILE", "OPENCODE_LOCAL_CONFIG", "OPENCODE_LOCAL_PROFILE_EVALUATOR", "OPENCODE_NIX"];
const saved = Object.fromEntries(ENV_KEYS.map((key) => [key, process.env[key]]));
const resetEnv = () => ENV_KEYS.forEach((key) => (saved[key] === undefined ? delete process.env[key] : (process.env[key] = saved[key])));

// A fake context that records what the plugin registers. `recorded.agent` holds
// the active agent transforms in registration order, as v2 replays them, and
// `emit` publishes an "agent.updated" event on the stream the plugin watches.
function makeContext() {
  const recorded = { agent: [], context: [], model: [], subscriptions: 0, registrations: 0 };
  const events = [];
  let wake;
  const ctx = {
    recorded,
    agent: {
      transform: async (callback) => {
        recorded.registrations += 1;
        recorded.agent.push(callback);
        return {
          dispose: () => {
            const index = recorded.agent.indexOf(callback);
            if (index >= 0) recorded.agent.splice(index, 1);
          },
        };
      },
    },
    event: {
      subscribe: async function* ({ signal } = {}) {
        recorded.subscriptions += 1;
        while (!signal?.aborted) {
          if (events.length > 0) {
            yield events.shift();
            continue;
          }
          await new Promise((resolve) => {
            wake = resolve;
            signal?.addEventListener("abort", resolve, { once: true });
          });
        }
      },
    },
    session: { hook: async (name, callback) => (name === "context" ? recorded.context : []).push(callback) },
    model: { transform: async (callback) => recorded.model.push(callback) },
  };
  recorded.ctx = ctx;
  recorded.emit = () => {
    events.push({ type: "agent.updated" });
    wake?.();
  };
  recorded.settle = () => new Promise((resolve) => setTimeout(resolve, 30));
  // Replay every active transform, in order, onto a fresh agent registry.
  recorded.replay = (agents) => {
    for (const callback of [...recorded.agent]) callback(agentEditor(agents));
  };
  return ctx;
}

// The v2 agent editor: update creates a default agent when the id is unknown.
function agentEditor(agents) {
  return {
    get: (id) => agents.get(id),
    update: (id, callback) => {
      const agent = agents.get(id) ?? { id, mode: "primary", permissions: ["default"], request: { settings: {}, headers: {}, body: {} } };
      if (!agents.has(id)) agents.set(id, agent);
      callback(agent);
      agent.id = id;
    },
  };
}

// The v2 model editor: only an active provider can be edited, and update clones.
function modelEditor(providers) {
  return {
    list: (providerID) => [...(providers.get(providerID)?.values() ?? [])].map((model) => structuredClone(model)),
    update: (providerID, modelID, callback) => {
      const models = providers.get(providerID);
      if (!models) return;
      const model = structuredClone(models.get(modelID) ?? { id: modelID, limit: { context: 200000, output: 32000 } });
      callback(model);
      model.id = modelID;
      models.set(modelID, model);
    },
  };
}

async function load(profile, adjust = () => {}) {
  const file = path.join(tmp, `profile-${Math.random().toString(36).slice(2)}.json`);
  if (profile !== undefined) fs.writeFileSync(file, JSON.stringify(profile));
  process.env.OPENCODE_LOCAL_LLM_PROFILE = file;
  const ctx = makeContext();
  adjust(ctx);
  ctx.recorded.stop = await plugin.setup(ctx);
  return ctx.recorded;
}

// The agents v2 has registered before any plugin transform runs.
/** @returns {Map<string, any>} */
const seed = () =>
  new Map([
    ["build", { id: "build", mode: "primary", permissions: ["build-permission"] }],
    ["plan", { id: "plan", mode: "primary", permissions: ["plan-permission"] }],
  ]);

// What the configuration does once every plugin's setup has returned: it sets the
// plan model from opencode.jsonc and adds the agents from the agent files.
const configTransform = (editor) => {
  editor.update("plan", (agent) => {
    agent.model = { providerID: "github-copilot", id: "gpt-5.6-sol", variant: "medium" };
  });
  if (!editor.get("worker")) {
    editor.update("worker", (agent) => {
      agent.mode = "subagent";
      agent.permissions = ["config-permission"];
    });
  }
};

// Run `fn` with console.error captured.
async function captureErrors(fn) {
  const original = console.error;
  const messages = [];
  console.error = (...args) => messages.push(args.map(String).join(" "));
  try {
    await fn();
  } finally {
    console.error = original;
  }
  return messages;
}

const configured = () =>
  new Map([
    ["build", { id: "build", mode: "primary", permissions: ["build-permission"] }],
    ["plan", { id: "plan", mode: "primary", permissions: ["plan-permission"], model: { providerID: "github-copilot", id: "gpt-5.6-sol", variant: "medium" } }],
    ["worker", { id: "worker", mode: "subagent", permissions: ["worker-permission"], model: { providerID: "github-copilot", id: "old", variant: "high" } }],
  ]);

let count = 0;
const test = async (name, fn) => {
  try {
    await fn();
  } finally {
    resetEnv();
  }
  count += 1;
  console.log(`ok - ${name}`);
};

await test("the plugin is a plain definition with an id and a setup function", () => {
  assert.equal(typeof plugin.id, "string");
  assert.ok(plugin.id.length > 0);
  assert.equal(typeof plugin.setup, "function");
});

await test("a missing profile registers nothing", async () => {
  const recorded = await load(undefined);
  assert.deepEqual([recorded.agent, recorded.context, recorded.model, recorded.registrations], [[], [], [], 0]);
});

await test("an empty profile registers nothing", async () => {
  const recorded = await load({});
  assert.deepEqual([recorded.agent, recorded.context, recorded.model, recorded.registrations], [[], [], [], 0]);
});

await test("agents get their model, and the built-in agents keep their static variant", async () => {
  const recorded = await load({
    builtInAgents: { build: { model: "ollama/qwen3-coder:30b", reasoningEffort: "high" }, plan: { model: "github-copilot/gpt-5.6-terra", reasoningEffort: "xhigh" } },
    agents: { worker: { model: "github-copilot/gpt-5.6-luna", reasoningEffort: "medium", variant: null, temperature: null, top_p: null } },
  });
  const agents = configured();
  recorded.agent[0](agentEditor(agents));
  assert.deepEqual(agents.get("build").model, { providerID: "ollama", id: "qwen3-coder:30b" });
  assert.deepEqual(agents.get("plan").model, { providerID: "github-copilot", id: "gpt-5.6-terra", variant: "medium" });
  // A null variant in the profile removes the agent's own variant.
  assert.deepEqual(agents.get("worker").model, { providerID: "github-copilot", id: "gpt-5.6-luna" });
});

await test("a profile variant sets or keeps the variant, and a null model removes the model", async () => {
  const recorded = await load({
    agents: {
      worker: { variant: "xhigh" },
      build: { model: null },
      plan: { model: "github-copilot/other", variant: "low" },
    },
  });
  const agents = configured();
  recorded.agent[0](agentEditor(agents));
  assert.deepEqual(agents.get("worker").model, { providerID: "github-copilot", id: "old", variant: "xhigh" });
  assert.equal("model" in agents.get("build"), false);
  assert.deepEqual(agents.get("plan").model, { providerID: "github-copilot", id: "other", variant: "low" });
});

await test("a variant without a model is ignored", async () => {
  const recorded = await load({ agents: { build: { variant: "high" } } });
  const agents = configured();
  recorded.agent[0](agentEditor(agents));
  assert.equal("model" in agents.get("build"), false);
});

await test("an agent that does not exist is never created", async () => {
  const recorded = await load({ agents: { ghost: { model: "github-copilot/x", reasoningEffort: "low" } } });
  const agents = configured();
  recorded.agent[0](agentEditor(agents));
  assert.equal(agents.has("ghost"), false);
});

const ORDER_PROFILE = {
  builtInAgents: { plan: { model: "github-copilot/gpt-5.6-terra", reasoningEffort: "xhigh" } },
  agents: { worker: { model: "github-copilot/gpt-5.6-luna", variant: null } },
};

await test("registered only in setup, the overlay loses to the configuration (the hazard)", async () => {
  const recorded = await load(ORDER_PROFILE);
  await recorded.ctx.agent.transform(configTransform);
  const agents = seed();
  recorded.replay(agents);
  // The configuration ran after the overlay: its plan model wins, and the agent
  // it adds was not there for the overlay to update.
  assert.equal(agents.get("plan").model.id, "gpt-5.6-sol");
  assert.equal("model" in agents.get("worker"), false);
});

await test("an agent update registers the overlay again, after the configuration's transform", async () => {
  const recorded = await load(ORDER_PROFILE);
  await recorded.ctx.agent.transform(configTransform);
  recorded.emit();
  await recorded.settle();
  const agents = seed();
  recorded.replay(agents);
  // The profile's plan model wins and keeps the configured variant.
  assert.deepEqual(agents.get("plan").model, { providerID: "github-copilot", id: "gpt-5.6-terra", variant: "medium" });
  // The agent the configuration added is updated and keeps its permissions.
  assert.deepEqual(agents.get("worker").model, { providerID: "github-copilot", id: "gpt-5.6-luna" });
  assert.deepEqual(agents.get("worker").permissions, ["config-permission"]);
});

await test("registering again drops the old registration and keeps one overlay", async () => {
  const recorded = await load(ORDER_PROFILE);
  await recorded.ctx.agent.transform(configTransform);
  // The plugin registers the same function each time, so position is the evidence.
  const overlay = recorded.agent[0];
  assert.notEqual(overlay, configTransform);
  assert.equal(recorded.agent.length, 2);
  recorded.emit();
  await recorded.settle();
  assert.equal(recorded.agent.length, 2);
  assert.equal(recorded.agent[0], configTransform);
  assert.equal(recorded.agent[1], overlay);
});

await test("a configuration reload is followed by another registration", async () => {
  const recorded = await load(ORDER_PROFILE);
  const config = await recorded.ctx.agent.transform(configTransform);
  recorded.emit();
  await recorded.settle();
  // A reload replaces the configuration's transform, which lands after the overlay.
  config.dispose();
  await recorded.ctx.agent.transform(configTransform);
  assert.equal(recorded.agent.at(-1), configTransform);
  recorded.emit();
  await recorded.settle();
  assert.notEqual(recorded.agent.at(-1), configTransform);
  const agents = seed();
  recorded.replay(agents);
  assert.equal(agents.get("plan").model.id, "gpt-5.6-terra");
});

await test("a burst of agent updates stops the re-registration", async () => {
  const messages = await captureErrors(async () => {
    const recorded = await load(ORDER_PROFILE);
    for (let i = 0; i < 40; i += 1) recorded.emit();
    await recorded.settle();
    assert.ok(recorded.registrations <= 21, `registered ${recorded.registrations} times`);
    assert.equal(recorded.agent.length, 1);
  });
  assert.equal(messages.length, 1);
  assert.match(messages[0], /agent updates are repeating/);
});

await test("stopping the plugin removes its registration and ends the stream", async () => {
  const recorded = await load(ORDER_PROFILE);
  assert.equal(typeof recorded.stop, "function");
  recorded.stop();
  assert.equal(recorded.agent.length, 0);
  const registrations = recorded.registrations;
  recorded.emit();
  await recorded.settle();
  assert.equal(recorded.registrations, registrations);
});

await test("a lost update stream is logged and the first registration stays", async () => {
  const messages = await captureErrors(async () => {
    const recorded = await load(ORDER_PROFILE, (ctx) => {
      ctx.event.subscribe = () => {
        throw new Error("stream unavailable");
      };
    });
    await recorded.settle();
    assert.equal(recorded.agent.length, 1);
  });
  assert.equal(messages.length, 1);
  assert.match(messages[0], /lost the agent update stream: Error: stream unavailable/);
});

await test("without agent settings there is no agent registration and no stream", async () => {
  const recorded = await load({ ollama: { enable: true, contextLength: 65536 } });
  assert.equal(recorded.agent.length, 0);
  assert.equal(recorded.subscriptions, 0);
  assert.equal(typeof recorded.stop, "function");
  recorded.stop();
});

await test("other agent fields, such as permissions, are left alone", async () => {
  const recorded = await load({ agents: { worker: { model: "github-copilot/new" } } });
  const agents = configured();
  recorded.agent[0](agentEditor(agents));
  assert.deepEqual(agents.get("worker").permissions, ["worker-permission"]);
  assert.equal(agents.get("worker").mode, "subagent");
});

await test("a model that is not provider/model is reported with its agent", async () => {
  for (const model of ["just-a-model", "a/b#variant", "/x", ""]) {
    await assert.rejects(load({ agents: { worker: { model } } }), /Invalid OpenCode local profile: worker: model ".*" is not provider\/model/);
  }
});

await test("the context hook sets parameters for the profile's agents only", async () => {
  const recorded = await load({
    builtInAgents: { build: { model: "ollama/m", reasoningEffort: "high" } },
    agents: { worker: { model: "github-copilot/a", reasoningEffort: "max", temperature: 0.2, top_p: 0.9, variant: null } },
  });
  assert.equal(recorded.context.length, 1);
  const run = (agent, providerID) => {
    const event = { agent, model: { providerID }, options: {} };
    recorded.context[0](event);
    return event.options;
  };
  assert.deepEqual(run("worker", "github-copilot"), { temperature: 0.2, topP: 0.9, reasoningEffort: "max" });
  assert.deepEqual(run("other-agent", "github-copilot"), {});
});

await test("the context hook leaves reasoning effort off Ollama models", async () => {
  const recorded = await load({ agents: { worker: { model: "ollama/m", reasoningEffort: "high", temperature: 0.5 } } });
  const event = { agent: "worker", model: { providerID: "ollama" }, options: {} };
  recorded.context[0](event);
  assert.deepEqual(event.options, { temperature: 0.5 });
});

await test("null profile fields set nothing, and no parameters register no hook", async () => {
  const recorded = await load({ agents: { worker: { model: "github-copilot/a", variant: null, temperature: null, top_p: null, reasoningEffort: null } } });
  assert.equal(recorded.context.length, 0);
  const agents = configured();
  recorded.agent[0](agentEditor(agents));
  assert.equal(agents.get("worker").model.id, "a");
});

await test("the built-in agents take a model and a reasoning effort only", async () => {
  const recorded = await load({ builtInAgents: { build: { model: "github-copilot/a", reasoningEffort: "low", temperature: 0.9, variant: "high" } } });
  const event = { agent: "build", model: { providerID: "github-copilot" }, options: {} };
  recorded.context[0](event);
  assert.deepEqual(event.options, { reasoningEffort: "low" });
  const agents = configured();
  recorded.agent[0](agentEditor(agents));
  assert.deepEqual(agents.get("build").model, { providerID: "github-copilot", id: "a" });
});

await test("Ollama's context window is capped to the configured length", async () => {
  const recorded = await load({ ollama: { enable: true, model: "qwen3-coder:30b", contextLength: 65536 } });
  assert.equal(recorded.model.length, 1);
  const providers = new Map([
    ["ollama", new Map([
      ["big", { id: "big", limit: { context: 262144, output: 32000 } }],
      ["small", { id: "small", limit: { context: 16384, output: 8192 } }],
    ])],
    ["other", new Map([["x", { id: "x", limit: { context: 200000, output: 32000 } }]])],
  ]);
  recorded.model[0](modelEditor(providers));
  assert.deepEqual(providers.get("ollama").get("big").limit, { context: 65536, input: 33536, output: 32000 });
  // A model whose native window is smaller than the setting keeps it.
  assert.deepEqual(providers.get("ollama").get("small").limit, { context: 16384, input: 8192, output: 8192 });
  assert.deepEqual(providers.get("other").get("x").limit, { context: 200000, output: 32000 });
});

await test("at most half of a small window is reserved for output", async () => {
  const recorded = await load({ ollama: { enable: true, contextLength: 8192 } });
  const providers = new Map([["ollama", new Map([["m", { id: "m", limit: { context: 262144, output: 32000 } }]])]]);
  recorded.model[0](modelEditor(providers));
  assert.deepEqual(providers.get("ollama").get("m").limit, { context: 8192, input: 4096, output: 4096 });
});

await test("replaying the model transform gives the same result", async () => {
  const recorded = await load({ ollama: { enable: true, contextLength: 65536 } });
  const fresh = () => new Map([["ollama", new Map([["m", { id: "m", limit: { context: 262144, output: 32000 } }]])]]);
  const first = fresh();
  recorded.model[0](modelEditor(first));
  const again = fresh();
  recorded.model[0](modelEditor(again));
  recorded.model[0](modelEditor(again));
  assert.deepEqual(again.get("ollama").get("m").limit, first.get("ollama").get("m").limit);
});

await test("an inactive Ollama provider is not created", async () => {
  const recorded = await load({ ollama: { enable: true, contextLength: 65536 } });
  const providers = new Map();
  recorded.model[0](modelEditor(providers));
  assert.equal(providers.has("ollama"), false);
});

await test("a disabled Ollama profile registers no model transform", async () => {
  for (const ollama of [{ enable: false, contextLength: 65536 }, { enable: true }, { enable: true, contextLength: 0 }, undefined]) {
    const recorded = await load({ ollama });
    assert.equal(recorded.model.length, 0);
  }
});

// The evaluator path: a stub stands in for nix.
function stubNix(script) {
  const file = path.join(tmp, `nix-${Math.random().toString(36).slice(2)}`);
  fs.writeFileSync(file, `#!/usr/bin/env bash\n${script}\n`, { mode: 0o755 });
  return file;
}

await test("without an override the profile comes from nix eval, with the local config path", async () => {
  const calls = path.join(tmp, "nix-calls");
  process.env.OPENCODE_NIX = stubNix(`printf '%s\\n' "$@" > '${calls}'\nprintf 'LOCAL=%s\\n' "$OPENCODE_LOCAL_CONFIG" >> '${calls}'\nprintf '%s' '{"agents":{"worker":{"model":"github-copilot/from-nix"}}}'`);
  process.env.OPENCODE_LOCAL_CONFIG = "/some/local.nix";
  const ctx = makeContext();
  await plugin.setup(ctx);
  const agents = configured();
  ctx.recorded.agent[0](agentEditor(agents));
  assert.equal(agents.get("worker").model.id, "from-nix");
  const lines = fs.readFileSync(calls, "utf8").trim().split("\n");
  assert.deepEqual(lines.slice(0, 4), ["eval", "--impure", "--json", "--file"]);
  assert.equal(lines[4], path.join(root, "local-profile.nix"));
  assert.equal(lines.at(-1), "LOCAL=/some/local.nix");
});

await test("the evaluator is found through a symlink to the plugin", async () => {
  const link = path.join(tmp, "linked", "plugins");
  fs.mkdirSync(link, { recursive: true });
  fs.symlinkSync(pluginPath, path.join(link, "local-llm-routing.js"));
  const linked = (await import(path.join(link, "local-llm-routing.js"))).default;
  const calls = path.join(tmp, "nix-calls-link");
  process.env.OPENCODE_NIX = stubNix(`printf '%s\\n' "$@" > '${calls}'\nprintf '{}'`);
  await linked.setup(makeContext());
  assert.equal(fs.readFileSync(calls, "utf8").split("\n")[4], path.join(root, "local-profile.nix"));
});

await test("a failing evaluation reports nix's own message", async () => {
  process.env.OPENCODE_NIX = stubNix(`echo "assertion failed: bad local.nix" >&2\nexit 1`);
  await assert.rejects(plugin.setup(makeContext()), /Unable to evaluate OpenCode local profile: assertion failed: bad local\.nix/);
});

// The startup path with no stub: a real local.nix goes through the real
// local-profile.nix evaluator, and the plugin applies what comes out.
const haveNix = spawnSync("nix", ["--version"], { stdio: "ignore" }).status === 0;
let skipped = 0;
const nixTest = (name, fn) => {
  if (haveNix) return test(name, fn);
  skipped += 1;
  console.log(`skip - ${name} (nix not found)`);
};

const localNix = (buildModel) => `{ ... }:
{
  local.opencode.build = {
    model = "${buildModel}";
    reasoningEffort = "high";
  };
  local.opencode.plan.model = "test/plan";
  local.opencode.agents = {
    provider = "test-profile";
    providers."test-profile".selected.model = "test/custom";
  };
}
`;

// The agents OpenCode has registered by the time the transform runs.
const startupAgents = () =>
  new Map([
    ["build", { id: "build", mode: "primary", model: { providerID: "cloud", id: "build", variant: "medium" } }],
    ["plan", { id: "plan", mode: "primary", model: { providerID: "cloud", id: "plan", variant: "medium" } }],
    ["selected", { id: "selected", mode: "subagent" }],
  ]);

// Start the plugin on a real local.nix, or on none when `source` is undefined,
// then replay its agent transforms onto the startup agents.
async function startOnLocalNix(source) {
  const localConfig = path.join(tmp, "local.nix");
  if (source === undefined) fs.rmSync(localConfig, { force: true });
  else fs.writeFileSync(localConfig, source);
  process.env.OPENCODE_LOCAL_CONFIG = localConfig;
  process.env.OPENCODE_LOCAL_LLM_PROFILE = "";
  delete process.env.OPENCODE_LOCAL_PROFILE_EVALUATOR;
  delete process.env.OPENCODE_NIX;
  const ctx = makeContext();
  await plugin.setup(ctx);
  const agents = startupAgents();
  ctx.recorded.replay(agents);
  const parameters = (agent, providerID) => {
    const event = { agent, model: { providerID }, options: {} };
    for (const callback of ctx.recorded.context) callback(event);
    return event.options;
  };
  return { recorded: ctx.recorded, agents, parameters };
}

await nixTest("a local.nix sets the built-in and custom agents through the real evaluator", async () => {
  const { recorded, agents, parameters } = await startOnLocalNix(localNix("test/build-v1"));
  // The built-in agents take the new model and keep their static variant.
  assert.deepEqual(agents.get("build").model, { providerID: "test", id: "build-v1", variant: "medium" });
  assert.deepEqual(agents.get("plan").model, { providerID: "test", id: "plan", variant: "medium" });
  assert.deepEqual(agents.get("selected").model, { providerID: "test", id: "custom" });
  assert.deepEqual(parameters("build", "test"), { reasoningEffort: "high" });
  assert.deepEqual(parameters("plan", "test"), {});
  assert.equal(recorded.model.length, 0, "Ollama must stay off");
});

await nixTest("a changed local.nix applies at the next start", async () => {
  await startOnLocalNix(localNix("test/build-v1"));
  const { agents } = await startOnLocalNix(localNix("test/build-v2"));
  assert.deepEqual(agents.get("build").model, { providerID: "test", id: "build-v2", variant: "medium" });
});

await nixTest("without a local.nix the agents keep their own models and settings", async () => {
  const { recorded, agents, parameters } = await startOnLocalNix(undefined);
  assert.deepEqual(agents.get("build").model, { providerID: "cloud", id: "build", variant: "medium" });
  assert.deepEqual(agents.get("plan").model, { providerID: "cloud", id: "plan", variant: "medium" });
  assert.equal(agents.get("selected").model, undefined);
  assert.deepEqual(parameters("build", "cloud"), {});
  assert.equal(recorded.model.length, 0, "Ollama must stay off");
});

console.log(
  `local-llm-routing: ${count} behavior tests passed` + (skipped > 0 ? `, ${skipped} skipped (nix not found)` : ""),
);
