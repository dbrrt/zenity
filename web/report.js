// Shows a check's output and sends it to tools/serve.zig, which exits accordingly.

/** Runs `check(print)`, which returns whether it passed. */
export async function report(check) {
  const lines = [];
  const print = (line) => {
    lines.push(line);
    document.getElementById("out").textContent = lines.join("\n");
  };
  let ok = false;
  try {
    ok = await check(print);
  } catch (error) {
    print(`error: ${error.stack ?? error}`);
  }
  await fetch("/report", { method: "POST", body: `${ok ? "ok" : "fail"}\n${lines.join("\n")}\n` }).catch(() => {});
}
