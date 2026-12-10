#!/usr/bin/env bash
# AETRON systemd updater. Default: prepare a pinned plan; --apply: execute that plan.
# No compilation, runtime upgrade, key rotation, or automatic database downgrade.
set -euo pipefail
exec python3 - "$@" <<'AETRON_PY'
import argparse
import fcntl
import hashlib
import http.client
import json
import os
from pathlib import Path
import platform
import re
import shutil
import signal
import socket
import ssl
import struct
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.request

REPO = "aetronai/aetron-node"
ASSET = "aetron-node-linux-x86_64.tar.gz"
STATE = Path("/var/lib/aetron-node-updater")
INSTALL = Path("/opt/aetron-node")
DROPIN = "zz-aetron-node-updater.conf"
SCHEMA = 3
LOCAL_RPC = urllib.request.build_opener(urllib.request.ProxyHandler({}))
# AETRON Node 0.0.7 removed Frontier and its command-line options.
LEGACY_EVM_SWITCHES = {"--enable-dev-signer", "--rpc-allow-unprotected-txs"}
LEGACY_EVM_OPTIONS = {
    "--eth-log-block-cache", "--eth-statuses-cache", "--execute-gas-limit-multiplier",
    "--fee-history-limit", "--frontier-backend-type", "--logs-journal-max-total-bytes",
    "--max-block-range", "--max-past-logs", "--pubsub-max-pending-notifications",
    "--rpc-evm-executions", "--rpc-evm-wait-ms",
}


class Stop(RuntimeError):
    pass


def require(ok, message):
    if not ok:
        raise Stop(message)


def run(*args, **kw):
    p = subprocess.run([str(x) for x in args], text=True, capture_output=True, **kw)
    if p.returncode:
        raise Stop(f"Command failed: {args[0]} (exit {p.returncode}): {p.stderr.strip()[:600]}")
    return p.stdout.strip()


def sha(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1024 * 1024), b""):
            h.update(b)
    return h.hexdigest()


def save(path, obj):
    tmp = path.with_name(path.name + ".tmp")
    with open(tmp, "w") as f:
        json.dump(obj, f, indent=2)
        f.write("\n")
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)


def private_dir(path):
    path.mkdir(parents=True, exist_ok=True, mode=0o700)
    require(not path.is_symlink() and path.stat().st_uid == 0 and not path.stat().st_mode & 0o022,
            f"Root-owned, non-group/world-writable directory required: {path}")


def fetch(url, headers=None):
    require(url.startswith("https://"), "Only HTTPS downloads are supported")
    return urllib.request.urlopen(urllib.request.Request(url, headers={
        "User-Agent": "aetron-node-updater", "Accept": "application/vnd.github+json",
        **(headers or {})}), timeout=90)


def release_info(version):
    endpoint = "latest" if version == "latest" else "tags/" + version
    with fetch(f"https://api.github.com/repos/{REPO}/releases/{endpoint}") as r:
        data = json.load(r)
    require(not data["draft"] and not data["prerelease"], "Only published stable releases are supported")
    tag = data["tag_name"]
    require(re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag), "Unsupported release tag: " + tag)
    require(version == "latest" or version == tag, "GitHub returned a different release tag")
    assets = {a["name"]: a for a in data["assets"]}
    require(ASSET in assets and "SHA256SUMS" in assets, "Release needs the Linux archive and SHA256SUMS")
    for name in (ASSET, "SHA256SUMS"):
        expected = f"https://github.com/{REPO}/releases/download/{tag}/{name}"
        require(assets[name]["browser_download_url"] == expected, "Unexpected release asset URL")
    with fetch(assets["SHA256SUMS"]["browser_download_url"]) as r:
        sums = r.read(1024 * 1024).decode()
    matches = re.findall(r"^([0-9a-fA-F]{64}) [ *]" + re.escape(ASSET) + r"\s*$", sums, re.M)
    require(len(matches) == 1, "SHA256SUMS must contain exactly one entry for " + ASSET)
    checksum = matches[0].lower()
    digest = assets[ASSET].get("digest")
    require(not digest or digest == "sha256:" + checksum, "GitHub digest and SHA256SUMS disagree")
    return {"tag": tag, "id": data["id"], "asset_id": assets[ASSET]["id"],
            "url": assets[ASSET]["browser_download_url"], "sha256": checksum,
            "size": assets[ASSET].get("size"),
            "notes_url": data["html_url"], "published_at": data["published_at"]}


def download_archive(release, partial, log):
    size = release["size"]
    require(isinstance(size, int) and size > 0, "GitHub returned an invalid archive size")
    for attempt in range(1, 4):
        offset = partial.stat().st_size if partial.exists() else 0
        if offset >= size:
            if offset == size and sha(partial) == release["sha256"]:
                return
            partial.unlink()
            offset = 0

        headers = {"Range": f"bytes={offset}-"} if offset else {}
        try:
            with fetch(release["url"], headers) as response:
                if response.status == 206:
                    match = re.fullmatch(r"bytes (\d+)-(\d+)/(\d+)", response.headers.get("Content-Range", ""))
                    require(match and int(match[1]) == offset <= int(match[2]) < size and int(match[3]) == size,
                            "Unexpected Content-Range for the release archive")
                else:
                    require(response.status == 200, "Unexpected HTTP status for the release archive")
                # A server can ignore Range and send the entire archive instead.
                with partial.open("ab" if response.status == 206 else "wb") as target:
                    shutil.copyfileobj(response, target)
            length = partial.stat().st_size
            require(length <= size, "Downloaded archive exceeds the size reported by GitHub")
            if length == size:
                return
            raise EOFError(f"Received {length} of {size} archive bytes")
        except (OSError, http.client.HTTPException, EOFError) as error:
            if isinstance(error, urllib.error.HTTPError):
                error.close()
                if error.code == 416 and offset:
                    partial.unlink()
                elif error.code not in (408, 429, 500, 502, 503, 504):
                    raise
            elif isinstance(error, urllib.error.URLError):
                if isinstance(error.reason, ssl.SSLCertVerificationError):
                    raise
            elif not isinstance(error, (TimeoutError, socket.timeout, ConnectionError,
                                        http.client.HTTPException, EOFError)):
                raise

            if attempt == 3:
                raise Stop(f"Archive download failed after {attempt} attempts: {error}. "
                           f"Copy the archive from a host with GitHub access and use "
                           f"--version {release['tag']} --tarball /path/to/{ASSET}.") from error
            log(f"Archive download interrupted ({attempt}/3): {error}. Retrying.")
            time.sleep(2 ** attempt)


def unpack(archive, dest):
    # Only copy the binary and raw specs; never follow archive links or extract arbitrary paths.
    allowed = {"aetron-node", "chainspecs/aetron-mainnet-raw.json", "chainspecs/aetron-testnet-raw.json"}
    found = set()
    with tarfile.open(archive, "r:gz") as tf:
        for member in tf:
            name = member.name.removeprefix("./")
            require(not member.issym() and not member.islnk(), "Archive links are forbidden")
            require(not name.startswith("/") and ".." not in Path(name).parts, "Unsafe archive path")
            if member.isdir():
                continue
            require(member.isfile(), "Unsupported archive entry")
            if name not in allowed:
                continue
            require(name not in found and 0 < member.size < 1024 ** 3, "Invalid/duplicate archive entry")
            found.add(name)
            target = dest / name
            target.parent.mkdir(parents=True, exist_ok=True)
            with tf.extractfile(member) as src, open(target, "wb") as out:
                shutil.copyfileobj(src, out)
            target.chmod(0o755 if name == "aetron-node" else 0o644)
    require("aetron-node" in found, "Archive has no aetron-node binary")
    with open(dest / "aetron-node", "rb") as f:
        header = f.read(20)
    require(header[:6] == b"\x7fELF\x02\x01" and header[18:20] == b"\x3e\x00",
            "Expected a Linux x86_64 ELF binary")


def prop(unit, name):
    return run("systemctl", "show", "--value", "-p", name, unit)


def select_unit(requested):
    if requested:
        unit = requested if requested.endswith(".service") else requested + ".service"
        require(re.fullmatch(r"[A-Za-z0-9_.@:-]+\.service", unit), "Invalid service name")
        return unit
    found = []
    for line in run("systemctl", "list-units", "--type=service", "--state=running", "--no-legend", "--plain").splitlines():
        unit = line.split()[0]
        pid = prop(unit, "MainPID")
        try:
            if Path(f"/proc/{pid}/exe").resolve().name in ("aetron-node", "node-aetensor"):
                found.append(unit)
        except OSError:
            pass
    require(len(found) == 1, "Pass --unit SERVICE; found: " + ", ".join(found))
    return found[0]


def arg(argv, name, default=None):
    values = []
    for i, a in enumerate(argv):
        if a == name:
            require(i + 1 < len(argv), "Missing argument: " + name)
            values.append(argv[i + 1])
        elif a.startswith(name + "="):
            values.append(a.split("=", 1)[1])
    require(len(values) <= 1, "Duplicate argument: " + name)
    return values[0] if values else default


def process_credentials(status):
    fields = dict(line.split(":", 1) for line in status.splitlines() if ":" in line)
    return int(fields["Uid"].split()[1]), int(fields["Gid"].split()[1]), fields["Groups"].split()


def service(unit):
    require(prop(unit, "ActiveState") == "active", "Service must be running for inspection")
    require(prop(unit, "Type") in ("simple", "exec", "notify"), "Unsupported systemd service Type")
    require(prop(unit, "DynamicUser") != "yes", "DynamicUser is not supported")
    require(not prop(unit, "RootDirectory") and not prop(unit, "RootImage"), "Chroot/container units are not supported")
    pid = int(prop(unit, "MainPID"))
    require(pid > 0, "No service MainPID")
    proc = Path(f"/proc/{pid}")
    argv = proc.joinpath("cmdline").read_bytes().rstrip(b"\0").decode().split("\0")
    exe = proc.joinpath("exe").resolve()
    require(exe.name in ("aetron-node", "node-aetensor"), "MainPID must be the node itself, not a wrapper")
    require(exe.is_file(), "Running binary was removed; fix installation first")
    require(not any(x in argv for x in ("--tmp", "--dev", "--alice", "--bob", "--charlie", "--dave", "--eve", "--ferdie")),
            "Temporary/development identity flags are not supported; use a persistent keystore")
    require(not any(a.split("=", 1)[0] in ("--password", "--password-interactive", "--node-key") for a in argv[1:]),
            "Use --password-filename and --node-key-file for secrets before preparing an upgrade")
    require(not arg(argv, "--database-path") and not arg(argv, "--keystore-remote"), "External database/remote keystore needs a separate procedure")
    wd = proc.joinpath("cwd").resolve()
    def absolute(value):
        p = Path(value)
        return (p if p.is_absolute() else wd / p).resolve()
    base, chain = arg(argv, "--base-path"), arg(argv, "--chain")
    require(base and chain, "Explicit --base-path and --chain FILE are required")
    base, chain = absolute(base), absolute(chain)
    require(chain.is_file(), "Use an existing raw chain-spec FILE; built-in chain names are not rewritten automatically")
    spec = json.loads(chain.read_text())
    cid = spec.get("id", "")
    require(re.fullmatch(r"[A-Za-z0-9_-]+", cid), "Invalid chain id")
    require(isinstance(spec.get("genesis", {}).get("raw", {}).get("top"), dict), "A raw chain spec is required")
    chain_dir = base / "chains" / cid
    require(chain_dir.is_dir() and any((chain_dir / n).exists() for n in ("db", "paritydb")), "Existing chain database not found")
    keys = absolute(arg(argv, "--keystore-path")) if arg(argv, "--keystore-path") else chain_dir / "keystore"
    status = proc.joinpath("status").read_text()
    uid, gid, groups = process_credentials(status)
    port = int(arg(argv, "--rpc-port", "9944"))
    require(0 < port < 65536, "Invalid RPC port")
    return {"unit": unit, "pid": pid, "argv": argv, "exe": str(exe), "binary_sha256": sha(proc / "exe"),
            "base": str(base), "chain": str(chain), "chain_sha256": sha(chain), "keystore": str(keys),
            "validator": "--validator" in argv, "port": port, "uid": uid, "gid": gid, "groups": groups,
            "unit_sha256": hashlib.sha256(run("systemctl", "cat", unit).encode()).hexdigest()}


def rpc(s, method, params=None):
    request = urllib.request.Request(f"http://127.0.0.1:{s['port']}", data=json.dumps({
        "jsonrpc": "2.0", "id": 1, "method": method, "params": params or []}).encode(),
        headers={"Content-Type": "application/json"})
    with LOCAL_RPC.open(request, timeout=10) as r:
        result = json.load(r)
    if "error" in result:
        raise Stop(f"RPC {method}: {result['error']}")
    return result["result"]


def compact(b, pos=0):
    require(pos < len(b), "Truncated SCALE compact")
    mode = b[pos] & 3
    n = (1, 2, 4, (b[pos] >> 2) + 5)[mode]
    require(pos + n <= len(b), "Truncated SCALE compact payload")
    value = int.from_bytes(b[pos:pos+n], "little") >> 2 if mode < 3 else int.from_bytes(b[pos+1:pos+n], "little")
    return value, pos + n


def digest(header):
    for item in header["digest"]["logs"]:
        b = bytes.fromhex(item.removeprefix("0x"))
        if len(b) < 6 or b[0] != 6 or b[1:5] not in (b"aura", b"BABE"):
            continue
        size, pos = compact(b, 5)
        data = b[pos:]
        require(size == len(data), "Invalid consensus digest length")
        if b[1:5] == b"aura":
            require(size == 8, "Invalid Aura slot")
            return "aura", int.from_bytes(data, "little"), None
        require(size in (13, 109) and data[0] in (1, 2, 3), "Unsupported BABE pre-digest")
        require(size == (13 if data[0] == 2 else 109), "Invalid BABE pre-digest payload")
        return "babe", int.from_bytes(data[5:13], "little"), int.from_bytes(data[1:5], "little")
    raise Stop("No supported Aura/BABE pre-runtime digest")


def authority_list(s, mode, at, slot=None):
    def call(name):
        return bytes.fromhex(rpc(s, "state_call", [name, "0x", at])[2:])
    if mode == "aura":
        b, stride, start = call("AuraApi_authorities"), 32, 0
    else:
        b, stride, start = call("BabeApi_current_epoch"), 40, 24
        require(len(b) >= 25, "Truncated BABE epoch")
        epoch_start, duration = struct.unpack_from("<QQ", b, 8)
        if slot is not None and slot >= epoch_start + duration:
            b = call("BabeApi_next_epoch")
            require(len(b) >= 25, "Truncated next BABE epoch")
            epoch_start, duration = struct.unpack_from("<QQ", b, 8)
        require(slot is None or epoch_start <= slot < epoch_start + duration, "BABE slot outside the reported epoch")
    n, pos = compact(b, start)
    require(0 < n <= 10000 and pos + n * stride <= len(b), "Invalid authority list")
    return [b[pos + i * stride:pos + i * stride + 32].hex() for i in range(n)]


def block_author(s, header):
    mode, slot, index = digest(header)
    auth = authority_list(s, mode, header["parentHash"], slot)
    index = slot % len(auth) if mode == "aura" else index
    require(index < len(auth), "Authority index outside epoch")
    return auth[index]


def status(s):
    health = rpc(s, "system_health")
    best_hash = rpc(s, "chain_getBlockHash")
    head = rpc(s, "chain_getHeader", [best_hash])
    final_hash = rpc(s, "chain_getFinalizedHead")
    final = rpc(s, "chain_getHeader", [final_hash])
    return {"version": rpc(s, "system_version"), "genesis": rpc(s, "chain_getBlockHash", [0]),
            "runtime": rpc(s, "state_getRuntimeVersion", [best_hash])["specVersion"],
            "peers": health["peers"], "syncing": health["isSyncing"], "best": int(head["number"], 16),
            "finalized": int(final["number"], 16), "best_hash": best_hash, "final_hash": final_hash,
            "mode": digest(head)[0], "head": head}


def key_check(s, st):
    if not s["validator"]:
        return None
    keys = Path(s["keystore"])
    require(keys.is_dir(), "Keystore missing: " + str(keys))
    names = {p.name for p in keys.iterdir() if p.is_file()}
    require(any(re.fullmatch(r"6772616e[0-9a-f]{64}", n) for n in names), "No GRANDPA key file in keystore")
    prefix = {"aura": "61757261", "babe": "62616265"}[st["mode"]]
    auth = authority_list(s, st["mode"], st["best_hash"])
    mine = [a for a in auth if prefix + a in names]
    require(len(mine) == 1, "Expected exactly one active authority key in the local keystore")
    # Test writes under the running service's mount namespace and numeric credentials.
    # The probe contains no key material and is immediately unlinked.
    needed = [str(keys / (prefix + mine[0]))] + [str(keys / n) for n in names if re.fullmatch(r"6772616e[0-9a-f]{64}", n)]
    probe = ("import os,tempfile; "
             + "[os.close(os.open(p,os.O_RDONLY)) for p in " + repr(needed) + "]; "
             + "fd,p=tempfile.mkstemp(prefix='.aetron-write-probe-',dir=" + repr(str(keys)) + "); os.close(fd); os.unlink(p)")
    group_arg = ["--groups", ",".join(s["groups"])] if s["groups"] else ["--clear-groups"]
    run("nsenter", "--target", s["pid"], "--mount", "--", "setpriv", "--reuid", s["uid"], "--regid", s["gid"],
        *group_arg, "python3", "-c", probe, timeout=20)
    if st["mode"] == "aura":
        seen, header = set(), st["head"]
        for _ in range(min(max(30, 6 * len(auth)), 512)):
            if int(header["number"], 16) == 0:
                break
            seen.add(block_author(s, header))
            if set(auth) <= seen:
                break
            header = rpc(s, "chain_getHeader", [header["parentHash"]])
        require(set(auth) <= seen, "Not every Aura authority authored recently; wait before restarting another validator")
    return mine[0]


def preflight(s):
    st = status(s)
    require(st["peers"] > 0 and not st["syncing"], "Node must have peers and finish syncing")
    require(0 <= st["best"] - st["finalized"] <= 5, "Finality is more than 5 blocks behind")
    return st, key_check(s, st)


def snapshot_sources(s):
    sources = [Path(s["base"])]
    extra = [Path(s["chain"])]
    if s["validator"]:
        extra.append(Path(s["keystore"]))
    for flag in ("--node-key-file", "--password-filename"):
        value = arg(s["argv"], flag)
        if value:
            require(Path(value).is_absolute(), flag + " must be absolute for backup")
            extra.append(Path(value).resolve())
    for path in extra:
        if not any(path == root or root in path.parents for root in sources):
            require(path.exists(), "Backup source missing: " + str(path))
            sources.append(path)
    # External symlink targets could contain databases/keys not included in this backup.
    for root in sources:
        if root.is_dir():
            for directory, dirs, files in os.walk(root):
                for name in dirs + files:
                    path = Path(directory) / name
                    if path.is_symlink():
                        target = path.resolve()
                        require(any(target == r or r in target.parents for r in sources),
                                "External symlink requires a separate backup procedure: " + str(path))
    return sources


def backup_space(sources, backup_root):
    for source in sources:
        require(source != backup_root and source not in backup_root.parents and backup_root not in source.parents,
                "Backup directory must be separate from node data")
    size = sum(int(run("du", "--summarize", "--bytes", source).split()[0]) for source in sources)
    require(shutil.disk_usage(backup_root).free > int(size * 1.1) + 1024 ** 3,
            f"Backup needs at least {int(size * 1.1) + 1024 ** 3} bytes free (including reserve)")
    return size


def systemd_arg(value):
    require(not any(ord(c) < 32 or ord(c) == 127 for c in value), "Control characters in service arguments")
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"').replace("%", "%%").replace("$", "$$") + '"'


def command_line(argv):
    return " ".join(systemd_arg(a) for a in argv)


def stable_service(s):
    return {k: v for k, v in s.items() if k != "pid"}


def version_tuple(value):
    match = re.match(r"v?(\d+)\.(\d+)\.(\d+)(?:-|$)", value)
    require(match, "Cannot compare node version: " + value)
    return tuple(map(int, match.groups()))


def target_arguments(argv, release_tag, allow_drop):
    args, removed = [], []
    if version_tuple(release_tag) < (0, 0, 7):
        return argv, removed
    entries = iter(argv)
    for entry in entries:
        flag, separator, _ = entry.partition("=")
        if flag in LEGACY_EVM_OPTIONS:
            if not separator:
                value = next(entries, None)
                require(value is not None and not value.startswith("--"), "Missing argument: " + flag)
            removed.append(flag)
        elif flag in LEGACY_EVM_SWITCHES:
            removed.append(flag)
        else:
            args.append(entry)
    require(not removed or allow_drop,
            f"{release_tag} removed these Ethereum RPC options: {', '.join(removed)}. "
            "Review the RPC migration, then prepare a new plan with --drop-legacy-evm-flags.")
    return args, removed


def confirm_install(unit, tag, full_backup):
    backup_text = "with a full database backup" if full_backup else "without a database backup"
    # Text-mode r+ creates a BufferedRandom stream, which requires seeking.
    # A terminal is not seekable; use separate read-only and write-only streams.
    try:
        with open("/dev/tty", "r") as tty_in, open("/dev/tty", "w") as tty_out:
            tty_out.write(f"Install {tag} on {unit} {backup_text}? type yes: ")
            tty_out.flush()
            answer = tty_in.readline().strip()
    except OSError as e:
        raise Stop("Cannot read terminal confirmation; run from an interactive terminal or use --yes for the prepared plan") from e
    require(answer == "yes", "Not confirmed; no service changes")


def main():
    parser = argparse.ArgumentParser(description="Prepare a pinned AETRON Linux/systemd upgrade; --apply executes the saved plan.")
    parser.add_argument("--unit", help="systemd service, auto-detected when exactly one node runs")
    parser.add_argument("--version", help="latest (default for dry run) or a published stable vX.Y.Z")
    parser.add_argument("--tarball", type=Path, help="use a local archive; still verified against the GitHub release")
    parser.add_argument("--backup", action="store_true", help="opt in to a full stopped-node database backup")
    parser.add_argument("--backup-dir", type=Path, help="enable a full backup in this directory (implies --backup)")
    parser.add_argument("--drop-legacy-evm-flags", action="store_true",
                        help="prepare a plan that removes the Frontier flags retired in v0.0.7")
    parser.add_argument("--apply", action="store_true", help="execute the existing plan for this unit")
    parser.add_argument("--yes", action="store_true", help="confirm the already prepared plan without a terminal prompt")
    parser.add_argument("--startup-timeout", type=int, default=900)
    parser.add_argument("--verify-timeout", type=int, default=900)
    opts = parser.parse_args()
    require(platform.system() == "Linux" and platform.machine() == "x86_64", "Run on a Linux x86_64 node server")
    require(sys.version_info >= (3, 9), "Python 3.9 or newer is required")
    require(os.geteuid() == 0, "Run as root")
    require(opts.startup_timeout >= 30 and opts.verify_timeout >= 30, "Timeouts must be at least 30 seconds")
    for tool in ("systemctl", "cp", "du", "sync", "nsenter", "setpriv", "python3"):
        require(shutil.which(tool), "Missing command: " + tool)
    os.umask(0o077)
    lock = open("/run/aetron-node-update.lock", "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        raise Stop("Another node updater is running on this host")
    unit = select_unit(opts.unit)
    private_dir(STATE)
    work = STATE / unit
    private_dir(work)
    plan_path = work / "plan.json"
    if not opts.apply:
        # A failing or no-op dry run must not leave a previous plan ready to apply.
        plan_path.unlink(missing_ok=True)
    log_file = open(work / "update.log", "a", buffering=1)
    def log(message):
        line = time.strftime("[%Y-%m-%d %H:%M:%S UTC] ", time.gmtime()) + message
        print(line, flush=True)
        print(line, file=log_file)
    s = service(unit)
    before, own_key = preflight(s)
    if opts.apply:
        require(not opts.drop_legacy_evm_flags, "Set --drop-legacy-evm-flags while preparing the plan")
        require(plan_path.is_file(), "Run the dry run first to prepare " + str(plan_path))
        plan = json.loads(plan_path.read_text())
        require(plan["schema"] == SCHEMA, "Old plan format; run a new dry run")
        require(stable_service(s) == plan["service"], "Service/configuration/binary changed since dry run; prepare a new plan")
        require(before["genesis"] == plan["before"]["genesis"] and before["runtime"] == plan["before"]["runtime"],
                "Network/runtime changed since dry run; prepare a new plan")
        require(not opts.version or opts.version == plan["release"]["tag"], "--apply uses the saved tag; omit --version or pass that exact tag")
        require(not opts.tarball, "--apply uses the verified cached archive; use --tarball only during dry run")
        require(not opts.backup or plan["backup_root"], "The saved plan has no database backup; prepare a new plan with --backup")
        require(not opts.backup_dir or str(opts.backup_dir.resolve()) == plan["backup_root"], "Backup location changed; prepare a new plan")
        release = plan["release"]
        archive, binary = Path(plan["archive"]), Path(plan["binary"])
        require(sha(archive) == release["sha256"] and sha(binary) == plan["binary_sha256"], "Cached release checksum mismatch")
    else:
        require(not opts.yes, "--yes is only valid with --apply")
        version = opts.version or "latest"
        require(version == "latest" or re.fullmatch(r"v\d+\.\d+\.\d+", version), "Use latest or vX.Y.Z")
        release = release_info(version)
        require(version_tuple(release["tag"]) >= version_tuple(before["version"]), "Downgrades are not supported")
        args, removed = target_arguments(s["argv"][1:], release["tag"], opts.drop_legacy_evm_flags)
        cache = work / (release["tag"] + "-" + release["sha256"][:16])
        private_dir(cache)
        archive = cache / ASSET
        if not archive.exists() or sha(archive) != release["sha256"]:
            tmp = archive.with_suffix(".part")
            if opts.tarball:
                shutil.copyfile(opts.tarball, tmp)
            else:
                log("Downloading " + release["url"])
                download_archive(release, tmp, log)
            require(sha(tmp) == release["sha256"], "Archive SHA256 mismatch; no service changes made")
            os.replace(tmp, archive)
        package = Path(tempfile.mkdtemp(prefix="package-", dir=cache))
        unpack(archive, package)
        binary = package / "aetron-node"
        run(binary, "--help", timeout=60)
        binary_hash = sha(binary)
        if s["binary_sha256"] == binary_hash:
            log(f"ALREADY INSTALLED: {release['tag']}; exact binary SHA256 matches. No restart needed.")
            return
        backup_root = (opts.backup_dir or Path("/var/backups/aetron-node")).resolve() if opts.backup or opts.backup_dir else None
        plan = {"schema": SCHEMA, "created_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                "release": release, "archive": str(archive), "binary": str(binary), "binary_sha256": binary_hash,
                "service": stable_service(s), "before": before, "target_arguments": args, "removed_flags": removed,
                "backup_root": str(backup_root) if backup_root else None}
    full_backup = plan["backup_root"] is not None
    backup_root = Path(plan["backup_root"]) if full_backup else work / "operations"
    private_dir(backup_root)
    sources = snapshot_sources(s) if full_backup else []
    size = backup_space(sources, backup_root) if full_backup else 0
    dest = INSTALL / (release["tag"] + "-" + plan["binary_sha256"][:12]) / "aetron-node"
    new_argv = [str(dest)] + plan["target_arguments"]
    # Freeze the effective process argument vector; dollar/percent characters are escaped for systemd.
    new_command = command_line(new_argv)
    log(f"PLAN {unit}: {before['version']} -> {release['tag']}; runtime {before['runtime']} ({before['mode']}) stays on chain")
    if version_tuple(before["version"]) < (0, 0, 7) <= version_tuple(release["tag"]):
        log("This release removes built-in Ethereum JSON-RPC (eth_*). Review any Ethereum clients before applying.")
    if plan["removed_flags"]:
        log("Remove retired flags: " + ", ".join(plan["removed_flags"]))
    log(f"Archive SHA256: {release['sha256']}; binary SHA256: {plan['binary_sha256']}")
    log(f"Preserve chain {s['chain']}, base {s['base']}, {len(new_argv)-1} arguments; validator={s['validator']}")
    if full_backup:
        log(f"Stopped-node backup: {backup_root}; approximately {size / 1024**3:.2f} GiB plus binary/configuration")
    else:
        log("Database backup: disabled. Keep old binary/configuration only; no automatic downgrade after new start.")
    log("Release notes: " + release["notes_url"])
    if not opts.apply:
        save(plan_path, plan)
        log("DRY RUN: service and databases unchanged; cache, plan, log and temporary keystore write probe only")
        log(f"Apply this exact plan: rerun this script with --unit {unit} --apply")
        return
    if not opts.yes:
        confirm_install(unit, release["tag"], full_backup)
    # Recheck configuration after the operator's pause; finality/keys are checked again too.
    fresh = service(unit)
    require(stable_service(fresh) == stable_service(s), "Service changed during confirmation")
    before, own_key = preflight(fresh)
    require(before["runtime"] == plan["before"]["runtime"], "Runtime changed during confirmation")
    backup = backup_root / (unit + "-" + time.strftime("%Y%m%dT%H%M%SZ", time.gmtime()))
    require(not backup.exists(), "Operation directory already exists; retry in a second")
    private_dir(backup)
    dropin = Path("/etc/systemd/system") / (unit + ".d") / DROPIN
    prior = dropin.read_bytes() if dropin.exists() else None
    run_state = {"plan": plan, "operation_dir": str(backup), "backup": str(backup) if full_backup else None,
                 "database_backup": full_backup, "backup_complete": False, "sources": [], "dropin": str(dropin),
                 "old_dropin_existed": prior is not None, "stage": "prepared"}
    save(backup / "operation.json", run_state)
    (backup / "unit-before.txt").write_text(run("systemctl", "cat", unit) + "\n")
    if prior is not None:
        (backup / "previous-dropin.conf").write_bytes(prior)
    shutil.copy2(f"/proc/{fresh['pid']}/exe", backup / "old-aetron-node")
    require(sha(backup / "old-aetron-node") == s["binary_sha256"], "Old binary backup mismatch")
    started_new, stopped, dropin_changed = False, False, False
    def stage(value):
        run_state["stage"] = value
        save(backup / "operation.json", run_state)
    try:
        # Install into a version+digest-specific path; never overwrite a running executable.
        dest.parent.mkdir(parents=True, exist_ok=True, mode=0o755)
        INSTALL.chmod(0o755)
        dest.parent.chmod(0o755)
        if dest.exists():
            require(sha(dest) == plan["binary_sha256"], "Existing install path has a different binary")
        else:
            shutil.copy2(binary, dest)
            dest.chmod(0o755)
        log("Stopping " + unit + (" for a consistent backup" if full_backup else " to switch the binary"))
        stopped = True
        run("systemctl", "stop", unit, timeout=300)
        require(prop(unit, "MainPID") == "0" and prop(unit, "ActiveState") in ("inactive", "failed"), "Service did not stop")
        require(not Path(f"/proc/{fresh['pid']}").exists(), "Previous process still exists; refusing concurrent node start")
        if full_backup:
            # Repeat the symlink inventory while the writer is stopped.
            require(snapshot_sources(s) == sources, "Backup sources changed; refusing an incomplete backup")
            stage("stopped-backup-in-progress")
            for i, source in enumerate(sources):
                target = backup / f"data-{i}"
                log("Backing up " + str(source))
                run("cp", "--archive", "--reflink=auto", "--sparse=always", "--", source, target)
                run_state["sources"].append({"source": str(source), "backup": str(target)})
            run_state["backup_complete"] = True
            stage("backup-complete")
        else:
            stage("stopped-no-database-backup")
        run("sync", "-f", backup)
        dropin.parent.mkdir(parents=True, exist_ok=True, mode=0o755)
        dropin_changed = True
        tmp = dropin.with_suffix(".tmp")
        tmp.write_text("# Managed by aetron-node-update.sh; recovery evidence: " + str(backup) + "\n[Service]\nExecStart=\nExecStart=" + new_command + "\n")
        tmp.chmod(0o644)
        os.replace(tmp, dropin)
        run("systemctl", "daemon-reload", timeout=60)
        require("path=" + str(dest) + " " in prop(unit, "ExecStart"), "Another drop-in overrides the updater; refusing start")
        stage("new-binary-may-have-migrated-database")
        started_new = True  # Set BEFORE start: even a failed start may have written database migrations.
        log("Starting new binary; database migrations may take several minutes")
        run("systemctl", "start", "--no-block", unit, timeout=30)
        deadline = time.monotonic() + opts.startup_timeout
        last = "RPC not ready"
        while time.monotonic() < deadline:
            try:
                st = status(s)
                pid = int(prop(unit, "MainPID"))
                if st["version"].split("-", 1)[0] == release["tag"][1:] and pid > 0 and sha(f"/proc/{pid}/exe") == plan["binary_sha256"]:
                    break
                last = "RPC/process version does not match the selected release"
            except Exception as e:
                last = str(e)
            time.sleep(5)
        else:
            raise Stop("Startup timed out: " + last)
        log("Verified new process and RPC version " + st["version"])
        first_new_best = max(before["best"], st["best"])
        deadline = time.monotonic() + opts.verify_timeout
        own_block = None
        while time.monotonic() < deadline:
            try:
                st = status(s)
                require(st["genesis"] == before["genesis"], "Genesis changed after restart")
                require(st["runtime"] == before["runtime"], "Runtime changed during binary upgrade; inspect network rollout")
                if s["validator"] and own_block is None and st["finalized"] > first_new_best:
                    header = rpc(s, "chain_getHeader", [st["final_hash"]])
                    for _ in range(256):
                        number = int(header["number"], 16)
                        if number <= first_new_best:
                            break
                        if block_author(s, header) == own_key:
                            own_block = number
                            break
                        header = rpc(s, "chain_getHeader", [header["parentHash"]])
                log(f"peers={st['peers']} syncing={st['syncing']} best={st['best']} finalized={st['finalized']} own-finalized-block={own_block if s['validator'] else 'not a validator'}")
                if st["peers"] > 0 and not st["syncing"] and st["best"] > before["best"] and st["finalized"] >= before["finalized"] + 3 and st["best"] - st["finalized"] <= 5 and (not s["validator"] or own_block is not None):
                    after = service(unit)
                    require(after["binary_sha256"] == plan["binary_sha256"] and after["argv"] == new_argv, "Running process/arguments changed")
                    run_state["after"] = st
                    run_state["own_finalized_block"] = own_block
                    stage("verified-success")
                    plan_path.unlink(missing_ok=True)
                    log("DONE: " + unit + " upgraded; " + ("backup/evidence: " if full_backup else "operation records (no database backup): ") + str(backup))
                    return
                last = "Health/finality/own finalized block requirements not reached"
            except Exception as e:
                last = str(e)
                log("Waiting: " + last[:300])
            time.sleep(10)
        raise Stop("Verification timed out: " + last)
    except BaseException as e:
        if started_new:
            stage("needs-operator-review-no-binary-rollback")
            log("CHECK REQUIRED: new binary may have migrated the database. It remains configured; no automatic downgrade or database restore.")
            log(f"Inspect: systemctl status {unit}; journalctl -u {unit} -n 100 --no-pager")
            log(("Backup/recovery evidence: " if full_backup else "Operation records (no database backup): ") + str(backup))
        elif stopped:
            if dropin_changed:
                if prior is None:
                    dropin.unlink(missing_ok=True)
                else:
                    dropin.write_bytes(prior)
                run("systemctl", "daemon-reload", timeout=60)
            run("systemctl", "start", "--no-block", unit, timeout=30)
            stage("aborted-before-new-start-old-service-restored")
            log("New binary never started; original service configuration restored and start requested")
        raise Stop(str(e) or "Interrupted") from e


def interrupted(signum, frame):
    raise Stop("Interrupted by signal " + str(signum))


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, interrupted)
    try:
        main()
    except (Exception, KeyboardInterrupt) as e:
        print("STOP: " + (str(e) or "Interrupted"), file=sys.stderr, flush=True)
        sys.exit(1)
AETRON_PY
