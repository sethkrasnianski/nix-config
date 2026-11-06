// Behavior test for plugins/redact-credentials.js: load the plugin, run its
// registered hook against fake tool events. Needs only node.
import assert from "node:assert/strict";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const plugin = (await import(path.join(root, "plugins", "redact-credentials.js"))).default;

const hooks = {};
await plugin.setup({
  tool: {
    hook: async (name, callback) => {
      hooks[name] = callback;
      return { dispose() {} };
    },
  },
});

const CREDENTIAL = "ghp_a.b*c+(d)[e]";
const run = (event, credential = CREDENTIAL) => {
  const previous = process.env.GITHUB_MCP_PAT;
  if (credential === undefined) delete process.env.GITHUB_MCP_PAT;
  else process.env.GITHUB_MCP_PAT = credential;
  try {
    hooks["execute.after"](event);
  } finally {
    if (previous === undefined) delete process.env.GITHUB_MCP_PAT;
    else process.env.GITHUB_MCP_PAT = previous;
  }
  return event;
};
const deepFreeze = (value) => {
  if (value && typeof value === "object" && !Object.isFrozen(value)) {
    Object.freeze(value);
    Object.values(value).forEach(deepFreeze);
  }
  return value;
};

let count = 0;
const test = (name, fn) => {
  fn();
  count += 1;
  console.log(`ok - ${name}`);
};

test("the plugin is a plain definition with an id and one after hook", () => {
  assert.equal(typeof plugin.id, "string");
  assert.ok(plugin.id.length > 0);
  assert.equal(typeof plugin.setup, "function");
  assert.deepEqual(Object.keys(hooks), ["execute.after"]);
});

test("every occurrence in output, content, and metadata is replaced", () => {
  const event = run({
    status: "completed",
    result: {
      output: `token=${CREDENTIAL} and again ${CREDENTIAL}`,
      content: [{ type: "text", text: `Authorization: Bearer ${CREDENTIAL}` }],
      metadata: { nested: { deep: [`x${CREDENTIAL}y`] }, count: 3, ok: true, none: null },
    },
  });
  assert.equal(event.result.output, "token=[REDACTED] and again [REDACTED]");
  assert.equal(event.result.content[0].text, "Authorization: Bearer [REDACTED]");
  assert.deepEqual(event.result.metadata, { nested: { deep: ["x[REDACTED]y"] }, count: 3, ok: true, none: null });
});

test("the credential is matched literally, not as a pattern", () => {
  const event = run({ status: "completed", result: { output: "ghp_aXb*c+(d)[e] and ghp_a.b*c+(d)[e]" } });
  assert.equal(event.result.output, "ghp_aXb*c+(d)[e] and [REDACTED]");
});

test("the original result is not mutated", () => {
  const original = { output: CREDENTIAL, content: [{ text: CREDENTIAL }] };
  const event = run({ status: "completed", result: original });
  assert.notEqual(event.result, original);
  assert.equal(original.output, CREDENTIAL);
  assert.equal(original.content[0].text, CREDENTIAL);
});

test("a frozen result is redacted without error", () => {
  const event = run({
    status: "completed",
    result: deepFreeze({ output: CREDENTIAL, content: [{ text: CREDENTIAL }], metadata: { a: [CREDENTIAL] } }),
  });
  assert.equal(event.result.output, "[REDACTED]");
  assert.equal(event.result.content[0].text, "[REDACTED]");
  assert.equal(event.result.metadata.a[0], "[REDACTED]");
});

test("a result without the credential keeps its identity", () => {
  const result = { output: "clean", content: [{ text: "clean" }], metadata: { a: 1 } };
  const event = run({ status: "completed", result });
  assert.equal(event.result, result);
});

test("a shared reference is redacted at every place it appears", () => {
  const shared = { text: CREDENTIAL };
  const event = run({ status: "completed", result: { output: shared, content: [shared] } });
  assert.equal(event.result.output.text, "[REDACTED]");
  assert.equal(event.result.content[0].text, "[REDACTED]");
});

test("a cyclic result terminates", () => {
  const result = { output: CREDENTIAL };
  result.self = result;
  const event = run({ status: "completed", result });
  assert.equal(event.result.output, "[REDACTED]");
});

test("binary content is left alone", () => {
  const bytes = Buffer.from(CREDENTIAL);
  const event = run({ status: "completed", result: { content: [{ type: "file", data: bytes }], output: "x" } });
  assert.equal(event.result.content[0].data, bytes);
});

test("an error is redacted in place, including message and stack", () => {
  const cause = new Error(`inner ${CREDENTIAL}`);
  const error = new Error(`failed with ${CREDENTIAL}`, { cause });
  error.details = { header: `Bearer ${CREDENTIAL}` };
  const event = run({ status: "error", error });
  assert.equal(event.error, error);
  assert.equal(error.message, "failed with [REDACTED]");
  assert.ok(!error.stack.includes(CREDENTIAL));
  assert.equal(error.cause.message, "inner [REDACTED]");
  assert.equal(error.details.header, "Bearer [REDACTED]");
});

test("a read-only error field does not stop redaction of the rest", () => {
  const error = { message: `with ${CREDENTIAL}`, other: `also ${CREDENTIAL}` };
  Object.defineProperty(error, "locked", { value: CREDENTIAL, writable: false, enumerable: true });
  run({ status: "error", error });
  assert.equal(error.message, "with [REDACTED]");
  assert.equal(error.other, "also [REDACTED]");
  assert.equal(error.locked, CREDENTIAL);
});

test("an unset or empty credential changes nothing", () => {
  for (const credential of [undefined, ""]) {
    const result = { output: "plain" };
    const error = new Error("plain");
    assert.equal(run({ status: "completed", result }, credential).result, result);
    run({ status: "error", error }, credential);
    assert.equal(error.message, "plain");
  }
});

test("the credential is read at call time, not at load time", () => {
  const first = run({ status: "completed", result: { output: "a-first-a" } }, "first");
  const second = run({ status: "completed", result: { output: "a-first-a" } }, "second");
  assert.equal(first.result.output, "a-[REDACTED]-a");
  assert.equal(second.result.output, "a-first-a");
});

console.log(`redact-credentials: ${count} behavior tests passed`);
