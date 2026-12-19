import { spawn } from "node:child_process";
import { setTimeout as delay } from "node:timers/promises";
import { MAX_LINE, parseDenial, WINDOW_MS, type Denial } from "./denials.ts";

export type Source = { agent: string; sandbox: string };

export async function* logLines(chunks: AsyncIterable<string>) {
  let pending = "";
  let oversized = false;
  for await (const chunk of chunks) {
    let start = 0;
    while (start < chunk.length) {
      const newline = chunk.indexOf("\n", start);
      const end = newline === -1 ? chunk.length : newline;
      if (!oversized && pending.length + end - start <= MAX_LINE) {
        pending += chunk.slice(start, end);
      } else {
        pending = "";
        oversized = true;
      }
      if (newline === -1) break;
      if (!oversized) yield pending;
      pending = "";
      oversized = false;
      start = end + 1;
    }
  }
  // A terminated tail may end midway through a record.
}

export function createCursor(now = Date.now()) {
  let newest = now - WINDOW_MS;
  const seenAtNewest = new Set<string>();

  return (denial: Denial): boolean => {
    const time = Date.parse(denial.at);
    if (time < newest || time > Date.now() + WINDOW_MS) return false;
    if (time > newest) {
      newest = time;
      seenAtNewest.clear();
    }
    const key = JSON.stringify([denial.binary, denial.target, denial.reason]);
    if (seenAtNewest.has(key) || seenAtNewest.size >= 1024) return false;
    seenAtNewest.add(key);
    return true;
  };
}

export async function followSandbox(
  source: Source,
  onDenial: (denial: Denial) => void,
  warn: (message: string) => void,
  signal: AbortSignal,
) {
  const isNew = createCursor();
  const env = { ...process.env };
  delete env.CREW_GUARD_NEMEOS_TOKEN;
  let retryMs = 2_000;

  while (!signal.aborted) {
    const startedAt = performance.now();
    try {
      const child = spawn("openshell", ["logs", source.sandbox, "--tail", "--source", "sandbox"], {
        shell: false,
        windowsHide: true,
        stdio: ["ignore", "pipe", "ignore"],
        env,
        signal,
      });
      const closed = new Promise<void>((resolve) => child.once("close", () => resolve()));
      child.on("error", () => {});
      try {
        for await (const line of logLines(child.stdout.setEncoding("utf8"))) {
          const denial = parseDenial(line, source.agent);
          if (denial && isNew(denial) && !signal.aborted) onDenial(denial);
        }
      } finally {
        child.kill();
        await closed;
      }
    } catch {
      // Errors may include local paths or operator configuration. Log the source only.
    }
    if (signal.aborted) break;
    warn("OpenShell log stream ended for " + source.sandbox + "; retrying.");
    if (performance.now() - startedAt >= 30_000) retryMs = 2_000;
    await delay(retryMs, undefined, { signal }).catch(() => {});
    retryMs = Math.min(retryMs * 2, 30_000);
  }
}
