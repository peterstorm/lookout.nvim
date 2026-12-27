import { describe, expect, it } from "bun:test";
import { parseGateArgs, pinnedEnv, PROFILES, type Profile, SUITE_VARIABLES } from "./loom-gate";

describe("parseGateArgs", () => {
  it("reads the profile and forwards every other argument to loom-test untouched", () => {
    expect(parseGateArgs(["suite-seed2", "--junit", "r.xml", "--all"])).toEqual({
      ok: true,
      value: { profile: "suite-seed2", forwarded: ["--junit", "r.xml", "--all"] },
    });
    expect(parseGateArgs(["latency"])).toEqual({ ok: true, value: { profile: "latency", forwarded: [] } });
  });

  it("refuses a missing, empty or unknown profile, and an inherited Object property", () => {
    for (const argv of [[], [""], ["suites"], ["--junit", "r.xml"], ["toString"], ["__proto__"]]) {
      expect(parseGateArgs(argv).ok).toBe(false);
    }
  });
});

describe("pinnedEnv", () => {
  const leftover = { LOOKOUT_WAIT_MS: "1", LOOKOUT_SEED: "7", LOOKOUT_PROPERTY_RUNS: "9", PATH: "/bin", HOME: "/h" };

  it("pins run 1: the CI wait, seed and case count unset", () => {
    expect(pinnedEnv("suite", leftover)).toEqual({ PATH: "/bin", HOME: "/h", LOOKOUT_WAIT_MS: "5000" });
  });

  it("pins run 2: the CI wait, the second seed and 300 cases", () => {
    expect(pinnedEnv("suite-seed2", leftover)).toEqual({
      PATH: "/bin",
      HOME: "/h",
      LOOKOUT_WAIT_MS: "5000",
      LOOKOUT_SEED: "20261219",
      LOOKOUT_PROPERTY_RUNS: "300",
    });
  });

  it("pins the latency run to every default: all three unset", () => {
    expect(pinnedEnv("latency", leftover)).toEqual({ PATH: "/bin", HOME: "/h" });
  });

  it("properties: whatever the shell left set, every suite variable is the profile's; the rest pass through; base untouched", () => {
    const profiles = Object.keys(PROFILES) as Profile[];
    const values = [undefined, "", "0", "5000", "x y"];
    for (let seed = 0; seed < 500; seed++) {
      const pick = <T>(xs: readonly T[], k: number): T => xs[(seed * 7 + k * 13) % xs.length] as T;
      const base: Record<string, string | undefined> = { OTHER: pick(values, 1), PATH: "/bin" };
      SUITE_VARIABLES.forEach((v, i) => {
        base[v] = pick(values, i + 2);
      });
      const copy = { ...base };
      const profile = pick(profiles, 5);
      const env = pinnedEnv(profile, base);
      expect(base).toEqual(copy);
      for (const v of SUITE_VARIABLES) expect(env[v]).toBe(PROFILES[profile][v]);
      expect(Object.hasOwn(env, "OTHER")).toBe(base.OTHER !== undefined);
      if (base.OTHER !== undefined) expect(env.OTHER).toBe(base.OTHER);
      for (const value of Object.values(env)) expect(typeof value).toBe("string");
    }
  });
});
