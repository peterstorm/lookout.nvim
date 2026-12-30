import { afterEach, beforeEach, describe, expect, it } from "bun:test";
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { classifySpec, describeDrop, EMPTY_REPORT, parseArgs, planRun, selectSpecs, type SpecPath } from "./loom-test";

describe("EMPTY_REPORT", () => {
  it("is the zero-test report tests/run.lua writes for an empty run (tests/harness/runner_spec.lua pins the same text)", () => {
    expect(EMPTY_REPORT).toBe(
      '<?xml version="1.0" encoding="UTF-8"?>\n<testsuites tests="0" failures="0" errors="0">' +
        '<testsuite name="loom-test" tests="0" failures="0" errors="0" skipped="0"></testsuite></testsuites>\n',
    );
  });
});

const ROOT = "/repo";

describe("parseArgs", () => {
  it("reads --junit and handed files", () => {
    expect(parseArgs(["--junit", "r.xml", "tests/a_spec.lua", "x.lua"])).toEqual({
      ok: true,
      value: { junit: "r.xml", selection: { kind: "files", handed: ["tests/a_spec.lua", "x.lua"] } },
    });
  });

  it("reads --all in either position", () => {
    const all = { ok: true, value: { junit: "r.xml", selection: { kind: "all" } } };
    expect(parseArgs(["--all", "--junit", "r.xml"])).toEqual(all);
    expect(parseArgs(["--junit", "r.xml", "--all"])).toEqual(all);
  });

  it("refuses a missing or repeated --junit, unknown options, and --all with files", () => {
    for (const argv of [[], ["tests/a_spec.lua"], ["--junit"], ["--junit", ""], ["--junit", "a", "--junit", "b"], ["--junit", "a", "--bogus"], ["--junit", "a", "--all", "tests/a_spec.lua"]]) {
      const parsed = parseArgs(argv);
      expect(parsed.ok).toBe(false);
    }
  });

  it("accepts no files (an empty selection, not --all)", () => {
    expect(parseArgs(["--junit", "r.xml"])).toEqual({ ok: true, value: { junit: "r.xml", selection: { kind: "files", handed: [] } } });
  });
});

describe("classifySpec", () => {
  it("keeps _spec.lua files under tests/, relative or absolute", () => {
    expect(classifySpec(ROOT, "tests/core/result_spec.lua")).toEqual({ ok: true, value: "tests/core/result_spec.lua" as SpecPath });
    expect(classifySpec(ROOT, "/repo/tests/a_spec.lua")).toEqual({ ok: true, value: "tests/a_spec.lua" as SpecPath });
    expect(classifySpec(ROOT, "./tests/x/../a_spec.lua")).toEqual({ ok: true, value: "tests/a_spec.lua" as SpecPath });
  });

  it("drops paths outside tests/, the harness directories, and non-specs", () => {
    expect(classifySpec(ROOT, "lua/lookout/core/result.lua")).toEqual({ ok: false, error: "outside-tests" });
    expect(classifySpec(ROOT, "/elsewhere/tests/a_spec.lua")).toEqual({ ok: false, error: "outside-tests" });
    expect(classifySpec(ROOT, "tests/../lua/a_spec.lua")).toEqual({ ok: false, error: "outside-tests" });
    expect(classifySpec(ROOT, "tests/deps/plenary.nvim/tests/x_spec.lua")).toEqual({ ok: false, error: "harness-directory" });
    expect(classifySpec(ROOT, "tests/support/repo_spec.lua")).toEqual({ ok: false, error: "harness-directory" });
    expect(classifySpec(ROOT, "tests/support/repo.lua")).toEqual({ ok: false, error: "harness-directory" });
    expect(classifySpec(ROOT, "tests/run.lua")).toEqual({ ok: false, error: "not-a-spec" });
    expect(classifySpec(ROOT, "tests/fixtures/a_spec.lua.json")).toEqual({ ok: false, error: "not-a-spec" });
  });
});

describe("selectSpecs", () => {
  it("deduplicates and sorts the kept specs, reporting each dropped path", () => {
    const { kept, dropped } = selectSpecs(ROOT, ["tests/b_spec.lua", "tests/a_spec.lua", "/repo/tests/b_spec.lua", "README.md"]);
    expect(kept).toEqual(["tests/a_spec.lua", "tests/b_spec.lua"] as SpecPath[]);
    expect(dropped).toEqual([{ path: "README.md", reason: "outside-tests" }]);
  });
});

describe("planRun", () => {
  const exists = (spec: SpecPath) => spec !== "tests/gone_spec.lua";

  it("runs the existing specs with an absolute report path resolved from the cwd", () => {
    const parsed = parseArgs(["--junit", "out/r.xml", "tests/a_spec.lua", "tests/gone_spec.lua", "lua/x.lua"]);
    if (!parsed.ok) throw new Error("parse");
    const { plan, dropped } = planRun(parsed.value, "/work", ROOT, exists);
    expect(plan).toEqual({
      kind: "run",
      junit: "/work/out/r.xml",
      args: ["--headless", "-l", "tests/run.lua", "--junit", "/work/out/r.xml", "tests/a_spec.lua"],
    });
    expect(dropped).toEqual([
      { path: "lua/x.lua", reason: "outside-tests" },
      { path: "tests/gone_spec.lua", reason: "missing" },
    ]);
  });

  it("writes the empty report when nothing runnable remains, never falling back to --all", () => {
    for (const handed of [[], ["lua/lookout/core/result.lua"], ["tests/gone_spec.lua"], ["tests/support/world.lua"]]) {
      const parsed = parseArgs(["--junit", "/abs/r.xml", ...handed]);
      if (!parsed.ok) throw new Error("parse");
      expect(planRun(parsed.value, "/work", ROOT, exists).plan).toEqual({ kind: "empty", junit: "/abs/r.xml" });
    }
  });

  it("passes --all through", () => {
    const parsed = parseArgs(["--junit", "r.xml", "--all"]);
    if (!parsed.ok) throw new Error("parse");
    expect(planRun(parsed.value, "/work", ROOT, exists).plan).toEqual({
      kind: "run",
      junit: "/work/r.xml",
      args: ["--headless", "-l", "tests/run.lua", "--junit", "/work/r.xml", "--all"],
    });
  });

  it("describes every drop reason", () => {
    expect(describeDrop({ path: "x", reason: "missing" })).toBe("loom-test: not running x (no such file)");
    expect(describeDrop({ path: "x", reason: "harness-directory" })).toContain("tests/deps or tests/support");
  });
});

// The shell, run as the engine runs it: `bun scripts/loom-test.ts …` as a process, with a stub `nvim`
// first on PATH. The stub logs its working directory and argv, then exits with a chosen code, kills
// itself with SIGKILL, or announces its pid and sleeps until a signal ends it.
describe("main against a stub nvim", () => {
  const SCRIPT = resolve(import.meta.dir, "loom-test.ts");
  const REPO = resolve(import.meta.dir, "..");
  const SPEC = "tests/core/result_spec.lua";
  const STUB = [
    "#!/usr/bin/env bash",
    'printf "%s\\n" "$PWD" "$@" > "$STUB_NVIM_LOG"',
    'case "$STUB_NVIM_MODE" in',
    '  exit) exit "$STUB_NVIM_EXIT" ;;',
    "  kill) kill -KILL $$ ;;",
    '  hang) echo $$ > "$STUB_NVIM_READY.tmp" && mv "$STUB_NVIM_READY.tmp" "$STUB_NVIM_READY" && exec sleep 30 ;;',
    "esac",
    "",
  ].join("\n");

  type StubMode = Readonly<{ mode: "exit"; code: number }> | Readonly<{ mode: "kill" }> | Readonly<{ mode: "hang" }>;

  let dir = "";
  let running: Bun.Subprocess[] = [];
  const logPath = () => join(dir, "nvim.log");
  const readyPath = () => join(dir, "nvim.ready");

  beforeEach(() => {
    dir = mkdtempSync(join(tmpdir(), "loom-test-main-"));
    mkdirSync(join(dir, "bin"));
    writeFileSync(join(dir, "bin", "nvim"), STUB);
    chmodSync(join(dir, "bin", "nvim"), 0o755);
    running = [];
  });

  afterEach(() => {
    for (const child of running) child.kill("SIGKILL");
    rmSync(dir, { recursive: true, force: true });
  });

  /** Starts the runner from the temp directory (so a relative --junit resolves there). */
  const start = (argv: readonly string[], stub: StubMode, script: string = SCRIPT) => {
    const child = Bun.spawn([process.execPath, script, ...argv], {
      cwd: dir,
      env: {
        ...process.env,
        PATH: `${join(dir, "bin")}:${process.env.PATH ?? ""}`,
        STUB_NVIM_LOG: logPath(),
        STUB_NVIM_READY: readyPath(),
        STUB_NVIM_MODE: stub.mode,
        STUB_NVIM_EXIT: stub.mode === "exit" ? String(stub.code) : "",
      },
      stdin: "ignore",
      stdout: "pipe",
      stderr: "pipe",
    });
    running.push(child);
    return child;
  };

  /** The stub's log: its working directory, then each argument. */
  const stubLog = (): readonly string[] => readFileSync(logPath(), "utf8").trimEnd().split("\n");

  const waitForPid = async (): Promise<number> => {
    for (let waited = 0; waited < 5000; waited += 10) {
      if (existsSync(readyPath())) return Number(readFileSync(readyPath(), "utf8").trim());
      await Bun.sleep(10);
    }
    throw new Error("the stub nvim never started");
  };

  const isAlive = (pid: number): boolean => {
    try {
      process.kill(pid, 0);
      return true;
    } catch {
      return false;
    }
  };

  it("runs nvim from the repository root with the planned argv and passes its exit code through", async () => {
    for (const code of [0, 1, 3]) {
      const child = start(["--junit", "out/r.xml", SPEC, "README.md"], { mode: "exit", code });
      expect(await child.exited).toBe(code);
      expect(stubLog()).toEqual([REPO, "--headless", "-l", "tests/run.lua", "--junit", join(dir, "out/r.xml"), SPEC]);
    }
  });

  it("passes --all through to nvim", async () => {
    const child = start(["--all", "--junit", "r.xml"], { mode: "exit", code: 0 });
    expect(await child.exited).toBe(0);
    expect(stubLog().slice(1)).toEqual(["--headless", "-l", "tests/run.lua", "--junit", join(dir, "r.xml"), "--all"]);
  });

  it("exits 128 + the signal number when nvim dies by a signal", async () => {
    const child = start(["--junit", "r.xml", SPEC], { mode: "kill" });
    expect(await child.exited).toBe(128 + 9);
  });

  it("forwards SIGTERM and SIGINT to nvim and exits 128 + that signal", async () => {
    for (const [signal, number] of [["SIGTERM", 15], ["SIGINT", 2]] as const) {
      rmSync(readyPath(), { force: true });
      const child = start(["--junit", "r.xml", SPEC], { mode: "hang" });
      const pid = await waitForPid();
      child.kill(signal);
      expect(await child.exited).toBe(128 + number);
      expect(isAlive(pid)).toBe(false);
    }
  });

  it("writes the zero-test report, creating its directory, and runs no nvim when nothing runnable is handed", async () => {
    const child = start(["--junit", "deep/er/r.xml", "lua/lookout/core/result.lua", "tests/gone_spec.lua"], { mode: "exit", code: 7 });
    expect(await child.exited).toBe(0);
    expect(readFileSync(join(dir, "deep/er/r.xml"), "utf8")).toBe(EMPTY_REPORT);
    expect(existsSync(logPath())).toBe(false);
    const stderr = await new Response(child.stderr).text();
    expect(stderr).toContain("loom-test: not running lua/lookout/core/result.lua (outside tests/)");
    expect(stderr).toContain("loom-test: not running tests/gone_spec.lua (no such file)");
    expect(stderr).toContain("wrote an empty report");
  });

  it("fetches the pinned plugins before a run in a checkout without tests/deps, once, and runs on when that fails", async () => {
    const checkout = join(dir, "checkout");
    mkdirSync(join(checkout, "scripts"), { recursive: true });
    mkdirSync(join(checkout, "tests"));
    for (const name of ["loom-test.ts", "child.ts", "result.ts"]) copyFileSync(resolve(import.meta.dir, name), join(checkout, "scripts", name));
    writeFileSync(join(checkout, "tests/a_spec.lua"), "");
    const fetcher = join(checkout, "scripts/fetch-test-deps.sh");
    const run = async (body: string) => {
      writeFileSync(fetcher, `#!/usr/bin/env bash\necho fetch >> "$STUB_NVIM_LOG.fetches"\n${body}\n`);
      chmodSync(fetcher, 0o755);
      rmSync(logPath(), { force: true });
      const child = start(["--junit", "r.xml", "tests/a_spec.lua"], { mode: "exit", code: 0 }, join(checkout, "scripts/loom-test.ts"));
      expect(await child.exited).toBe(0);
      expect(stubLog()[0]).toBe(checkout);
      return { stderr: await new Response(child.stderr).text(), fetches: readFileSync(`${logPath()}.fetches`, "utf8").trim().split("\n").length };
    };

    const failed = await run("exit 1");
    expect(failed.fetches).toBe(1);
    expect(failed.stderr).toContain("could not fetch tests/deps (exit 1)");
    expect((await run("mkdir -p tests/deps")).fetches).toBe(2);
    expect((await run("exit 1")).fetches).toBe(2);
  });

  it("exits 2 on a usage error, writing no report and running no nvim", async () => {
    const child = start(["--junit", "r.xml", "--all", SPEC], { mode: "exit", code: 0 });
    expect(await child.exited).toBe(2);
    expect(existsSync(join(dir, "r.xml"))).toBe(false);
    expect(existsSync(logPath())).toBe(false);
    expect(await new Response(child.stderr).text()).toContain("usage: bun scripts/loom-test.ts");
  });
});
