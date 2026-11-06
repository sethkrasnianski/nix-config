// Redact the invocation-time GitHub MCP credential from tool results sent to models.
// The after hook cannot undo writes made before it runs, such as the shell
// tool's raw output file.
//
// OpenCode v2 loads a plugin whose default export is `{ id, setup }`. The plain
// object is deliberate: a bare file in ~/.config/opencode/plugins cannot resolve
// the `@opencode/plugin` package that provides `Plugin.define`, and the loader
// checks only the shape, not the helper.
const REDACTED = "[REDACTED]";

function redactString(text, credential) {
  return text.split(credential).join(REDACTED);
}

// Returns `value` itself when it holds no credential, otherwise a copy with every
// occurrence replaced. Copying leaves frozen objects and objects the tool still
// holds untouched. `seen` maps each visited object to its result, so a shared
// reference is redacted wherever it appears and a cycle resolves to the original.
function redactValue(value, credential, seen = new Map()) {
  if (typeof value === "string") return redactString(value, credential);
  if (value === null || typeof value !== "object") return value;
  if (seen.has(value)) return seen.get(value);
  seen.set(value, value);

  let result = value;
  if (Array.isArray(value)) {
    value.forEach((item, index) => {
      const next = redactValue(item, credential, seen);
      if (next === item) return;
      if (result === value) result = value.slice();
      result[index] = next;
    });
  } else if ([Object.prototype, null].includes(Object.getPrototypeOf(value))) {
    for (const key of Object.keys(value)) {
      const next = redactValue(value[key], credential, seen);
      if (next === value[key]) continue;
      if (result === value) result = { ...value };
      result[key] = next;
    }
  }
  seen.set(value, result);
  return result;
}

// An error is a class instance that keeps its identity, so it is edited in place.
// Own property names include the non-enumerable `message` and `stack`.
function redactInPlace(value, credential, seen = new WeakSet()) {
  if (value === null || typeof value !== "object" || ArrayBuffer.isView(value)) return;
  if (seen.has(value)) return;
  seen.add(value);

  for (const key of Object.getOwnPropertyNames(value)) {
    const descriptor = Object.getOwnPropertyDescriptor(value, key);
    if (!descriptor || !("value" in descriptor)) continue;
    if (typeof descriptor.value === "string") {
      if (descriptor.writable) value[key] = redactString(descriptor.value, credential);
    } else {
      redactInPlace(descriptor.value, credential, seen);
    }
  }
}

export default {
  id: "redact-credentials",
  async setup(ctx) {
    await ctx.tool.hook("execute.after", (event) => {
      const credential = process.env.GITHUB_MCP_PAT;
      if (typeof credential !== "string" || credential.length === 0) return;

      if (event.status === "completed") {
        event.result = redactValue(event.result, credential);
      } else {
        redactInPlace(event.error, credential);
      }
    });
  },
};
