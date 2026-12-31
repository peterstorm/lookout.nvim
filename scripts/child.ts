/** The one way the scripts run the command they stand in front of. */

import { constants } from "node:os";

type ChildOptions = Readonly<{ cwd: string; env: Readonly<Record<string, string | undefined>> }>;

/**
 * Runs `argv` on this process's own stdio, passes SIGTERM and SIGINT on to it, and answers the exit code to
 * end with: the child's own, or 128 + the signal that killed it.
 */
export async function runChild(argv: readonly string[], { cwd, env }: ChildOptions): Promise<number> {
  const child = Bun.spawn([...argv], { cwd, env, stdio: ["inherit", "inherit", "inherit"] });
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
