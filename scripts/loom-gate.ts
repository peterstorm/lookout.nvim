#!/usr/bin/env bun
/**
 * A Wave Gate check's pinned environment (plan 2026-12-19-deepen-placement-async, Verification).
 *
 *   bun scripts/loom-gate.ts <profile> <loom-test args...>
 *
 * Loom's verification manifest runs a check with no shell and no `env` (its command policy allowlists
 * neither), under the operator's environment. Each gate profile pins the three variables tests/run.lua
 * reads, so a variable left set in that shell cannot change what the check measures, then runs
 * `bun scripts/loom-test.ts <args...>` and exits with its code (128 + signal when it was killed).
 */

import { constants } from "node:os";
import { resolve } from "node:path";

// --- Pure core ---

export type Result<T, E> = { readonly ok: true; readonly value: T } | { readonly ok: false; readonly error: E };
const ok = <T>(value: T): Result<T, never> => ({ ok: true, value });
const err = <E>(error: E): Result<never, E> => ({ ok: false, error });

/** The variables tests/run.lua reads; a profile decides every one of them. */
export const SUITE_VARIABLES = ["LOOKOUT_WAIT_MS", "LOOKOUT_SEED", "LOOKOUT_PROPERTY_RUNS"] as const;
export type SuiteVariable = (typeof SUITE_VARIABLES)[number];

/** Per variable: a pinned value, or undefined for unset (tests/run.lua's own default applies). */
export type Pinning = Readonly<Record<SuiteVariable, string | undefined>>;

export const PROFILES = {
  /** SC-001 run 1: the CI wait, the default seed and case count. */
  suite: { LOOKOUT_WAIT_MS: "5000", LOOKOUT_SEED: undefined, LOOKOUT_PROPERTY_RUNS: undefined },
  /** SC-001 run 2: the CI wait, a second seed, 300 cases per property. */
  "suite-seed2": { LOOKOUT_WAIT_MS: "5000", LOOKOUT_SEED: "20261219", LOOKOUT_PROPERTY_RUNS: "300" },
  /** FR-003 / NFR-002: the default wait, so support.budget.load() is 1 and every p95 meets its declared budget. */
  latency: { LOOKOUT_WAIT_MS: undefined, LOOKOUT_SEED: undefined, LOOKOUT_PROPERTY_RUNS: undefined },
} as const satisfies Readonly<Record<string, Pinning>>;
export type Profile = keyof typeof PROFILES;

const isProfile = (name: string): name is Profile => Object.hasOwn(PROFILES, name);

export type GateInvocation = Readonly<{ profile: Profile; forwarded: readonly string[] }>;
export type UsageError = Readonly<{ kind: "usage"; message: string }>;

/** `<profile> <loom-test args...>`; loom-test parses the forwarded arguments itself. */
export function parseGateArgs(argv: readonly string[]): Result<GateInvocation, UsageError> {
  const [name, ...forwarded] = argv;
  if (name === undefined || name === "") return err({ kind: "usage", message: "a profile is required" });
  if (!isProfile(name)) return err({ kind: "usage", message: `unknown profile ${name}` });
  return ok({ profile: name, forwarded });
}

/** A new environment: `base` with the profile's variables pinned (set ones overwrite, unset ones removed). */
export function pinnedEnv(profile: Profile, base: Readonly<Record<string, string | undefined>>): Record<string, string> {
  const pinning: Pinning = PROFILES[profile];
  const kept = Object.entries(base).filter(
    (entry): entry is [string, string] => entry[1] !== undefined && !(SUITE_VARIABLES as readonly string[]).includes(entry[0]),
  );
  const pinned = SUITE_VARIABLES.flatMap((variable): [string, string][] => {
    const value = pinning[variable];
    return value === undefined ? [] : [[variable, value]];
  });
  return Object.fromEntries([...kept, ...pinned]);
}

// --- Imperative shell ---

const ROOT = resolve(import.meta.dir, "..");

async function main(argv: readonly string[]): Promise<number> {
  const parsed = parseGateArgs(argv);
  if (!parsed.ok) {
    const profiles = Object.keys(PROFILES).join("|");
    process.stderr.write(`loom-gate: ${parsed.error.message}\nusage: bun scripts/loom-gate.ts <${profiles}> <loom-test args...>\n`);
    return 2;
  }
  const child = Bun.spawn([process.execPath, resolve(ROOT, "scripts/loom-test.ts"), ...parsed.value.forwarded], {
    cwd: process.cwd(),
    env: pinnedEnv(parsed.value.profile, process.env),
    stdio: ["inherit", "inherit", "inherit"],
  });
  const forward = (signal: NodeJS.Signals) => () => child.kill(signal);
  process.on("SIGTERM", forward("SIGTERM"));
  process.on("SIGINT", forward("SIGINT"));
  const code = await child.exited;
  if (child.signalCode !== null) {
    const number = constants.signals[child.signalCode as keyof typeof constants.signals];
    return 128 + (number ?? 0);
  }
  return code;
}

if (import.meta.main) {
  process.exit(await main(process.argv.slice(2)));
}
