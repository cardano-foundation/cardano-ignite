# Description

Simple testnet with cardano-node and dingo, the Go node, side by side. The six
pools alternate between the two in a ring, so every ring link is between a
cardano-node and a dingo node. Peer sharing and ledger peers are on, and each
node aims for more established peers than its two ring neighbours, so both
node types have to find peers through the ledger and peer sharing.

dingo is built from the karknu fork, which adds an opt-in for private peer
addresses: without it dingo ignores the testnet's private addresses when they
come from the ledger or from peer sharing. `DINGO_PEER_ALLOW_PRIVATE_ADDRESSES=false`
on `make up` turns it off for a comparison.

dingo nodes sync from genesis, so the testnet starts without pre-built epochs.

## Cardano-Node

- **Version**: 11.2.3 (pools, c1), 11.1.3 (c2)
- **Branch**: -
- **Binary/Source**: Source

## Dingo

- **Version**: [cb29513](https://github.com/karknu/dingo/commit/cb29513534fd08efa0e0c383d37f10a2154ad791) (fork of [blinklabs-io/dingo](https://github.com/blinklabs-io/dingo))
- **Binary/Source**: Source

## Testnet

- **Pools**: 6 (p1, p3, p5 cardano-node; p2, p4, p6 dingo)
