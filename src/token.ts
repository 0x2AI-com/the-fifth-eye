import { readFile } from "node:fs/promises";

export async function loadNemeOSToken(
  tokenFile: unknown,
  envToken = process.env.CREW_GUARD_NEMEOS_TOKEN,
): Promise<string> {
  if (tokenFile !== undefined) {
    if (typeof tokenFile !== "string" || !tokenFile.trim()) {
      throw new Error("Crew Guard tokenFile must be a nonempty path.");
    }
    let token: string;
    try {
      token = (await readFile(tokenFile, "utf8")).trim();
    } catch {
      throw new Error("Crew Guard could not read the configured tokenFile.");
    }
    if (!token) throw new Error("Crew Guard tokenFile is empty.");
    return token;
  }

  const token = envToken?.trim();
  if (!token) throw new Error("Crew Guard requires tokenFile or CREW_GUARD_NEMEOS_TOKEN.");
  return token;
}
