#!/usr/bin/env node

const { spawn } = require("node:child_process");
const { ensureBinary } = require("../lib/install");

async function main() {
  const binaryPath = await ensureBinary({ forceDownload: false });
  const child = spawn(binaryPath, process.argv.slice(2), { stdio: "inherit" });

  const signals = ["SIGINT", "SIGTERM", "SIGHUP"];
  const forward = (signal) => child.kill(signal);
  signals.forEach((name) => process.on(name, forward));

  child.on("error", (error) => {
    console.error(`[controlkeel] Could not start ${binaryPath}: ${error.message}`);
    process.exit(1);
  });

  child.on("exit", (code, signal) => {
    signals.forEach((name) => process.off(name, forward));

    if (signal) {
      process.kill(process.pid, signal);
      return;
    }

    process.exit(code ?? 0);
  });
}

main().catch((error) => {
  console.error(error.message || error);
  process.exit(1);
});
