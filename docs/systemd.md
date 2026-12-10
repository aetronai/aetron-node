# AETRON Node on Linux with systemd

Use an x86_64 Linux host with systemd, Python 3.9 or later, `ca-certificates`, and HTTPS access to GitHub. Ubuntu 22.04 and Debian 12 or newer provide the libraries required by the node binary. The updater also uses GNU coreutils and util-linux. Run the commands with `sudo` or from a root shell.

## Install a new node

```bash
curl -fLO https://raw.githubusercontent.com/aetronai/aetron-node/main/scripts/aetron-node-install.sh
sudo bash aetron-node-install.sh
```

Choose a role (`rpc` or `validator`) and a network (`mainnet` or `testnet`). The installer downloads a stable release, checks the archive against `SHA256SUMS` and the GitHub asset digest when available, and installs the matching raw chain spec. It creates a dedicated, unprivileged systemd user and enables the service after verifying the executable, version, and genesis over the local RPC. Chain sync continues in the background.

Install a testnet RPC node without prompts:

```bash
sudo bash aetron-node-install.sh --mode rpc --network testnet --yes
journalctl -fu aetron-testnet-rpc
```

Install a mainnet validator from an interactive SSH terminal:

```bash
sudo bash aetron-node-install.sh --mode validator --network mainnet
journalctl -fu aetron-mainnet-validator
```

Before moving session keys, stop the previous node that uses them. At the hidden prompts, enter the secret URIs for the registered BABE (sr25519) and GRANDPA (ed25519) session keys. Use dedicated session keys for this purpose and keep wallet recovery phrases separate. The installer uses an anonymous Linux memory file to pass each secret to `key insert`. The keys are stored in the service's local file keystore and are accessible to its user and root. The installer generates a separate persistent P2P key locally. The validator set is currently permissioned, so installing the keys and starting the service does not enroll a new validator.

| Network | P2P | RPC on localhost | Metrics on localhost |
| --- | --- | --- | --- |
| Mainnet | 30333 | 9944 | 9615 |
| Testnet | 30334 | 9945 | 9616 |

For another instance on the same network, choose a unique `--unit aetron-…` and distinct values for `--port`, `--rpc-port`, and `--prometheus-port`. The default unit name follows `aetron-<network>-<role>`. Data goes in `/var/lib/<unit-name>`, the raw spec in `/etc/aetron-node/`, and the binary in `/opt/aetron-node/`. Mainnet RPC uses warp sync by default. Testnet and validators use full sync. To use full sync for mainnet RPC, add `--sync full`. Pin a release with `--version v0.0.7`. Use `--tarball /path/to/archive` to verify a local archive against the published release.

RPC listens on loopback with `safe` methods. For remote clients, put an HTTPS reverse proxy with request limits in front of RPC. Open the P2P port separately as needed for peering.

Check sync status, for example on testnet:

```bash
curl -fsS http://127.0.0.1:9945 -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"system_health","params":[]}'
```

A fresh node may have zero peers while it starts. Once sync is complete, check that it has peers, `isSyncing` is false, and the finalized height advances. If setup fails after the node starts, the installer tries to stop the service and keeps its data for diagnosis. After addressing the cause, run `systemctl enable --now <unit>`.

## Upgrade an existing systemd node

The updater supports services that launch the node binary directly with an existing database, an explicit `--base-path`, `--chain /path/to/raw.json`, and local HTTP RPC. If you use a keystore password or an explicit P2P key, supply their paths via `--password-filename` and `--node-key-file`. If exactly one AETRON node is running under systemd, the updater detects its service on either network.

```bash
curl -fLO https://raw.githubusercontent.com/aetronai/aetron-node/main/scripts/aetron-node-update.sh
sudo bash aetron-node-update.sh
sudo bash aetron-node-update.sh --apply
```

On a host with multiple AETRON nodes, add `--unit YOUR_SERVICE_NAME` to both updater commands, using the same service name each time.

The first invocation saves a plan pinned to a release, archive digest, and service configuration. The second applies that plan after you type `yes`. To automate an already prepared plan, use `--apply --yes`. Prepare a fresh plan if the service or the on-chain runtime changes. By default the updater copies the old binary and service configuration. Add `--backup` when preparing the plan to copy the stopped node's data to `/var/backups/aetron-node`, or choose another location with `--backup-dir /mnt/backups/aetron-node`. Allow downtime for the copy.

The updater checks peers and finality before it stops the service. It preserves the base path and raw spec and verifies that the best and finalized blocks advance after restart. For a validator, it also waits for a new finalized block authored after it verified the new process. Upgrade one validator at a time and wait for `DONE` before continuing. If needed, extend the timeouts with `--apply --startup-timeout 1800 --verify-timeout 1800`.

### Downloading on a slow connection

The installer and updater retry interrupted archive downloads and resume where the download server supports it. If the archive transfer keeps timing out, download the release archive on a different machine, copy it to the server, and prepare the upgrade using that file:

```bash
sudo bash aetron-node-update.sh --version v0.0.7 --tarball /path/to/aetron-node-linux-x86_64.tar.gz
```

Use the tag of the archive you copied. Both scripts still fetch the release metadata and checksum from GitHub and verify the local archive. Once the plan is ready, apply it with `--apply`.

### Upgrading to v0.0.7 for runtime 145

Version 0.0.7 removes the built-in Ethereum JSON-RPC. On runtime 145, a separate `eth-rpc` server provides `eth_*`. If the current service has retired Frontier options, the updater lists them while preparing the plan. Review dependent Ethereum clients, then prepare the plan again with `--drop-legacy-evm-flags`. The apply step reads the approved list from the plan. Upgrade the node binaries before activating runtime 145. [v0.0.7 release notes](https://github.com/aetronai/aetron-node/releases/tag/v0.0.7)

If an older node already stalled at the runtime activation block, the normal health checks may stop the updater. Recover it by backing up the stopped node and its configuration, installing the compatible binary from a verified archive, keeping the original raw spec, database and keystore paths, and removing the retired Frontier options from the service command. After starting the service, verify the genesis, the reported version, and advancing finality.

### Logs and recovery

```bash
systemctl status aetron-testnet-rpc --no-pager
journalctl -u aetron-testnet-rpc -n 150 --no-pager
sudo cat /var/lib/aetron-node-updater/aetron-testnet-rpc.service/update.log
```

If verification fails after a start attempt, the updater leaves the new binary configured. It might already have changed the database format. Check compatibility before using an older binary, and recover from a complete backup separately from the running database if needed. In `operation.json`, `backup_complete` records whether the data copy finished. The updater prints the operation directory. For an upgrade without a full backup, the records are under `/var/lib/aetron-node-updater/<unit>.service/operations/`.
