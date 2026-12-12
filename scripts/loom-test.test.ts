import { describe, expect, it } from "bun:test";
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
