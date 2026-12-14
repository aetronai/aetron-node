# Chain specs

Use the raw JSON file for the network you want to join. AETRON Node v0.0.8 rejects `--chain mainnet` and `--chain testnet`. Both release archives include these files under `chainspecs/`.

| Network | File | Genesis hash |
| --- | --- | --- |
| Mainnet | `aetron-mainnet-raw.json` | `0xed62243b8824023257fe3d2887c2379dfcae9d55ec9727b9f56a6fde8283125d` |
| Testnet | `aetron-testnet-raw.json` | `0x2e45803a320dbf6c0d3fc8bdc6059107aca00e6f285961a394d103c0391e1074` |

## Checking the network

From the extracted release directory, follow the [mainnet](../README.md#mainnet) or [testnet](../README.md#testnet) instructions. For an existing installation, keep its configured base path.

Read the genesis hash from your node on its local RPC port. Compare the `result` with the table above before using the node.

```bash
curl -fsS http://127.0.0.1:9944 \
  -H 'Content-Type: application/json' \
  -d '{"id":1,"jsonrpc":"2.0","method":"chain_getBlockHash","params":[0]}'
```

## Local test networks

The `dev`, `local`, `mainnet-fresh` and `testnet-fresh` presets use public test identities. For a shared development chain, generate the raw file once and copy it to each peer. Presets generated separately on different platforms can produce different genesis hashes.

```bash
./aetron-node export-chain-spec --chain dev --raw > dev-raw.json
```

Start each development peer with `--chain ./dev-raw.json`. Keep development keys and data directories separate from public networks.

## Where these files came from

The public raw specs were reconstructed from block zero of each network. The `genesis.raw.top` field contains the storage map at that block. An archive RPC can return the keys and values using the following methods.

```text
# page the keys at block 0
state_getKeysPaged ["0x", 1000, null, "<genesis hash>"]
# then one value per key
state_getStorage  ["<key>", "<genesis hash>"]
```

Mainnet genesis holds 106 keys, testnet 107, so this is a handful of requests.
Everything outside `genesis` — `id`, `protocolId`, `properties`, `bootNodes`,
`forkBlocks`, `badBlocks` — is carried over from the built-in spec of the same
code tree that launched the chain.

Both files produced the expected genesis hash when loaded by a node.

## Updating a spec

The genesis of a live chain never changes, so these files only need touching
when something outside genesis does — bootnodes, telemetry endpoints, the
protocol id. Editing anything under `genesis` changes the hash and breaks the
file for its network.
