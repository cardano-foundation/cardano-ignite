# Description

Dynamic counterpart of
[global_network_3c_ladder_xl](../global_network_3c_ladder_xl/): the same
continents, A/B setup, CPU sets and tx-generators, but pools laid out as on
mainnet and the topology left to ledger peers and peer sharing. 18 pools, each
with a bp, two public relays and a private relay, plus 24 clients: 96 nodes.

Pools p1-p9 are variant A and their twins p10-p18 variant B; each continent has
three A pools and their twins. c2 (NA), c10 (EU) and c18 (AS) are the
tx-generators, each feeding all 24 clients.

| Node           | Local roots              | Ledger peers | Peer sharing |
|---             |---                       |---           |---           |
| pXbp           | its three relays         | no           | no           |
| pXr1, pXr2     | own bp and sibling relay | yes          | yes          |
| pXr3 (private) | own bp                   | yes          | yes          |
| cN             | none                     | yes          | yes          |

Each pool registers pN.example, which resolves to its two public relays. The
peer targets in `testnet.yaml` are those of global_network, except that
`TargetNumberOf*BigLedgerPeers` are 0. Big ledger peers are drawn only from the
largest pools holding 90% of the stake. With 18 equal pools the last one in
that order (by key hash, so it differs per genesis) is never picked and the one
before it rarely, so their relays would get less fan-in than their twins.
Ordinary ledger peers still cover every pool.
`NO_INTERPOOL_LOCALROOTS=false` adds the inter-pool ring of
`cardano-node/cmd.sh`, which links pools by number, so nearly all of its links
stay within one variant.

Twins don't see the same neighbours, so compare A and B over all nine pairs and
over hours rather than minutes.

96 nodes overflow the host's default neighbour (ARP) table, `gc_thresh3=1024`:
the kernel logs "neighbor table overflow" and drops packets. Raise it first (add
it to `/etc/sysctl.d/` to keep it):

```
sudo sysctl -w net.ipv4.neigh.default.gc_thresh1=4096 \
  net.ipv4.neigh.default.gc_thresh2=8192 net.ipv4.neigh.default.gc_thresh3=16384
```
