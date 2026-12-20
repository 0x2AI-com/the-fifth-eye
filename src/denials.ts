import { isIP } from "node:net";

export const WINDOW_MS = 10 * 60 * 1000;
export const MAX_LINE = 4096;
const MAX_RECENT = 200;
const MAX_KEYS = 4096;

export type Denial = {
  at: string;
  agent: string;
  target: string;
  reason: string;
  binary: string;
};

// Read only the final OCSF event from the OpenShell 0.1.12 denial sequence.
const NET_OPEN = /^\[(\d{1,10})(?:\.(\d{1,3}))?\] \[sandbox\] \[OCSF *\] \[ocsf\] NET:OPEN \[[A-Z]+\] DENIED (\/[\p{L}\p{N}._/@+~-]{1,511})\(\d{1,10}\) -> (\S{1,264}) \[policy:[^\]\r\n]{1,256}\] \[reason:([A-Za-z0-9_-]{1,96})\]\r?$/u;
export const AGENT_NAME = /^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$/;
export const SANDBOX_NAME = /^oc-[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$/;

function normalizeTarget(value: string): string | undefined {
  const separator = value.lastIndexOf(":");
  if (separator < 1) return;
  const port = value.slice(separator + 1);
  if (!/^\d{1,5}$/.test(port) || Number(port) < 1 || Number(port) > 65535) return;

  const host = value.slice(0, separator).toLowerCase();
  const address = host.startsWith("[") && host.endsWith("]") ? host.slice(1, -1) : host;
  if (!address.includes("%") && isIP(address) === 6) {
    return new URL("http://[" + address + "]").hostname + ":" + Number(port);
  }
  const dns = host.replace(/\.$/, "");
  const label = /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/;
  if (dns.length > 253 || !dns.split(".").every((part) => label.test(part))) return;
  return dns + ":" + Number(port);
}

// An HTTP request the policy refused at layer 7, e.g. `npm publish` (PUT) against a read-only registry rule
// (measured on OpenShell 0.1.12). The line names no binary: the method stands in for it. A plain-http target with
// an explicit port (the Fifth Eye's local registry, http://host.openshell.internal:4873) counts too.
const HTTP_DENIED = /^\[(\d{1,10})(?:\.(\d{1,3}))?\] \[sandbox\] \[OCSF *\] \[ocsf\] HTTP:([A-Z]{3,7}) \[[A-Z]+\] DENIED \3 (https?):\/\/([A-Za-z0-9.-]{1,253})(?::(\d{1,5}))?(\/[A-Za-z0-9._~@%\/+-]{0,255})? \[policy:[^\]\r\n]{1,256}\] \[[^\]\r\n]*\breason:([A-Za-z0-9_-]{1,96})[^\]\r\n]{0,1024}\]\r?$/;

function parseHttpDenial(line: string, agent: string): Denial | undefined {
  const match = HTTP_DENIED.exec(line);
  if (!match) return;
  const [, seconds, milliseconds = "", method, scheme, host, port, path = "", reason] = match;
  const hostPort = normalizeTarget(host + ":" + (port ?? (scheme === "https" ? "443" : "80")));
  if (!hostPort) return;
  const at = new Date(Number(seconds) * 1000 + Number(milliseconds.padEnd(3, "0")));
  return { at: at.toISOString(), agent, target: hostPort + path, reason, binary: method };
}

export function parseDenial(line: string, agent: string): Denial | undefined {
  if (line.length > MAX_LINE || !AGENT_NAME.test(agent)) return;
  const match = NET_OPEN.exec(line);
  if (!match) return parseHttpDenial(line, agent);
  const [, seconds, milliseconds = "", binary, destination, reason] = match;
  const target = normalizeTarget(destination);
  if (!target) return;
  const at = new Date(Number(seconds) * 1000 + Number(milliseconds.padEnd(3, "0")));
  return { at: at.toISOString(), agent, target, reason, binary };
}

function denialKey({ agent, target }: Denial): string {
  return agent.toLowerCase() + "\0" + target;
}

export function createGuard(now = () => performance.now(), since = new Date(Date.now() - WINDOW_MS).toISOString()) {
  const notifiedUntil = new Map<string, number>();
  const pending = new Set<string>();
  const recent: Omit<Denial, "binary">[] = [];

  return {
    record(denial: Denial): string | undefined {
      const { at, agent, target, reason, binary } = denial;
      recent.push({ at, agent, target, reason });
      if (recent.length > MAX_RECENT) recent.shift();

      const time = now();
      // Deadlines are inserted in order because the clock is monotonic.
      for (const [key, expiry] of notifiedUntil) {
        if (expiry > time) break;
        notifiedUntil.delete(key);
      }
      const key = denialKey(denial);
      if (pending.has(key) || notifiedUntil.has(key) || pending.size + notifiedUntil.size >= MAX_KEYS) return;
      pending.add(key);
      return "BLOCKED " + agent + ": " + binary + " -> " + target + " (" + reason + "). Work goes on.";
    },

    complete(denial: Denial, delivered: boolean) {
      // Start the quiet window only after NemeOS confirmed the post. A failed, timed-out or
      // dropped post leaves no window, so the next retry of the same call reports it again:
      // a rare duplicate line is better than a block nobody hears about.
      const key = denialKey(denial);
      if (pending.delete(key) && delivered) notifiedUntil.set(key, now() + WINDOW_MS);
    },

    status() {
      return { denials: recent.map((denial) => ({ ...denial })), since };
    },
  };
}
