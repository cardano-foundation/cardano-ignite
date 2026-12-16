# Description

Leios (Ouroboros Leios) testnet: hard-forks to the Dijkstra era at genesis and forges
endorser blocks. Built from source, mirroring the official ouroboros-leios testnet node
config. Endorser blocks only appear under transaction load, so start the tx-generator with
`make up-all`. Ships a Leios-aware cardano-db-sync (built from source) and a Leios Grafana
dashboard scoped to this testnet.

All components track the revisions pinned by the `rc-2026w50` tag of
[ouroboros-leios](https://github.com/input-output-hk/ouroboros-leios), except
cardano-db-sync, which that release does not pin.

## Cardano-Node

- **Version**: 11.3.0.164 (Leios)
- **Branch**: leios-main-compat (abef1282d)
- **Binary/Source**: Source

## Cardano-CLI

- **Rev**: bf1bd079f, pinned by the node's cabal.project
- **Binary/Source**: Source

## Cardano-DB-Sync

- **Branch**: jl/leios-w49 (a292ffa83)
- **Binary/Source**: Source

## Testnet Generation Tool

- **Branch**: karknu/leios-main (17ebea9c4)
- **Genesis cardano-cli**: rc-2026w50 release archive (see the
  `x-testnet_builder` args in `docker-compose.yaml`)

## Testnet

- **Pools**: 3
- **Load**: tx-generator (`c2`, `optional` profile) -> its local node
- **Voting**: each pool gets a BLS key registered as `blsKey` in the Shelley
  genesis; block producers run with `--shelley-bls-key`
- **Tx-submission**: `TxSubmissionLogicV2` by default (`TX_SUBMISSION_LOGIC_VERSION=1`
  selects V1)
