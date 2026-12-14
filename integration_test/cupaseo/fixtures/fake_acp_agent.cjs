// Fake ACP agent for the Cupaseo real-daemon integration suite.
//
// Adapted from ref/paseo/packages/server/src/server/daemon-e2e/
// acp-echo-fixture.cjs (Apache-2.0; registered in THIRD_PARTY_NOTICES at
// P8). Zero dependencies, NDJSON stdio JSON-RPC.
//
// Behaviour:
// - initialize / session/new: static fake model + default mode.
// - session/prompt: text containing "__permission__" first issues a
//   session/request_permission (options allow_once / reject_once) and
//   waits for the daemon's outcome, then echoes
//   "permission-result:<optionId>"; otherwise echoes "echo: <text>".
// - session/cancel / unknown methods: {}.
const readline = require("node:readline");

const send = (message) =>
  process.stdout.write(JSON.stringify({ jsonrpc: "2.0", ...message }) + "\n");

const pendingPermissions = new Map();

readline.createInterface({ input: process.stdin }).on("line", (line) => {
  let message;
  try {
    message = JSON.parse(line);
  } catch {
    return;
  }
  const { id, method, params } = message;

  // Response to our own session/request_permission. The ACP SDK
  // resolves request_permission with {outcome:{outcome:"selected",
  // optionId}}, and the daemon forwards that value as the JSON-RPC
  // result — so both scopes are read (run 48840691618: the round-trip
  // completed but the first version read only result.outcome.
  // optionId and echoed "unknown"; the daemon's metrics showed
  // permission_resolved=1 while the Dart side waited on
  // 'permission-result:allow_once').
  if (id !== undefined && method === undefined && pendingPermissions.has(id)) {
    const done = pendingPermissions.get(id);
    pendingPermissions.delete(id);
    const result = message.result ?? {};
    done(result.outcome ?? result);
    return;
  }
  if (id === undefined) return;

  switch (method) {
    case "initialize":
      send({
        id,
        result: {
          protocolVersion: 1,
          agentCapabilities: { loadSession: true },
          authMethods: [],
        },
      });
      return;
    case "session/new":
      send({
        id,
        result: {
          sessionId: "fake-acp-session",
          models: {
            availableModels: [
              { modelId: "fake-model", name: "Fake Model" },
            ],
            currentModelId: "fake-model",
          },
          modes: {
            availableModes: [{ id: "default", name: "Default" }],
            currentModeId: "default",
          },
        },
      });
      return;
    case "session/prompt": {
      const text = (params.prompt ?? []).map((b) => b.text ?? "").join("");
      const respond = (chunkText) => {
        send({
          method: "session/update",
          params: {
            sessionId: params.sessionId,
            update: {
              sessionUpdate: "agent_message_chunk",
              content: { type: "text", text: chunkText },
            },
          },
        });
        send({ id, result: { stopReason: "end_turn" } });
      };
      if (text.includes("__permission__")) {
        const permissionId = `perm-${Date.now()}`;
        pendingPermissions.set(permissionId, (outcome) => {
          const optionId = outcome?.optionId ?? "unknown";
          respond(`permission-result:${optionId}`);
        });
        send({
          id: permissionId,
          method: "session/request_permission",
          params: {
            sessionId: params.sessionId,
            toolCall: {
              toolCallId: "fake-tool-1",
              title: "Run fake tool",
              kind: "execute",
              status: "pending",
            },
            options: [
              { optionId: "allow_once", name: "Allow once", kind: "allow_once" },
              { optionId: "reject_once", name: "Reject once", kind: "reject_once" },
            ],
          },
        });
        return;
      }
      respond(`echo: ${text}`);
      return;
    }
    default:
      send({ id, result: {} });
  }
});
