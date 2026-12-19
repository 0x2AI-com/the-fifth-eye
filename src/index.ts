import { definePluginEntry } from "openclaw/plugin-sdk/plugin-entry";
import { Type } from "typebox";
import { AGENT_NAME, createGuard, SANDBOX_NAME, type Denial } from "./denials.ts";
import { followSandbox, type Source } from "./monitor.ts";
import { mcpEndpoint, postDenial } from "./nemeos.ts";
import { loadNemeOSToken } from "./token.ts";

const statusSchema = Type.Object({
  denials: Type.Array(Type.Object({
    at: Type.String(),
    agent: Type.String(),
    target: Type.String(),
    reason: Type.String(),
  })),
  since: Type.String(),
});

export default definePluginEntry({
  id: "crew-guard",
  name: "Crew Guard",
  description: "Report OpenShell network denials to a NemeOS room",
  register(api) {
    const guard = createGuard();
    let controller: AbortController | undefined;
    let monitors: Promise<void>[] = [];
    let publishing: Promise<void> | undefined;
    const queue: { denial: Denial; message: string }[] = [];

    api.registerTool({
      name: "crew_guard_status",
      label: "Crew Guard status",
      description: "Read the OpenShell network denials recently observed by Crew Guard",
      parameters: Type.Object({}, { additionalProperties: false }),
      outputSchema: statusSchema,
      async execute() {
        const details = guard.status();
        return { content: [{ type: "text", text: JSON.stringify(details) }], details };
      },
    });

    api.registerService({
      id: "crew-guard",
      async start() {
        const url = api.pluginConfig?.mcpUrl;
        const room = api.pluginConfig?.room;
        const sources: Source[] | undefined = Array.isArray(api.pluginConfig?.sources)
          ? api.pluginConfig.sources
          : undefined;
        if (typeof url !== "string" || typeof room !== "string" || !room.trim() ||
            !sources?.length || sources.some((source) =>
              !source || typeof source.agent !== "string" || !AGENT_NAME.test(source.agent) ||
              typeof source.sandbox !== "string" || !SANDBOX_NAME.test(source.sandbox))) {
          throw new Error("Crew Guard requires mcpUrl, room, and sources.");
        }
        const endpoint = mcpEndpoint(url);
        if (new Set(sources.map(({ sandbox }) => sandbox)).size !== sources.length) {
          throw new Error("Configure each OpenShell sandbox once.");
        }
        const token = await loadNemeOSToken(api.pluginConfig?.tokenFile);
        controller = new AbortController();
        const { signal } = controller;

        const send = (message: string) => postDenial(endpoint, token, room, message, signal);

        async function drain() {
          while (queue.length && !signal.aborted) {
            const { denial, message } = queue.shift()!;
            let delivered = false;
            try {
              await send(message);
              delivered = true;
            } catch {
              if (!signal.aborted) api.logger.warn("Crew Guard could not confirm a NemeOS room post.");
            } finally {
              guard.complete(denial, delivered);
            }
          }
        }

        const observe = (denial: Denial) => {
          if (signal.aborted) return;
          const message = guard.record(denial);
          if (!message) return;
          if (queue.length >= 64) {
            guard.complete(denial, false);
            return;
          }
          queue.push({ denial, message });
          publishing ??= drain().finally(() => { publishing = undefined; });
        };
        monitors = sources.map((source) =>
          followSandbox(source, observe, (message) => api.logger.warn(message), signal));
      },
      async stop() {
        controller?.abort();
        for (const { denial } of queue.splice(0)) guard.complete(denial, false);
        await Promise.allSettled([...monitors, publishing]);
        controller = undefined;
        monitors = [];
      },
    });
  },
});
