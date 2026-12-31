"use strict";

const assert = require("node:assert/strict");
const test = require("node:test");
const { expectedChecksum, verifySignature } = require("../lib/install");

const asset = "controlkeel-linux-x86_64";
const hash = "a".repeat(64);

test("finds the asset under the dist/ prefix release manifests use", () => {
  const manifest = `${"b".repeat(64)}  dist/controlkeel-macos-arm64\n${hash}  dist/${asset}\n`;
  assert.equal(expectedChecksum(manifest, asset), hash);
});

test("finds bare, ./ and binary-mode entries", () => {
  for (const name of [asset, `./${asset}`, `*dist/${asset}`]) {
    assert.equal(expectedChecksum(`${hash}  ${name}\n`, asset), hash);
  }
});

test("does not match a longer or missing file name", () => {
  assert.equal(expectedChecksum(`${hash}  dist/${asset}.sig\n\n`, asset), undefined);
  assert.equal(expectedChecksum("", asset), undefined);
});

test("requiring a signature fails closed when cosign is missing", async (t) => {
  const saved = { ...process.env };
  t.after(() => {
    process.env = saved;
  });
  process.env.PATH = "/nonexistent";
  delete process.env.CONTROLKEEL_SKIP_SIGNATURE;

  delete process.env.CONTROLKEEL_REQUIRE_SIGNATURE;
  await verifySignature("/nonexistent/file", asset, "https://example.invalid");

  process.env.CONTROLKEEL_REQUIRE_SIGNATURE = "1";
  await assert.rejects(
    verifySignature("/nonexistent/file", asset, "https://example.invalid"),
    /cosign is not available/
  );
});
