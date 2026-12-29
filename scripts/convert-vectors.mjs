#!/usr/bin/env node
// Converts molpha-verifier's `tests/fixtures/{registry_sync,provider_keys}.vectors` into JSON for the
// tests in `test/integration/`, so this verifier is checked against the exact signatures, batches and
// outcomes the Rust reference is.
//
//   node scripts/convert-vectors.mjs <path/to/molpha-verifier/tests/fixtures> [out dir]
//
// The data is kept as is. Only the node table of each registry version is worked out here, by applying
// the preimages' writes, so a test can deploy a mirror at any version.
import { readFileSync, writeFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { join } from "node:path";

const [, , input, output = "test/fixtures"] = process.argv;
if (!input) {
  console.error("usage: convert-vectors.mjs <molpha-verifier/tests/fixtures> [out dir]");
  process.exit(2);
}

const hex = (h, bytes) => {
  if (!/^([0-9a-f]{2})*$/.test(h) || (bytes !== undefined && h.length !== bytes * 2)) throw new Error(`bad hex ${h}`);
  return "0x" + h;
};
const num = (s) => {
  const n = Number(s);
  if (!Number.isSafeInteger(n) || n < 0) throw new Error(`bad number ${s}`);
  return n;
};
/** A number, or 0 where the vectors say there is none. */
const optional = (s) => (s === "-" ? 0 : num(s));
const list = (s) => (s === undefined || s === "-" ? [] : s.split(",").map((h) => hex(h)));

function lines(name) {
  const text = readFileSync(join(input, name), "utf8");
  const records = text.split("\n").filter((l) => l.trim() && !l.startsWith("#")).map((l) => l.trim().split(/\s+/));
  const source = `molpha-verifier tests/fixtures/${name}`;
  return { records, meta: { source, sourceSha256: createHash("sha256").update(text).digest("hex") } };
}

function save(name, data) {
  writeFileSync(join(output, name), JSON.stringify(data, null, 2) + "\n");
  const counts = Object.entries(data).filter(([, v]) => Array.isArray(v)).map(([k, v]) => `${v.length} ${k}`);
  console.log(`${name}: ${counts.join(", ")}`);
}

const HOLE = "00".repeat(64);
const table = (slots) => "0x" + slots.join("");

function registrySync() {
  const { records, meta } = lines("registry_sync.vectors");
  const out = { ...meta, versions: [], log: [], rejects: [], logRejects: [], syncs: [], psyncs: [], windows: [], floors: [] };
  const slots = Array(64).fill(HOLE);
  // The shape of `IVerifier.Attestation`.
  const attestation = (f) => ({
    payload: {
      value: hex(f[0], 32),
      sourceId: hex(f[1], 32),
      registryVersion: num(f[2]),
      signaturesRequired: num(f[3]),
      timestamp: num(f[4]),
    },
    signature: { signature: hex(f[7], 32), commitment: hex(f[8], 20), nodeBitmap: hex(f[5], 8), providerKeyId: num(f[6]) },
  });
  const anchor = records.find((f) => f[0] === "anchor");
  for (const f of records.filter((r) => r[0] === "anchorkey")) slots[num(f[1])] = hex(f[2], 64).slice(2);

  out.programId = hex(anchor[4], 32);
  out.versions.push({
    version: num(anchor[1]),
    publishedAt: num(anchor[2]),
    minSignatures: num(anchor[3]),
    previousRoot: hex(anchor[5], 32),
    nodeKeysHash: hex(anchor[6], 32),
    root: hex(anchor[7], 32),
    preimage: "0x",
    nodeKeys: table(slots),
  });

  for (const f of records) {
    switch (f[0]) {
      case "anchor":
      case "anchorkey":
        break;
      case "version": {
        const preimage = Buffer.from(f[2], "hex");
        for (let at = 14; at < preimage.length; at += 65) {
          slots[preimage[at]] = preimage.subarray(at + 1, at + 65).toString("hex");
        }
        out.versions.push({
          version: num(f[1]),
          publishedAt: Number(preimage.readBigUInt64BE(4)),
          minSignatures: preimage[12],
          previousRoot: out.versions.at(-1).root,
          nodeKeysHash: hex(f[3], 32),
          root: hex(f[4], 32),
          preimage: hex(f[2]),
          nodeKeys: table(slots),
        });
        break;
      }
      case "log":
        out.log.push({ entry: f[2] === "-" ? "0x" : hex(f[2]), root: hex(f[3], 32) });
        break;
      case "reject":
        out.rejects.push({ name: f[1], version: num(f[2]), preimage: f[3] === "-" ? "0x" : hex(f[3]), reason: f[4] });
        break;
      case "logreject":
        out.logRejects.push({ name: f[1], logEntries: num(f[2]), entry: f[3] === "-" ? "0x" : hex(f[3]), reason: f[4] });
        break;
      case "sync":
        out.syncs.push({
          name: f[1], version: num(f[2]), successorPublishedAt: 0, logEntries: num(f[3]), clock: num(f[4]), maxAge: num(f[5]),
          attestation: attestation(f.slice(6, 15)), outcome: f[15], items: list(f[16]),
        });
        break;
      case "psync":
        out.psyncs.push({
          name: f[1], version: num(f[2]), successorPublishedAt: optional(f[3]), logEntries: num(f[4]), clock: num(f[5]),
          maxAge: num(f[6]), attestation: attestation(f.slice(7, 16)), outcome: f[16], items: list(f[17]),
        });
        break;
      case "window":
        out.windows.push({
          name: f[1], timestamp: num(f[2]), publishedAt: num(f[3]), successorPublishedAt: optional(f[4]), accepted: f[5] === "1",
        });
        break;
      case "floor":
        // 0: no batch can be accepted
        out.floors.push(optional(f[2]));
        if (num(f[1]) !== out.floors.length - 1) throw new Error("floors out of order");
        break;
      default:
        throw new Error(`unknown record type ${f[0]}`);
    }
  }
  out.registrySourceId = out.syncs[0].attestation.payload.sourceId;
  out.providerLogSourceId = out.psyncs[0].attestation.payload.sourceId;
  return out;
}

function providerKeys() {
  const { records, meta } = lines("provider_keys.vectors");
  const out = { ...meta, value: "", sourceId: "", keys: [], registries: [], cases: [] };
  const slots = new Map();
  for (const f of records) {
    switch (f[0]) {
      case "payload":
        out.value = hex(f[1], 32);
        out.sourceId = hex(f[2], 32);
        break;
      case "key":
        out.keys.push({
          keyId: num(f[1]), memberId: num(f[2]), x: hex(f[3], 32), y: hex(f[4], 32), activeFrom: num(f[5]), revokedAt: num(f[6]),
        });
        break;
      case "registry":
        out.registries.push({ name: f[1], version: num(f[2]), slotCount: num(f[4]) });
        slots.set(f[1], Array(64).fill(HOLE));
        break;
      case "record":
        slots.get(f[1])[num(f[2])] = hex(f[4], 32).slice(2) + hex(f[5], 32).slice(2);
        break;
      case "case":
        out.cases.push({
          name: f[1], registry: out.registries.findIndex((r) => r.name === f[2]), timestamp: num(f[3]), required: num(f[4]),
          nodeBitmap: hex(f[5], 8), providerKeyId: num(f[6]), s: hex(f[7], 32), commitment: hex(f[8], 20),
          providerId: num(f[9]), verify: f[10], provenance: f[11],
        });
        break;
      default:
        throw new Error(`unknown record type ${f[0]}`);
    }
  }
  for (const r of out.registries) r.nodeKeys = table(slots.get(r.name));
  return out;
}

save("registry_sync.json", registrySync());
save("provider_keys.json", providerKeys());
