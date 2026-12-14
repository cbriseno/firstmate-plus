// Read-only scope checks shared by scout admission and Claude trust registration.
const fs = require("node:fs");
const path = require("node:path");
const crypto = require("node:crypto");

function statAt(filename) {
  try {
    return fs.lstatSync(filename, { bigint: true });
  } catch (error) {
    if (error.code === "ENOENT") return null;
    throw error;
  }
}

function identity(stat) {
  if (!stat) return null;
  const fields = [stat.dev, stat.ino, stat.uid, stat.mode];
  if (!stat.isDirectory()) fields.push(stat.size, stat.mtimeNs, stat.ctimeNs);
  return fields.join(":");
}

function pinPaths(paths) {
  return new Map(paths.map((filename) => [filename, statAt(filename)]));
}

function confirmPaths(pins) {
  for (const [filename, before] of pins) {
    if (identity(statAt(filename)) !== identity(before)) {
      throw new Error("installation scout scope changed while being verified");
    }
  }
}

function readRecord(filename, expected) {
  if (!expected?.isFile()) throw new Error("installation scout records must be regular files");
  const { O_RDONLY, O_NOFOLLOW, O_NONBLOCK } = fs.constants;
  if (typeof O_NOFOLLOW !== "number" || typeof O_NONBLOCK !== "number") {
    throw new Error("cannot safely open installation scout records on this platform");
  }
  const fd = fs.openSync(filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
  try {
    const version = identity(expected);
    if (identity(fs.fstatSync(fd, { bigint: true })) !== version) {
      throw new Error("installation scout record changed before reading");
    }
    const bytes = fs.readFileSync(fd);
    if (identity(fs.fstatSync(fd, { bigint: true })) !== version) {
      throw new Error("installation scout record changed while reading");
    }
    return bytes;
  } finally {
    fs.closeSync(fd);
  }
}

function auditBrief(bytes) {
  const lines = bytes.toString("utf8").split("\n");
  const types = lines.filter((line) => /^This is a .* task:/.test(line));
  if (lines.filter((line) => line === "Installation audit: read-only").length !== 1 ||
      types.length !== 1 || types[0] !== "This is a SCOUT task: deliver findings in the task record." ||
      lines.some((line) => line.startsWith("Host task: "))) {
    throw new Error("installation scout requires a regular read-only scout brief");
  }
}

function validateAuditBrief(directory) {
  const brief = path.join(directory, "brief.md");
  const manifest = path.join(directory, "host-paths");
  const pins = pinPaths([directory, brief, manifest]);
  if (!pins.get(directory)?.isDirectory() || pins.get(manifest)) {
    throw new Error("installation scout requires its own task data and no host path manifest");
  }
  auditBrief(readRecord(brief, pins.get(brief)));
  confirmPaths(pins);
}

function recordedScout(bytes, scratch) {
  const lines = bytes.toString("utf8").split("\n");
  for (const [key, value] of [["kind", "scout"], ["installation_audit", "1"], ["worktree", scratch]]) {
    const entries = lines.filter((line) => line.startsWith(key + "="));
    if (entries.length !== 1 || entries[0] !== key + "=" + value) {
      throw new Error("recorded task is not this installation scout");
    }
  }
}

function digest(bytes) {
  return bytes === null ? null : crypto.createHash("sha256").update(bytes).digest("hex");
}

function snapshotInstallationScout(data, state, id, scratch, initialTarget) {
  const directory = `${data}/${id}`;
  const brief = `${directory}/brief.md`;
  const meta = `${state}/${id}.meta`;
  const manifest = `${directory}/host-paths`;
  const git = `${scratch}/.git`;
  if (scratch !== `${directory}/work`) throw new Error("installation scout scratch is outside its task data");
  const dirs = [data, state, directory, scratch];
  const pins = pinPaths([...dirs, brief, meta, manifest, git]);
  if (dirs.some((filename) => !pins.get(filename)?.isDirectory()) ||
      pins.get(scratch).uid !== BigInt(process.getuid()) || pins.get(manifest) || pins.get(git)) {
    throw new Error("installation scout scope is not a safe non-repository scratch");
  }
  const checkTarget = () => {
    const target = fs.realpathSync(scratch);
    if (target !== initialTarget || target !== path.join(fs.realpathSync(data), id, "work")) {
      throw new Error("installation scout scratch identity does not match the launch");
    }
    return target;
  };
  const target = checkTarget();
  const briefBytes = readRecord(brief, pins.get(brief));
  const metaBytes = pins.get(meta) ? readRecord(meta, pins.get(meta)) : null;
  auditBrief(briefBytes);
  if (metaBytes) recordedScout(metaBytes, scratch);
  confirmPaths(pins);
  checkTarget();
  return {
    target,
    signature: JSON.stringify([Array.from(pins.values(), identity), digest(briefBytes), digest(metaBytes)]),
  };
}

module.exports = { snapshotInstallationScout };

if (require.main === module) {
  try {
    if (process.argv.length !== 3) throw new Error("expected the installation scout's task data directory");
    validateAuditBrief(process.argv[2]);
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
