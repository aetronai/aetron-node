#!/usr/bin/env bash
# Install one AETRON node from a verified GitHub release on Linux with systemd.
set -euo pipefail
exec python3 - "$@" <<'AETRON_PY'
import argparse
import errno
import fcntl
import getpass
import hashlib
import http.client
import json
import os
from pathlib import Path
import platform
import pwd
import re
import shutil
import signal
import socket
import ssl
import subprocess
import sys
import tarfile
import tempfile
import time
import urllib.error
import urllib.request
import warnings

REPO = "aetronai/aetron-node"
ASSET = "aetron-node-linux-x86_64.tar.gz"
INSTALL = Path("/opt/aetron-node")
CONFIG = Path("/etc/aetron-node")
UNITS = Path("/etc/systemd/system")
DATA = Path("/var/lib")
LOCAL_RPC = urllib.request.build_opener(urllib.request.ProxyHandler({}))
NETWORKS = {
    "mainnet": ("aetron", "0xed62243b8824023257fe3d2887c2379dfcae9d55ec9727b9f56a6fde8283125d"),
    "testnet": ("aetron-testnet", "0x2e45803a320dbf6c0d3fc8bdc6059107aca00e6f285961a394d103c0391e1074"),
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


def prompt(message):
    try:
        with open("/dev/tty", "r") as reader, open("/dev/tty", "w") as writer:
            print(message, end="", flush=True, file=writer)
            return reader.readline().strip()
    except OSError as error:
        raise Stop("An interactive terminal is required. For RPC automation, pass --mode, --network and --yes.") from error


def check_ports(ports):
    require(all(1 <= port <= 65535 for port in ports) and len(set(ports)) == len(ports),
            "P2P, RPC and metrics ports must be distinct and in 1..65535")
    for port in ports:
        for family, address in ((socket.AF_INET, "0.0.0.0"), (socket.AF_INET6, "::")):
            if family == socket.AF_INET6 and not socket.has_ipv6:
                continue
            try:
                with socket.socket(family, socket.SOCK_STREAM) as sock:
                    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                    if family == socket.AF_INET6:
                        sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
                    sock.bind((address, port))
            except OSError as error:
                if family == socket.AF_INET6 and error.errno in (errno.EAFNOSUPPORT, errno.EADDRNOTAVAIL):
                    continue
                raise Stop(f"Cannot use port {port}: {error}") from error


def check_new(unit, name, base, chain):
    try:
        pwd.getpwnam(name)
    except KeyError:
        pass
    else:
        raise Stop(f"Service user {name} already exists")
    state = run("systemctl", "show", "--value", "-p", "LoadState", unit, timeout=30)
    require(state == "not-found" and not any(p.exists() or p.is_symlink() for p in
            (UNITS / unit, UNITS / (unit + ".d"), base, chain)),
            f"An existing service, drop-in, data or config uses {name}. Select a different --unit for a new node.")


def publish(source, destination, mode):
    # Create the file atomically on the destination filesystem and refuse replacement.
    with tempfile.TemporaryDirectory(prefix=".aetron-install-", dir=destination.parent) as tmp:
        staged = Path(tmp) / destination.name
        shutil.copyfile(source, staged)
        staged.chmod(mode)
        os.link(staged, destination)


def import_key(binary, chain, base, account, key_type, scheme):
    # The CLI recognizes a regular file, so use an anonymous Linux memory file.
    # The SURI stays out of argv and diagnostics can include input data.
    label = {"babe": "BABE", "gran": "GRANDPA"}[key_type]
    try:
        with warnings.catch_warnings():
            warnings.simplefilter("error", getpass.GetPassWarning)
            suri = getpass.getpass(f"{label} session key SURI (hidden): ").strip()
    except (getpass.GetPassWarning, EOFError, OSError) as error:
        raise Stop("Cannot read a hidden key from the controlling terminal") from error
    require(bool(suri) and not suri.startswith("//") and not any(ord(c) < 32 for c in suri),
            f"Enter the private {label} session key as a mnemonic or hex SURI")
    fd = os.memfd_create("aetron-session-key")
    with os.fdopen(fd, "wb") as key_file:
        key_file.write(suri.encode())
        key_file.flush()
        os.fchown(fd, account.pw_uid, account.pw_gid)
        os.fchmod(fd, 0o400)
        result = subprocess.run(
            [str(binary), "key", "insert", "--chain", str(chain), "--base-path", str(base),
             "--key-type", key_type, "--scheme", scheme, "--suri", f"/proc/self/fd/{fd}"],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, pass_fds=(fd,),
            cwd=base, user=account.pw_uid, group=account.pw_gid, extra_groups=[], timeout=60,
        )
    require(result.returncode == 0, f"{label} key import failed. Check the SURI and key type.")


def unit_config(unit, name, base, binary, chain, mode, sync, ports):
    p2p, rpc, metrics = ports
    validator = " --validator" if mode == "validator" else ""
    return (
        f"[Unit]\nDescription=AETRON {mode} node ({unit})\n"
        "Wants=network-online.target\nAfter=network-online.target\n\n"
        f"[Service]\nType=exec\nUser={name}\nGroup={name}\n"
        f"StateDirectory={name}\nStateDirectoryMode=0700\nWorkingDirectory={base}\n"
        f"ExecStart={binary} --chain {chain} --base-path {base} --name {name}"
        f" --port {p2p} --rpc-port {rpc} --prometheus-port {metrics}"
        f" --rpc-methods safe --sync {sync}{validator}\n"
        "Restart=on-failure\nRestartSec=5s\nTimeoutStopSec=120s\n"
        "UMask=0077\nNoNewPrivileges=yes\nPrivateTmp=yes\nProtectSystem=strict\nProtectHome=yes\n"
        "LimitNOFILE=65536\n\n[Install]\nWantedBy=multi-user.target\n"
    )


def rpc(port, method, params=()):
    request = urllib.request.Request(f"http://127.0.0.1:{port}", data=json.dumps({
        "jsonrpc": "2.0", "id": 1, "method": method, "params": list(params),
    }).encode(), headers={"Content-Type": "application/json"})
    with LOCAL_RPC.open(request, timeout=5) as response:
        reply = json.load(response)
    require("result" in reply, f"RPC {method} failed")
    return reply["result"]


def verify_start(unit, binary, tag, port, genesis, timeout):
    deadline = time.monotonic() + timeout
    last = "local RPC has not answered"
    while time.monotonic() < deadline:
        try:
            pid = int(run("systemctl", "show", "--value", "-p", "MainPID", unit, timeout=10))
            require(pid > 0 and Path(f"/proc/{pid}/exe").resolve() == binary,
                    "systemd is not running the installed executable")
            version = rpc(port, "system_version")
            require(version.split("-", 1)[0] == tag[1:], f"Unexpected local RPC version: {version}")
            require(rpc(port, "chain_getBlockHash", [0]) == genesis, "Unexpected local RPC genesis")
            return version, rpc(port, "system_health")
        except (OSError, Stop, ValueError, subprocess.TimeoutExpired) as error:
            last = str(error)
            time.sleep(2)
    raise Stop(f"Startup verification for {unit} timed out: {last}")


def main():
    parser = argparse.ArgumentParser(description="Install a new AETRON node as a Linux systemd service.")
    parser.add_argument("--mode", choices=("rpc", "validator"), help="node role (prompted if omitted)")
    parser.add_argument("--network", choices=NETWORKS, help="network (prompted if omitted)")
    parser.add_argument("--unit", help="systemd unit name, e.g. aetron-mainnet-rpc")
    parser.add_argument("--version", default="latest", help="latest (default) or a stable tag such as v0.0.7")
    parser.add_argument("--tarball", type=Path, help="local archive to verify against the selected GitHub release")
    parser.add_argument("--sync", choices=("full", "warp"), help="default: warp for mainnet RPC, full otherwise")
    parser.add_argument("--port", type=int, help="P2P port (mainnet 30333, testnet 30334)")
    parser.add_argument("--rpc-port", type=int, help="local RPC port (mainnet 9944, testnet 9945)")
    parser.add_argument("--prometheus-port", type=int, help="local metrics port (mainnet 9615, testnet 9616)")
    parser.add_argument("--startup-timeout", type=int, default=120, help="seconds to wait for local RPC (default 120)")
    parser.add_argument("--yes", action="store_true", help="confirm an RPC install with explicit --mode rpc and --network")
    opts = parser.parse_args()
    require(sys.version_info >= (3, 9), "Python 3.9 or newer is required")
    require(platform.system() == "Linux" and platform.machine() == "x86_64",
            "The published node installer requires Linux x86_64")
    require(os.geteuid() == 0, "Run with sudo or as root")
    for tool in ("systemctl", "systemd-analyze", "useradd", "userdel"):
        require(shutil.which(tool), f"Missing command: {tool}")
    require(Path("/run/systemd/system").is_dir(), "A running systemd instance is required")
    require(opts.version == "latest" or re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", opts.version),
            "Use latest or a stable vX.Y.Z tag")
    require(opts.startup_timeout >= 30, "--startup-timeout must be at least 30 seconds")
    require(not opts.yes or (opts.mode == "rpc" and opts.network), "--yes requires --mode rpc and --network")
    mode = opts.mode or prompt("Node role [rpc/validator, default rpc]: ").lower() or "rpc"
    require(mode in ("rpc", "validator"), "Choose rpc or validator")
    network = opts.network or prompt("Network [mainnet/testnet]: ").lower()
    require(network in NETWORKS, "Choose mainnet or testnet")
    name = (opts.unit or f"aetron-{network}-{mode}").removesuffix(".service")
    require(re.fullmatch(r"aetron-[a-z0-9][a-z0-9-]{0,23}", name), "Use an aetron-* unit name of up to 31 characters")
    unit = name + ".service"
    base = DATA / name
    chain = CONFIG / f"{name}-raw.json"
    offset = int(network == "testnet")
    ports = tuple(default + offset if value is None else value for value, default in
                  ((opts.port, 30333), (opts.rpc_port, 9944), (opts.prometheus_port, 9615)))
    sync = opts.sync or ("warp" if network == "mainnet" and mode == "rpc" else "full")
    require(mode == "rpc" or sync == "full", "Validator installation requires full sync")
    os.umask(0o077)
    with open("/run/aetron-node-update.lock", "a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise Stop("Another AETRON installer or updater is running on this host") from error
        check_new(unit, name, base, chain)
        check_ports(ports)
        install(opts, mode, network, name, unit, base, chain, sync, ports)


def install(opts, mode, network, name, unit, base, chain, sync, ports):
    release = release_info(opts.version)
    tag = release["tag"]
    require(tuple(int(part) for part in tag[1:].split(".")) >= (0, 0, 7), "Use AETRON Node v0.0.7 or newer")
    cid, genesis = NETWORKS[network]
    with tempfile.TemporaryDirectory(prefix="aetron-node-install-") as tmp:
        stage = Path(tmp)
        archive = stage / ASSET
        if opts.tarball:
            shutil.copyfile(opts.tarball, archive)
        else:
            print(f"Downloading {tag} from {REPO}", flush=True)
            download_archive(release, archive, lambda message: print(message, flush=True))
        require(sha(archive) == release["sha256"], "Release archive SHA256 mismatch")
        unpack(archive, stage)
        source = stage / "aetron-node"
        raw = stage / "chainspecs" / f"aetron-{network}-raw.json"
        require(raw.is_file(), f"Release does not include a raw spec for {network}")
        spec = json.loads(raw.read_text())
        require(spec.get("id") == cid and spec.get("bootNodes") and
                isinstance(spec.get("genesis", {}).get("raw", {}).get("top"), dict), "Unexpected raw chain spec")
        run(source, "--help", timeout=60)
        binary_hash = sha(source)
        binary = INSTALL / f"{tag}-{binary_hash[:12]}" / source.name
        p2p, rpc_port, metrics = ports
        print(f"Install {tag} as {unit} on {network}, role={mode}, sync={sync}")
        print(f"P2P={p2p}, local RPC={rpc_port}, local metrics={metrics}; data={base}")
        print(f"Release notes: {release['notes_url']}", flush=True)
        if mode == "validator":
            print("Use the session keys registered for this validator. Stop any former instance using those keys.", flush=True)
        if not opts.yes:
            message = "Confirm this install and that these keys are offline elsewhere. Type yes: " if mode == "validator" else "Install now? Type yes: "
            require(prompt(message) == "yes", "Installation cancelled")
        check_new(unit, name, base, chain)
        check_ports(ports)
        for directory in (INSTALL, binary.parent, CONFIG):
            private_dir(directory)
            directory.chmod(0o755)
        if binary.exists() or binary.is_symlink():
            require(not binary.is_symlink() and binary.stat().st_uid == 0 and not binary.stat().st_mode & 0o022
                    and sha(binary) == binary_hash, "Existing release binary is unsafe or differs from the archive")
        else:
            publish(source, binary, 0o755)

        account_created = base_created = chain_created = unit_created = False
        try:
            nologin = shutil.which("nologin") or "/usr/sbin/nologin"
            run("useradd", "--system", "--user-group", "--home-dir", base, "--no-create-home",
                "--shell", nologin, name, timeout=30)
            account_created = True
            account = pwd.getpwnam(name)
            base.mkdir(mode=0o700)
            base_created = True
            os.chown(base, account.pw_uid, account.pw_gid)
            publish(raw, chain, 0o644)
            chain_created = True
            if mode == "validator":
                for key_type, scheme in (("babe", "sr25519"), ("gran", "ed25519")):
                    import_key(binary, chain, base, account, key_type, scheme)
                keys = list((base / "chains" / cid / "keystore").iterdir())
                require(all(sum(1 for key in keys if re.fullmatch(prefix + r"[0-9a-f]{64}", key.name)
                                and key.is_file()) == 1 for prefix in ("62616265", "6772616e")),
                        "Expected one BABE and one GRANDPA key in the local keystore")
                for key in keys:
                    key.chmod(0o600)
                # Validator mode requires a persistent peer identity on first start.
                network_dir = base / "chains" / cid / "network"
                network_dir.mkdir(mode=0o700, exist_ok=True)
                os.chown(network_dir, account.pw_uid, account.pw_gid)
                node_key = network_dir / "secret_ed25519"
                run(binary, "key", "generate-node-key", "--chain", chain, "--file", node_key, cwd=base,
                    user=account.pw_uid, group=account.pw_gid, extra_groups=[], timeout=30)
                node_key.chmod(0o600)
            staged_unit = stage / unit
            staged_unit.write_text(unit_config(unit, name, base, binary, chain, mode, sync, ports))
            run("systemd-analyze", "verify", staged_unit, timeout=60)
            publish(staged_unit, UNITS / unit, 0o644)
            unit_created = True
            run("systemctl", "daemon-reload", timeout=60)
            run("systemctl", "start", "--no-block", unit, timeout=30)
            version, health = verify_start(unit, binary, tag, rpc_port, genesis, opts.startup_timeout)
            run("systemctl", "enable", unit, timeout=60)
        except BaseException:
            if unit_created:
                # Preserve the data and diagnostic logs after the node may have opened its database.
                subprocess.run(["systemctl", "disable", "--now", unit], check=False, timeout=180)
                print(f"Inspect with: journalctl -u {unit} -n 100 --no-pager", file=sys.stderr, flush=True)
            else:
                if chain_created:
                    chain.unlink()
                if base_created:
                    shutil.rmtree(base)
                if account_created:
                    subprocess.run(["userdel", name], check=False, timeout=30)
            raise
    print(f"Installed {unit}: {version}; peers={health['peers']} syncing={health['isSyncing']}")
    print(f"Logs and sync progress: journalctl -fu {unit}")


def interrupted(signum, frame):
    raise Stop(f"Interrupted by signal {signum}")


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, interrupted)
    try:
        main()
    except (Exception, KeyboardInterrupt) as error:
        print("STOP: " + (str(error) or "Interrupted"), file=sys.stderr, flush=True)
        sys.exit(1)
AETRON_PY
