# Description

Three-continent A/B testnet with a large diameter. Twelve pools and twelve
clients sit on a static crossed-ladder topology around NA -> EU -> AS -> NA, so
blocks and transactions cross many hops and alternate between the A and B
variants at every hop. Peer sharing and ledger peers are off and
`STATIC_LOCALROOTS` is set, so a node only talks to its `EXTRA_LOCALROOTS`.

A/B and management use separate CPU sets. The defaults assume 8 cores with SMT
siblings n and n+8: cores 0-1 management, 2-4 variant A, 5-7 variant B. Override
`MGMT_CPUSET`, `POOL_PAIR_A_CPUSET` and `POOL_PAIR_B_CPUSET` on other hosts.

# Topology

Twelve ring positions: 0-3 NA, 4-7 EU, 8-11 AS, wrapping from AS back to NA.
Each position holds one A relay and its B twin.

| Continent | A pools | B pools (twins) |
|---        |---      |---              |
| NA        | p1, p2  | p7, p8          |
| EU        | p3, p4  | p9, p10         |
| AS        | p5, p6  | p11, p12        |

| Node   | Local roots                                                                          |
|---     |---                                                                                   |
| pXbp   | pXr1, pXr2 (two positions apart on its continent)                                    |
| pXrN   | pXbp, its twin, the other variant at both neighbouring positions, the client there   |
| cN     | the A and B relay at position N-1                                                    |

```
 NA (0-3)          EU (4-7)          AS (8-11)
 A0  A1  A2  A3    A4 .. A7          A8 .. A11 --+
 | \/ | \/ | \/ |                                |
 | /\ | /\ | /\ |                                |
 B0  B1  B2  B3    B4 .. B7          B8 .. B11 --+
```

c2 (NA), c6 (EU) and c10 (AS) are tx-generators at the same position on each
continent. Each feeds all 12 clients at `TPS` (default 4, so 12 in total) and
spends its own genesis key (`POOL_ID` 1, 2 and 3).

Every link except bp-relay is A-B, and swapping each A pool with its twin maps
the topology onto itself, so both variants see the same latencies and hops.
Every edge is declared on both endpoints.

Chords, extra A-B links S positions apart, would lower the diameter and raise
fan-in. This testnet has none:

| Chords | Relay diameter | bp to bp | Max relay degree |
|---     |---             |---       |---               |
| none   | 7              | 6        | 5                |
| 6      | 4              | 5        | 6                |
| 3 or 5 | 4              | 5        | 7                |
| 3,5    | 3              | 5        | 9                |

Chords 3,5 exceed the peer targets of 8 in `testnet.yaml`.
