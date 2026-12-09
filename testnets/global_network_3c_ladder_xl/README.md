# Description

[global_network_3c_ladder](../global_network_3c_ladder/) with eight ring
positions per continent instead of four: 24 pools, 24 clients, 96 nodes. Pools
p1-p12 are variant A and their twins p13-p24 variant B. c2 (NA), c10 (EU) and
c18 (AS) are the tx-generators, each feeding all 24 clients.

Chords 2, 3 and 4 give each relay 11 peers with 28% of the relay links
intercontinental, and a bp to bp diameter of 5. The peer targets in
`testnet.yaml` are 12 to cover them. Uses about 80 GiB of RAM. The CPU sets
are the same as the smaller testnet.

96 nodes overflow the host's default neighbour (ARP) table, `gc_thresh3=1024`:
the kernel logs "neighbor table overflow" and drops packets. Raise it first (add
it to `/etc/sysctl.d/` to keep it):

```
sudo sysctl -w net.ipv4.neigh.default.gc_thresh1=4096 \
  net.ipv4.neigh.default.gc_thresh2=8192 net.ipv4.neigh.default.gc_thresh3=16384
```

| Chords | Relay diameter | bp to bp | Max relay degree | Intercontinental relay links |
|---     |---             |---       |---               |---                           |
| none   | 13             | 10       | 5                | 8%                           |
| 3      | 6              | 6        | 7                | 20%                          |
| 2,3    | 5              | 6        | 9                | 21%                          |
| 2,3,4  | 4              | 5        | 11               | 28%                          |
