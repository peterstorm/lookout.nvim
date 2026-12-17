import { afterEach, beforeEach, describe, expect, it } from "bun:test";
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

// scripts/fetch-test-deps.sh, run as a process. The script finds the repository root from its own
// location, so each test copies it into a temp root beside its own tests/deps.lock. Fetches never leave
// the machine: git's `url.<base>.insteadOf` (set through GIT_CONFIG_* variables, not the script) rewrites
// the lock's https://example.invalid/ URLs to file:// repositories in the temp root. Global and system
// git config are shut out so the user's own config cannot change what the script does.

const SCRIPT = resolve(import.meta.dir, "fetch-test-deps.sh");
const FAKE_HOST = "https://example.invalid/";

let root = "";
let gitEnv: Record<string, string> = {};

beforeEach(() => {
  root = mkdtempSync(join(tmpdir(), "fetch-test-deps-"));
  mkdirSync(join(root, "scripts"));
  mkdirSync(join(root, "tests"));
  copyFileSync(SCRIPT, join(root, "scripts", "fetch-test-deps.sh"));
  chmodSync(join(root, "scripts", "fetch-test-deps.sh"), 0o755);
  gitEnv = {
    GIT_CONFIG_NOSYSTEM: "1",
    GIT_CONFIG_GLOBAL: "/dev/null",
    GIT_AUTHOR_NAME: "t",
    GIT_AUTHOR_EMAIL: "t@example.invalid",
    GIT_COMMITTER_NAME: "t",
    GIT_COMMITTER_EMAIL: "t@example.invalid",
    GIT_CONFIG_COUNT: "1",
    GIT_CONFIG_KEY_0: `url.file://${join(root, "origin")}/.insteadOf`,
    GIT_CONFIG_VALUE_0: FAKE_HOST,
  };
});

afterEach(() => {
  rmSync(root, { recursive: true, force: true });
});

type Run = Readonly<{ code: number; stdout: string; stderr: string }>;

const run = (): Run => {
  const proc = Bun.spawnSync(["bash", join(root, "scripts", "fetch-test-deps.sh")], {
    cwd: root,
    env: { ...process.env, ...gitEnv },
    stdout: "pipe",
    stderr: "pipe",
  });
  return { code: proc.exitCode ?? -1, stdout: proc.stdout.toString(), stderr: proc.stderr.toString() };
};

const git = (...args: string[]): string => {
  const proc = Bun.spawnSync(["git", ...args], { env: { ...process.env, ...gitEnv }, stdout: "pipe", stderr: "pipe" });
  if (proc.exitCode !== 0) throw new Error(`git ${args.join(" ")}: ${proc.stderr.toString()}`);
  return proc.stdout.toString().trim();
};

const writeLock = (...lines: string[]) => writeFileSync(join(root, "tests", "deps.lock"), lines.join("\n") + "\n");

/** A repository under origin/<name> with two commits; answers [first, second]. */
const origin = (name: string): readonly [string, string] => {
  const dir = join(root, "origin", name);
  git("init", "-q", dir);
  git("-C", dir, "commit", "-q", "--allow-empty", "-m", "first");
  const first = git("-C", dir, "rev-parse", "HEAD");
  git("-C", dir, "commit", "-q", "--allow-empty", "-m", "second");
  return [first, git("-C", dir, "rev-parse", "HEAD")];
};

const depDir = (name: string) => join(root, "tests", "deps", name);
const headOf = (name: string) => git("-C", depDir(name), "rev-parse", "HEAD");
const SHA = "0123456789abcdef0123456789abcdef01234567";

describe("lock validation", () => {
  const refused: ReadonlyArray<readonly [string, readonly string[], string]> = [
    ["too few fields", ["plenary.nvim https://github.com/nvim-lua/plenary.nvim"], "tests/deps.lock:1: expected '<name> <url> <commit>'"],
    ["too many fields", [`plenary.nvim https://github.com/nvim-lua/plenary.nvim ${SHA} extra`], "tests/deps.lock:1: expected '<name> <url> <commit>'"],
    ["a name with a path separator", [`../evil https://github.com/a/b ${SHA}`], "tests/deps.lock:1: bad name '../evil'"],
    ["a name starting with a dot", [`.hidden https://github.com/a/b ${SHA}`], "tests/deps.lock:1: bad name '.hidden'"],
    ["an http url", [`dep http://github.com/a/b ${SHA}`], "tests/deps.lock:1: bad url 'http://github.com/a/b'"],
    ["a file url", [`dep file:///tmp/dep ${SHA}`], "tests/deps.lock:1: bad url 'file:///tmp/dep'"],
    ["an option as url", [`dep --upload-pack=touch ${SHA}`], "tests/deps.lock:1: bad url '--upload-pack=touch'"],
    ["a url with a shell metacharacter", [`dep https://github.com/a/b;id ${SHA}`], "tests/deps.lock:1: bad url 'https://github.com/a/b;id'"],
    ["a short commit", ["dep https://github.com/a/b 0123456"], "tests/deps.lock:1: bad commit '0123456'"],
    ["an uppercase commit", [`dep https://github.com/a/b ${SHA.toUpperCase()}`], `tests/deps.lock:1: bad commit '${SHA.toUpperCase()}'`],
    ["a branch name as commit", ["dep https://github.com/a/b main"], "tests/deps.lock:1: bad commit 'main'"],
    ["a bad line after comments and blanks, by its own line number", ["# pinned plugins", "", "dep https://github.com/a/b"], "tests/deps.lock:3: expected '<name> <url> <commit>'"],
  ];

  for (const [what, lines, message] of refused) {
    it(`refuses ${what}: exit 1, one message, nothing fetched`, () => {
      writeLock(...lines);
      const { code, stdout, stderr } = run();
      expect(code).toBe(1);
      expect(stderr).toBe(`fetch-test-deps: ${message}\n`);
      expect(stdout).toBe("");
      expect(readdirSync(join(root, "tests", "deps"))).toEqual([]);
    });
  }

  it("skips comment and empty lines", () => {
    writeLock("# nothing pinned yet", "", "#another");
    expect(run()).toEqual({ code: 0, stdout: "", stderr: "" });
  });
});

describe("checkouts", () => {
  it("fetches a missing dependency at its pinned commit, leaving no temporary directory", () => {
    const [first] = origin("dep");
    writeLock(`dep ${FAKE_HOST}dep ${first}`);
    const { code, stdout } = run();
    expect(code).toBe(0);
    expect(stdout).toBe(`fetched  dep ${first}\n`);
    expect(headOf("dep")).toBe(first);
    expect(readdirSync(join(root, "tests", "deps"))).toEqual(["dep"]);
  });

  it("leaves a checkout already at its pin alone: a second run prints 'present' and changes nothing", () => {
    const [first] = origin("dep");
    writeLock(`dep ${FAKE_HOST}dep ${first}`);
    expect(run().code).toBe(0);
    writeFileSync(join(depDir("dep"), "marker"), "kept");
    rmSync(join(root, "origin"), { recursive: true }); // a fetch would now fail
    const again = run();
    expect(again).toEqual({ code: 0, stdout: `present  dep ${first}\n`, stderr: "" });
    expect(headOf("dep")).toBe(first);
    expect(existsSync(join(depDir("dep"), "marker"))).toBe(true);
  });

  it("replaces a checkout at another commit with one at the pin", () => {
    const [first, second] = origin("dep");
    writeLock(`dep ${FAKE_HOST}dep ${first}`);
    expect(run().code).toBe(0);
    writeLock(`dep ${FAKE_HOST}dep ${second}`);
    const { code, stdout } = run();
    expect(code).toBe(0);
    expect(stdout).toBe(`replace  dep (was ${first})\nfetched  dep ${second}\n`);
    expect(headOf("dep")).toBe(second);
    expect(readdirSync(join(root, "tests", "deps"))).toEqual(["dep"]);
  });

  it("replaces a directory that is not a checkout", () => {
    const [first] = origin("dep");
    mkdirSync(depDir("dep"), { recursive: true });
    writeFileSync(join(depDir("dep"), "stray"), "x");
    writeLock(`dep ${FAKE_HOST}dep ${first}`);
    const { code, stdout } = run();
    expect(code).toBe(0);
    expect(stdout).toBe(`replace  dep (was not a checkout)\nfetched  dep ${first}\n`);
    expect(headOf("dep")).toBe(first);
    expect(existsSync(join(depDir("dep"), "stray"))).toBe(false);
  });

  it("keeps the existing checkout and removes the temporary directory when the pinned commit cannot be fetched", () => {
    const [first] = origin("dep");
    writeLock(`dep ${FAKE_HOST}dep ${first}`);
    expect(run().code).toBe(0);
    writeLock(`dep ${FAKE_HOST}dep ${SHA}`);
    const { code, stdout } = run();
    expect(code).not.toBe(0);
    expect(stdout).toBe("");
    expect(headOf("dep")).toBe(first);
    expect(readdirSync(join(root, "tests", "deps"))).toEqual(["dep"]);
  });
});
