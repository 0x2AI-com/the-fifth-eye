import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";

export function mcpEndpoint(value: string): URL {
  const url = new URL(value);
  const loopback = ["localhost", "127.0.0.1", "[::1]"].includes(url.hostname);
  if ((url.protocol !== "https:" && !(url.protocol === "http:" && loopback)) ||
      url.username || url.password || url.search || url.hash) {
    throw new Error("Use a credential-free HTTPS MCP URL, or HTTP on loopback.");
  }
  return url;
}

export async function postDenial(
  url: URL, token: string, room: string, message: string, signal: AbortSignal,
) {
  const deadline = AbortSignal.any([signal, AbortSignal.timeout(10_000)]);
  const client = new Client({ name: "crew-guard", version: "0.1.0" });
  const transport = new StreamableHTTPClientTransport(url, {
    requestInit: { headers: { Authorization: "Bearer " + token } },
    fetch: (input, init) => fetch(input, {
      ...init,
      redirect: "error",
      signal: init?.signal ? AbortSignal.any([deadline, init.signal]) : deadline,
    }),
  });
  try {
    await client.connect(transport);
    const reply = await client.callTool({
      name: "chatroom",
      arguments: { action: "post", args: { message, session: room } },
    }, undefined, { signal: deadline, timeout: 10_000 });
    const block = reply.content && Array.isArray(reply.content)
      ? reply.content.find((part) => part.type === "text")
      : undefined;
    const body = reply.structuredContent ?? (block?.type === "text" ? JSON.parse(block.text) : null);
    if (reply.isError || body?.success !== true) throw new Error("NemeOS did not confirm the room post.");
  } finally {
    if (transport.sessionId && !deadline.aborted) await transport.terminateSession().catch(() => {});
    await client.close();
  }
}
