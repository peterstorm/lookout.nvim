#!/usr/bin/env bun
/**
 * Loom's runner for lookout's Lua suite (AD-9, Testing Strategy "The runner").
 *
 *   bun scripts/loom-test.ts --junit <path> (--all | [files...])
 *
 * Keeps only the handed `_spec.lua` files under `tests/` (never `tests/deps/` or `tests/support/`),
 * paths resolved from the repository root; when none remain it writes a zero-test report
 * (`EMPTY_REPORT`) and exits 0, never falling back to the whole suite. Otherwise it runs
 * `nvim --headless -l tests/run.lua --junit <abs path> <files...>` (or `--all`) from the root,
 * inherits stdio and exits with nvim's code. Usage errors exit 2.
 *
 * Loom's Change Gate runs it in a fresh worktree, which has no `tests/deps` (Git ignores it). Before a run
 * without that directory it fetches the pinned plugins (`scripts/fetch-test-deps.sh`); when that fails the
 * run goes on, and each spec that needs a plugin says which is missing.
 */

import { existsSync, mkdirSync, writeFileSync } from "node:fs";
import { constants } from "node:os";
import { dirname, relative, resolve, sep } from "node:path";

// --- Pure core ---

export type Result<T, E> = { readonly ok: true; readonly value: T } | { readonly ok: false; readonly error: E };
const ok = <T>(value: T): Result<T, never> => ({ ok: true, value });
const err = <E>(error: E): Result<never, E> => ({ ok: false, error });

export type Selection = Readonly<{ kind: "all" }> | Readonly<{ kind: "files"; handed: readonly string[] }>;
export type Invocation = Readonly<{ junit: string; selection: Selection }>;
export type UsageError = Readonly<{ kind: "usage"; message: string }>;

const usage = (message: string): Result<never, UsageError> => err({ kind: "usage", message });

/** The command line, parsed: `--junit <path>` is required; `--all` excludes file arguments. */
export function parseArgs(argv: readonly string[]): Result<Invocation, UsageError> {
  let junit: string | undefined;
  let all = false;
  const handed: string[] = [];
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--all") {
      all = true;
    } else if (arg === "--junit") {
      const value = argv[i + 1];
      if (value === undefined || value === "") return usage("--junit needs a path");
      if (junit !== undefined) return usage("--junit given twice");
      junit = value;
      i++;
    } else if (arg.startsWith("-")) {
      return usage(`unknown option ${arg}`);
    } else {
      handed.push(arg);
    }
  }
  if (junit === undefined) return usage("--junit <path> is required");
  if (all && handed.length > 0) return usage("pass --all or spec files, not both");
  return ok({ junit, selection: all ? { kind: "all" } : { kind: "files", handed } });
}

/** A path relative to the repository root, `/`-separated, known to name a runnable spec. */
export type SpecPath = string & { readonly __brand: "SpecPath" };

/** Why a handed path is not run: a deleted spec is handed too (a Task's changed files), so `missing` drops. */
export type DropReason = "outside-tests" | "harness-directory" | "not-a-spec" | "missing";
export type Dropped = Readonly<{ path: string; reason: DropReason }>;
export type SpecSelection = Readonly<{ kept: readonly SpecPath[]; dropped: readonly Dropped[] }>;

const HARNESS_DIRECTORIES = ["tests/deps/", "tests/support/"] as const;

/** One handed path, classified against the repository root (absolute; relative paths resolve from it). */
export function classifySpec(root: string, handed: string): Result<SpecPath, Exclude<DropReason, "missing">> {
  const rel = relative(root, resolve(root, handed)).split(sep).join("/");
  if (!rel.startsWith("tests/")) return err("outside-tests"); // covers "..", "../x" and another drive
  if (HARNESS_DIRECTORIES.some((dir) => rel.startsWith(dir))) return err("harness-directory");
  if (!rel.endsWith("_spec.lua")) return err("not-a-spec");
  return ok(rel as SpecPath);
}

/** The handed paths split into runnable specs (deduplicated, sorted) and the dropped rest. */
export function selectSpecs(root: string, handed: readonly string[]): SpecSelection {
  const kept = new Set<SpecPath>();
  const dropped: Dropped[] = [];
  for (const path of handed) {
    const classified = classifySpec(root, path);
    if (classified.ok) kept.add(classified.value);
    else dropped.push({ path, reason: classified.error });
  }
  return { kept: [...kept].sort(), dropped };
}

/**
 * The report of a run that ran nothing, the same text tests/run.lua writes. It is not the plan's
 * childless `<testsuites/>`, which Loom's JUnit reader (`parseTraditionalJunit`) refuses as malformed;
 * this one parses as 0 tests, so the engine judges "nothing ran".
 */
export const EMPTY_REPORT =
  '<?xml version="1.0" encoding="UTF-8"?>\n' +
  '<testsuites tests="0" failures="0" errors="0">' +
  '<testsuite name="loom-test" tests="0" failures="0" errors="0" skipped="0"></testsuite>' +
  "</testsuites>\n";

/** What the shell does: run nvim over a selection, or write the empty report. */
export type Plan =
  | Readonly<{ kind: "run"; junit: string; args: readonly string[] }>
  | Readonly<{ kind: "empty"; junit: string }>;

/** The plan for a parsed invocation, given which kept specs exist on disk. */
export function planRun(
  invocation: Invocation,
  cwd: string,
  root: string,
  exists: (spec: SpecPath) => boolean,
): Readonly<{ plan: Plan; dropped: readonly Dropped[] }> {
  const junit = resolve(cwd, invocation.junit);
  const head = ["--headless", "-l", "tests/run.lua", "--junit", junit];
  if (invocation.selection.kind === "all") return { plan: { kind: "run", junit, args: [...head, "--all"] }, dropped: [] };
  const { kept, dropped } = selectSpecs(root, invocation.selection.handed);
  const present = kept.filter(exists);
  const missing: Dropped[] = kept.filter((spec) => !exists(spec)).map((path) => ({ path, reason: "missing" }));
  const allDropped = [...dropped, ...missing];
  return present.length === 0
    ? { plan: { kind: "empty", junit }, dropped: allDropped }
    : { plan: { kind: "run", junit, args: [...head, ...present] }, dropped: allDropped };
}

const assertNever = (x: never): never => {
  throw new Error(`unreachable: ${JSON.stringify(x)}`);
};

const dropText = (reason: DropReason): string => {
  switch (reason) {
    case "outside-tests":
      return "outside tests/";
    case "harness-directory":
      return "under tests/deps or tests/support";
    case "not-a-spec":
      return "not a _spec.lua file";
    case "missing":
      return "no such file";
    default:
      return assertNever(reason);
  }
};

export const describeDrop = ({ path, reason }: Dropped): string => `loom-test: not running ${path} (${dropText(reason)})`;

// --- Imperative shell ---

const ROOT = resolve(import.meta.dir, "..");

async function main(argv: readonly string[]): Promise<number> {
  const parsed = parseArgs(argv);
  if (!parsed.ok) {
    process.stderr.write(`loom-test: ${parsed.error.message}\nusage: bun scripts/loom-test.ts --junit <path> (--all | [files...])\n`);
    return 2;
  }
  const { plan, dropped } = planRun(parsed.value, process.cwd(), ROOT, (spec) => existsSync(resolve(ROOT, spec)));
  for (const d of dropped) process.stderr.write(`${describeDrop(d)}\n`);
  mkdirSync(dirname(plan.junit), { recursive: true });
  if (plan.kind === "empty") {
    writeFileSync(plan.junit, EMPTY_REPORT);
    process.stderr.write("loom-test: no runnable spec handed; wrote an empty report\n");
    return 0;
  }
  if (!existsSync(resolve(ROOT, "tests/deps"))) {
    const fetched = Bun.spawnSync([resolve(ROOT, "scripts/fetch-test-deps.sh")], { cwd: ROOT, stdio: ["ignore", 2, 2] });
    if (!fetched.success) process.stderr.write("loom-test: could not fetch tests/deps; running without the missing plugins\n");
  }
  const child = Bun.spawn(["nvim", ...plan.args], { cwd: ROOT, stdio: ["inherit", "inherit", "inherit"] });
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
