import { execFile } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { promisify } from "node:util";
import { fileURLToPath } from "node:url";

// OpenCode v2 loads a plugin whose default export is `{ id, setup }`. The plain
// object is deliberate: a bare file in ~/.config/opencode/plugins cannot resolve
// the `@opencode/plugin` package that provides `Plugin.define`, and the loader
// checks only the shape.
//
// v2 has no mutable config object, so the profile reaches OpenCode through three
// registrations instead of one config hook:
//   - an agent transform sets each agent's model and variant, registered again
//     after each agent update so that it runs after the configuration's;
//   - a session "context" hook sets temperature, top_p, and reasoning effort on
//     each model request, because v2 sends those from nowhere else (an agent's
//     `request` and the config `temperature` and `options` keys never reach the
//     request);
//   - a model transform caps Ollama's context window to the configured length.
// v2 discovers installed Ollama models itself, so this plugin no longer
// registers a provider.

const execFileAsync = promisify(execFile);
const MODEL_REFERENCE = /^[^/#]+\/[^#]+$/;

function readJsonProfile(profilePath) {
  try {
    return JSON.parse(fs.readFileSync(profilePath, "utf8"));
  } catch (error) {
    if (error.code === "ENOENT") return null;
    throw error;
  }
}

// The environment is read when the profile loads, not at import, so each test can
// set its own. The JSON override is retained for isolated plugin tests. Normal
// startup always evaluates local.nix, including when the file is absent.
async function readEvaluatedProfile() {
  const localConfigPath =
    process.env.OPENCODE_LOCAL_CONFIG ?? path.join(os.homedir(), ".config", "nix", "local.nix");
  // The plugin is linked into ~/.config/opencode/plugins, so resolve the link to
  // find local-profile.nix next to the repository copy.
  const pluginDirectory = path.dirname(fs.realpathSync(fileURLToPath(import.meta.url)));
  const evaluatorPath =
    process.env.OPENCODE_LOCAL_PROFILE_EVALUATOR ?? path.resolve(pluginDirectory, "..", "local-profile.nix");

  try {
    const { stdout } = await execFileAsync(
      process.env.OPENCODE_NIX ?? "nix",
      [
        "eval",
        "--impure",
        "--json",
        "--file",
        evaluatorPath,
        "--apply",
        'profile: profile { localConfigPath = builtins.getEnv "OPENCODE_LOCAL_CONFIG"; }',
      ],
      {
        encoding: "utf8",
        maxBuffer: 1024 * 1024,
        env: { ...process.env, OPENCODE_LOCAL_CONFIG: localConfigPath },
      },
    );
    return JSON.parse(stdout);
  } catch (error) {
    const details = String(error.stderr ?? "").trim();
    throw new Error(`Unable to evaluate OpenCode local profile: ${details || error.message}`);
  }
}

async function readProfile() {
  const profileOverridePath = process.env.OPENCODE_LOCAL_LLM_PROFILE;
  if (profileOverridePath) return readJsonProfile(profileOverridePath);
  return readEvaluatedProfile();
}

// "provider/model" becomes the v2 model reference; anything else is not a model.
function parseModel(value) {
  if (typeof value !== "string" || !MODEL_REFERENCE.test(value)) return null;
  const slash = value.indexOf("/");
  return { providerID: value.slice(0, slash), id: value.slice(slash + 1) };
}

// One entry per profile agent. A null profile field removes the agent's own
// setting; a missing one leaves it alone. The built-in Build and Plan agents take
// only a model and a reasoning effort, so their static variants stay.
function buildOverlay(profile) {
  const entries = [];
  const problems = [];
  const add = (id, settings, fields) => {
    if (!settings) return;
    const entry = { id, params: {} };
    if (fields.includes("model") && "model" in settings) {
      entry.model = settings.model === null ? null : parseModel(settings.model);
      if (entry.model === null && settings.model !== null) {
        problems.push(`${id}: model "${settings.model}" is not provider/model`);
      }
    }
    if (fields.includes("variant") && "variant" in settings) entry.variant = settings.variant;
    for (const [field, option] of [
      ["temperature", "temperature"],
      ["top_p", "topP"],
      ["reasoningEffort", "reasoningEffort"],
    ]) {
      if (field !== "reasoningEffort" && !fields.includes(field)) continue;
      if (settings[field] != null) entry.params[option] = settings[field];
    }
    entries.push(entry);
  };

  for (const name of ["build", "plan"]) add(name, profile?.builtInAgents?.[name], ["model"]);
  for (const [name, settings] of Object.entries(profile?.agents ?? {})) {
    add(name, settings, ["model", "variant", "temperature", "top_p"]);
  }
  if (problems.length > 0) throw new Error(`Invalid OpenCode local profile: ${problems.join("; ")}`);
  return entries;
}

// A model reference carries its variant. Keep the agent's own variant when only
// the model changes, as the static variants in opencode.jsonc require.
function applyModel(agent, entry) {
  if (entry.model === undefined && entry.variant === undefined) return;
  if (entry.model === null) {
    delete agent.model;
    return;
  }
  const reference = entry.model ?? agent.model;
  if (!reference) return;
  const variant = entry.variant === undefined ? agent.model?.variant : entry.variant;
  agent.model = { providerID: reference.providerID, id: reference.id, ...(variant ? { variant } : {}) };
}

// Ollama serves every model with one OLLAMA_CONTEXT_LENGTH, while discovery
// reports each model's native maximum. The window is split into input and output
// as v2 does, with at most half of it reserved for output.
function capContext(model, contextLength) {
  const context = Math.min(model.limit.context, contextLength);
  const output = Math.min(model.limit.output, Math.floor(context / 2));
  model.limit = { ...model.limit, context, input: context - output, output };
}

// v2 replays transforms in registration order, and the configuration registers
// its agents (opencode.jsonc and the agent markdown files) only after every
// plugin's setup has returned. A transform registered in setup therefore runs
// before the configuration: it cannot see those agents, and the configuration
// overrides what it set on the built-in ones. The agent registry publishes
// "agent.updated" when the agents change, so register again on each event, which
// puts the new registration after the configuration's, including after a
// configuration reload. Registering and disposing publish nothing themselves.
// Returns a function that stops the re-registration.
const RE_REGISTER_LIMIT = 20;

async function registerLast(ctx, transform) {
  const controller = new AbortController();
  let registration;
  let queue = Promise.resolve();
  const register = () => {
    queue = queue.then(async () => {
      registration?.dispose();
      registration = await ctx.agent.transform(transform);
    });
    return queue;
  };
  await register();

  (async () => {
    const started = [];
    for await (const _event of ctx.event.subscribe({ types: ["agent.updated"], signal: controller.signal })) {
      const now = Date.now();
      started.splice(0, started.length, ...started.filter((time) => now - time < 2000));
      if (started.length >= RE_REGISTER_LIMIT) {
        console.error("local-llm-routing: agent updates are repeating; keeping the current registration");
        return;
      }
      started.push(now);
      await register();
    }
  })().catch((error) => {
    if (!controller.signal.aborted) console.error("local-llm-routing: lost the agent update stream:", error);
  });

  return () => {
    controller.abort();
    registration?.dispose();
  };
}

export default {
  id: "local-llm-routing",
  async setup(ctx) {
    const profile = await readProfile();
    const overlay = buildOverlay(profile);

    let stopAgents;
    if (overlay.length > 0) {
      stopAgents = await registerLast(ctx, (editor) => {
        for (const entry of overlay) {
          // Never create an agent: a new one would skip the permissions that the
          // configuration adds only to agents that do not exist yet.
          if (editor.get(entry.id) === undefined) continue;
          editor.update(entry.id, (agent) => applyModel(agent, entry));
        }
      });
    }

    const params = new Map(overlay.filter((entry) => Object.keys(entry.params).length > 0).map((entry) => [entry.id, entry.params]));
    if (params.size > 0) {
      await ctx.session.hook("context", (event) => {
        const agentParams = params.get(String(event.agent));
        if (!agentParams) return;
        for (const [option, value] of Object.entries(agentParams)) {
          // Ollama models take no reasoning effort.
          if (option === "reasoningEffort" && event.model?.providerID === "ollama") continue;
          event.options[option] = value;
        }
      });
    }

    const ollama = profile?.ollama;
    if (ollama?.enable && Number.isInteger(ollama.contextLength) && ollama.contextLength > 0) {
      await ctx.model.transform((editor) => {
        for (const model of editor.list("ollama")) {
          editor.update("ollama", model.id, (target) => capContext(target, ollama.contextLength));
        }
      });
    }

    return () => stopAgents?.();
  },
};
