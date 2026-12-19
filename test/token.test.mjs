import assert from "node:assert/strict";
import { mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { loadNemeOSToken } from "../src/token.ts";

test("reads and trims the configured token file before looking at the environment", async (t) => {
  const dir = await mkdtemp(join(tmpdir(), "crew-guard-token-"));
  t.after(() => rm(dir, { recursive: true, force: true }));
  const file = join(dir, "seat.token");
  await writeFile(file, "  file-test-value\r\n", { mode: 0o600 });
  assert.equal(await loadNemeOSToken(file, "unused-env-value"), "file-test-value");

  await writeFile(file, " \t\n");
  await assert.rejects(loadNemeOSToken(file, "unused-env-value"), /tokenFile is empty/);
  await assert.rejects(loadNemeOSToken(join(dir, "missing"), "unused-env-value"), /could not read/);
});

test("trims the environment token when no token file is configured", async () => {
  assert.equal(await loadNemeOSToken(undefined, " env-test-value\n"), "env-test-value");
  await assert.rejects(loadNemeOSToken(undefined, " \n"), /requires tokenFile or/);
});
