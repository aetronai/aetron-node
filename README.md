# aetron-node

[AETRON](https://aetron.io) nodes serve Substrate JSON-RPC and record the proofs and payments for work performed by [miners](https://github.com/aetronai/aetron-miner). A separate service handles [Ethereum JSON-RPC](#ethereum-json-rpc).

[**AETRON Node v0.0.8**](https://github.com/aetronai/aetron-node/releases/tag/v0.0.8) prepares full nodes and validators for runtime 146. Installing the binary leaves the active runtime unchanged. The network activates runtime upgrades on chain.

This repository distributes prebuilt binaries, chain specs and a Docker image. The source tree is not public.

## Download

[![Linux x86_64](https://img.shields.io/badge/Download-Linux%20x86__64-1a1a1a?style=for-the-badge&logo=linux&logoColor=white)](https://github.com/aetronai/aetron-node/releases/latest/download/aetron-node-linux-x86_64.tar.gz)
[![macOS Apple Silicon](https://img.shields.io/badge/Download-macOS%20arm64-1a1a1a?style=for-the-badge&logo=apple&logoColor=white)](https://github.com/aetronai/aetron-node/releases/latest/download/aetron-node-macos-arm64.tar.gz)
[![Docker](https://img.shields.io/badge/Docker-ghcr.io-2496ed?style=for-the-badge&logo=docker&logoColor=white)](#docker)

The download buttons track the [latest release](https://github.com/aetronai/aetron-node/releases/latest). The commands below pin v0.0.8. Run the block for your platform in an empty directory. Both archives contain `aetron-node` and the two raw network specifications in `chainspecs/`.

### Linux x86_64

```bash
url=https://github.com/aetronai/aetron-node/releases/download/v0.0.8
archive=aetron-node-linux-x86_64.tar.gz
curl -fLO "$url/$archive" &&
curl -fLO "$url/SHA256SUMS" &&
awk -v file="$archive" '$2 == file' SHA256SUMS | sha256sum -c - &&
tar -xzf "$archive" &&
./aetron-node --version
```

### macOS on Apple Silicon

The macOS binary is signed with an Apple Developer ID and notarized by Apple.

```bash
url=https://github.com/aetronai/aetron-node/releases/download/v0.0.8
archive=aetron-node-macos-arm64.tar.gz
curl -fLO "$url/$archive" &&
curl -fLO "$url/SHA256SUMS" &&
awk -v file="$archive" '$2 == file' SHA256SUMS | shasum -a 256 -c - &&
tar -xzf "$archive" &&
./aetron-node --version
```

Both builds report `aetron-node 0.0.8-691629e088c`. To check the active runtime separately, read `specVersion` from the `state_getRuntimeVersion` RPC response.

## Upgrading to v0.0.8

1. Back up the database, keystore and service configuration. Keep the existing base path and raw chain spec.
2. Review RPC flags. The default and `--rpc-methods auto` both select safe methods, including on localhost. On live networks, the node rejects unsafe RPC on non-loopback addresses.
3. **Before restarting a validator**, check the [session keys and GRANDPA quorum](#validators). Schedule downtime if the remaining voters cannot maintain finality.
4. After restarting, check the version, peer connections, block imports and [finalized head](#checking-a-running-node). For validators, confirm participation before restarting the next one.

## Linux systemd

The installer requires Linux x86_64, systemd, Python 3.9+ and `ca-certificates`. Choose the network and node role when prompted.

```bash
curl -fLO https://raw.githubusercontent.com/aetronai/aetron-node/main/scripts/aetron-node-install.sh &&
sudo bash aetron-node-install.sh --version v0.0.8
```

For unattended installation of a regular testnet RPC node, run `sudo bash aetron-node-install.sh --version v0.0.8 --mode rpc --network testnet --yes`. Both roles bind Substrate RPC to localhost. Validator installation prompts for the registered BABE and GRANDPA session keys through the terminal with echo disabled.

If exactly one AETRON node is running under systemd, the updater detects its service on either network. Run the updater once to prepare a plan pinned to v0.0.8.

```bash
curl -fLO https://raw.githubusercontent.com/aetronai/aetron-node/main/scripts/aetron-node-update.sh &&
sudo bash aetron-node-update.sh --version v0.0.8
```

After reviewing the plan, apply it during the maintenance window.

```bash
sudo bash aetron-node-update.sh --apply
```

On a host with multiple AETRON nodes, add `--unit YOUR_SERVICE_NAME` to both updater commands, using the same service name each time. Add `--backup` when preparing the plan to take a full stopped-node backup. See the [systemd operator guide](docs/systemd.md) for ports, validator setup, upgrades from older releases and troubleshooting.

## Chain specs

**Pass the raw JSON file to `--chain` for either public network.** Version 0.0.8 rejects the names `mainnet` and `testnet`. Use the files in the extracted archive or the [chain specs in this repository](chainspecs/).

| Network | Spec file | Genesis hash |
| --- | --- | --- |
| Mainnet | `aetron-mainnet-raw.json` | `0xed62243b8824023257fe3d2887c2379dfcae9d55ec9727b9f56a6fde8283125d` |
| Testnet | `aetron-testnet-raw.json` | `0x2e45803a320dbf6c0d3fc8bdc6059107aca00e6f285961a394d103c0391e1074` |

After startup, query block zero on your local node and compare the result with the row for your network.

```bash
curl -fsS http://127.0.0.1:9944 \
  -H 'Content-Type: application/json' \
  -d '{"id":1,"jsonrpc":"2.0","method":"chain_getBlockHash","params":[0]}'
```

## Running

Choose one network for a new node. The examples below use the same default ports. For an existing node, keep its original base path.

### Testnet

```bash
./aetron-node \
  --base-path "$HOME/.aetron/testnet" \
  --chain ./chainspecs/aetron-testnet-raw.json \
  --name my-node
```

### Mainnet

```bash
./aetron-node \
  --base-path "$HOME/.aetron/mainnet" \
  --chain ./chainspecs/aetron-mainnet-raw.json \
  --name my-node
```

Each spec carries its network's bootnode, so there is no `--bootnodes` to pass.
Add the flag only to point at extra peers of your own.

### Local development

Start a temporary single-authority chain with public development keys.

```bash
./aetron-node --dev
```

Use `dev`, `local`, `mainnet-fresh` and `testnet-fresh` only for testing. For a shared development network, [export one raw spec](chainspecs/README.md#local-test-networks) and distribute it to all peers. Generating a spec separately on each platform can produce different genesis hashes.

### Checking a running node

Keep validator RPC private. For public RPC, use a separate full node behind a reverse proxy with access controls, request limits and origin checks.

```bash
curl -fsS http://127.0.0.1:9944 \
  -H 'Content-Type: application/json' \
  -d '{"id":1,"jsonrpc":"2.0","method":"system_health","params":[]}'

curl -fsS http://127.0.0.1:9944 \
  -H 'Content-Type: application/json' \
  -d '{"id":2,"jsonrpc":"2.0","method":"chain_getFinalizedHead","params":[]}'
```

On a public network, look for connected peers and `isSyncing` set to `false` after sync. Repeat the second query over several blocks to confirm that the finalized hash changes. If peers stay at zero, check the genesis hash, bootnode reachability and firewall rules.

## Docker

To run v0.0.8 on Linux x86_64, build the image from the root of this repository. The [Dockerfile](./Dockerfile) downloads the Linux release binary and copies the raw specs from this checkout.

```bash
docker build -t aetron-node:v0.0.8 --build-arg VERSION=v0.0.8 .
docker run --rm aetron-node:v0.0.8 --version
docker run -d --name aetron-node \
  -p 30333:30333 -p 127.0.0.1:9944:9944 \
  -v aetron-mainnet:/data \
  aetron-node:v0.0.8 \
  --base-path /data \
  --chain /etc/aetron/chainspecs/aetron-mainnet-raw.json \
  --name my-node \
  --rpc-external --rpc-methods safe
```

`--rpc-external` lets Docker forward connections to the container. The host publishes RPC only on `127.0.0.1:9944`. On Apple Silicon, use the native macOS binary for reliable peer connections.

### Compose

[`docker-compose.yml`](./docker-compose.yml) uses `ghcr.io/aetronai/aetron-node:latest`. To pin the local build above, set `image: aetron-node:v0.0.8` in the file's `x-common` section before starting services.

```bash
docker compose run --rm --no-deps mainnet --version
docker compose up -d mainnet
docker compose logs -f mainnet
```

To run both networks with separate ports and volumes, use `docker compose up -d mainnet testnet`. For a mainnet archive node, use `docker compose --profile archive up -d mainnet-archive`.

## Requirements

For a full node, start with 4 CPU cores, 8 GB of RAM and fast NVMe storage. Allow extra disk space for an archive node as its history grows.

The Linux build requires glibc 2.34 or newer and libstdc++ with `GLIBCXX_3.4.30`. Debian 12 and updated Ubuntu 22.04 systems provide these libraries. Minimal installations also need `ca-certificates` for secure connections.

## Ports

| Port | What | Flag |
| --- | --- | --- |
| 30333 | libp2p, peer to peer | `--port` |
| 9944 | Substrate JSON-RPC | `--rpc-port` |
| 9615 | Prometheus metrics | `--prometheus-port` |

30333 needs to be reachable for good peering. Running a second node on the same host means moving all three.

## Pruning and Archive Mode

For a new archive database, add `--state-pruning archive --blocks-pruning archive` to the startup command on the first run.

The first flag preserves historical state and the second keeps block bodies and justifications. If the node already pruned state, sync an archive node into a fresh base path to recover the full history.

## Ethereum JSON-RPC

Runtimes 145 and 146 use `pallet-revive`. To serve `eth_*` requests, run a separate `eth-rpc` server alongside the node. Install it separately from the node release archives.

The Ethereum chain IDs are **3355** for mainnet and **3356** for testnet. Native AET balances use 9 decimals. Ethereum RPC reports balances with 18 decimals.

## Subcommands

| Subcommand | What it does |
| --- | --- |
| `key` | Generate and inspect keys, insert them into the keystore |
| `export-chain-spec` | Produce a chain spec, with `--raw` for the deployable form |
| `export-blocks`, `import-blocks` | Move block data in and out of a node |
| `export-state` | Dump state at a block into a spec |
| `check-block` | Replay a stored block against its parent state and compare the state root. Requires the block body and parent state. This checks neither the seal nor GRANDPA finality. |
| `revert` | Roll the chain back by N blocks |
| `purge-chain` | Delete the database for a base path |
| `chain-info` | Print database metadata |

## Validators

Anyone can run a full node. Block production currently uses a permissioned validator set.

- **BABE** produces blocks. Check that the keystore contains the BABE and GRANDPA keys registered for the active session. Version 0.0.8 no longer copies Aura keys into the BABE role.
- **GRANDPA** finalizes blocks. Validator startup fails with `--no-grandpa`. Remove this flag before restarting.
- **Maintenance** requires checking the active GRANDPA voter set. Finality needs **more than two thirds of total voting weight**. With three equally weighted voters, all three must participate. Taking one offline pauses finality even if new blocks continue to appear.

## Public endpoints

Miners, gateways and applications can use the public Substrate RPC endpoints.

| | Mainnet | Testnet |
| --- | --- | --- |
| WebSocket | `wss://entrypoint-mainnet.aetron.ai` | `wss://entrypoint-test.aetron.ai` |
| HTTPS | `https://entrypoint-mainnet.aetron.ai` | `https://entrypoint-test.aetron.ai` |

Run your own node to manage availability and rate limits, serve archive queries, index the chain or operate a validator.

## Documentation

- [Running a Node](https://docs.aetron.io/docs/network/running-a-node) — the long version of this page
- [Networks and Endpoints](https://docs.aetron.io/docs/network/endpoints)
- [EVM Compatibility](https://docs.aetron.io/docs/blockchain/evm)
- [Explorer](https://explorer.aetron.io) · [Console](https://app.aetron.io)

Problems with a release or the image go in [Issues](https://github.com/aetronai/aetron-node/issues).
