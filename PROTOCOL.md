# Shared document protocol

All the groups edit one document with the op-based Treedoc contract of the class, written by `fepecas/treedoc` in [docs/INTEGRATION.md](https://github.com/fepecas/treedoc/blob/main/docs/INTEGRATION.md) and its `DESIGN.md` (sections 3 to 6). That document is the reference. This file is the short version of what our nodes do to match it.

## Network

- Everyone joins the Wi‑Fi of the same router. Name and password are shared privately, not in any repo.
- The router has to:
  - use WPA2‑Personal, or WPA2/WPA3 mixed. Our Pis connect with WPA‑PSK, so a WPA3‑only network won't work.
  - have client isolation (AP or guest isolation) off. With it on, devices get an IP but can't reach each other.
  - let multicast through (discovery). If it doesn't, connect by hand with `Node.connect/1`.
- Cookie `cpd2026`, long names (`--name name@IPv4`, never `--sname`, never `.local`).
- Ports: TCP 4369 (epmd), TCP 4218 to 4228 (distribution), UDP 45892 (discovery). Laptops have to allow them in their firewall.
- Start every node with `-kernel prevent_overlapping_partitions false`. With the OTP default, when one link drops `global` also cuts the node's other links. Nothing here uses global names.
- Keep `net_ticktime` at the OTP default, 60 s, on every node: don't pass it to `Node.start/2` or `:net_kernel.start/2`, and don't set `-kernel net_ticktime`. Erlang doesn't agree on it between nodes. A node with 10 s expects a sign of life every few seconds, while one with 60 s only sends one every 15 s when idle, so after 10 s without edits the first one drops the second. We saw it between nodes with 10 and nodes with 60.

## Node names

- Our Pis: `<hostname>-<epoch>@<IPv4>`, e.g. `nerves-1a2b-3f9c07@192.168.1.23`. The epoch is 6 random hex chars kept in `/data` next to the operation log, so a Pi whose SD card is burned again comes back with a new name and never reuses a sequence number.
- Laptops: any `<name>@<IPv4>`, as long as no other machine ever uses the same name. The log is `datos/<name>.log`; deleting it and editing under the same name again would reuse sequence numbers.

## Process and messages

A process registered as `Crdt.Replica` receives `GenServer.cast/2`:

```elixir
{:remote, %{op: :ins, from: node, vc: %{node => n}, pos: [{bit, seq, node}], ch: "a"}}
{:remote, %{op: :del, from: node, vc: %{node => n}, pos: [{bit, seq, node}]}}
{:hello, node}   # "send me your whole history again"
```

- `vc[from]` is the number of the operation on its node: 1, 2, 3… with no gaps and no reuse. `vc[k]` for any other `k` is how many operations of `k` the origin had applied.
- `pos` is a path from the root. Bit 0 is left, 1 is right, and `{seq, node}` is the disambiguator. The last step carries the `{seq, from}` of the operation.
- `ch` is exactly one grapheme. The contract sets no size limit on it.
- A malformed message is ignored. It never crashes our replica.

### Where the implementations disagree (to coordinate, not changed here)

- **The last step of an insert.** This contract, and rule 4 of `fepecas` `INTEGRATION.md` ("the last step carries your `{seq, from}`"), put it on the sender. Neither `fepecas` (`valid_op?`) nor `daherrerag/treedoc-nerves` (`Message.validate`) checks it on receipt; we do, and ignore such an insert. For senders that follow the contract nothing changes. For one that doesn't, the others apply its insert and we don't, and every later operation of that author waits here.
- **Known block: Angie (f249d58).** Her node rejects a valid grapheme of 4101 bytes (her limit is 4096), and then waits for ever for every later operation of that author. After insert–delete–insert, her second insert has `vc[from] = 3` and last step `seq = 2`, which we reject (above). Until that is fixed on her side, **we don't claim compatibility with her implementation.**

## Order

The text is the in-order walk of the tree: left subtree, the char, right subtree, with steps of the same bit ordered by `{seq, node}`:

```elixir
def menor?([], []), do: false
def menor?([], [{bit, _, _} | _]), do: bit == 1
def menor?([{bit, _, _} | _], []), do: bit == 0
def menor?([x | r1], [x | r2]), do: menor?(r1, r2)
def menor?([x | _], [y | _]), do: x < y
```

Deleted chars stay as tombstones.

## Delivery

- After every local edit, one `{:remote, op}` per char to every node in `Node.list()`. Nothing is sent before the operation is on disk (`fsync`).
- An operation from `i` with clock `m` is a duplicate if `m[i] <= vc[i]`, is applied if `m[i] == vc[i] + 1` and `m[k] <= vc[k]` for every other `k`, and waits otherwise. After each one applied, the waiting ones are checked again.
- Every operation applied from the network is forwarded once, unchanged, to every node.
- The whole history, in applied order, is broadcast again on `:nodeup`, on `{:hello, node}`, and when the replica starts with nodes already connected. On start the replica also sends `{:hello, node()}`. Ours coalesces: all the `:nodeup` and `hello` that arrive before the broadcast goes out are answered by it, and at most one goes out every 2 s; one that arrives inside those 2 s is answered when they end, not dropped.

## Clock summary (an addition of ours, optional for other implementations)

```elixir
{:reloj, node, %{node => n}}   # GenServer.cast, broadcast to every node in Node.list()
```

- Every node broadcasts its own vector clock every 30 s (±20 % at random, so six nodes don't send at once). It is never forwarded, stored or answered.
- Why: an operation lost while connected (the receiver was offline for a moment, its buffer was full, a message never arrived) with no later operation of that author leaves nothing waiting, so nothing else notices. If a summary shows an author ahead of us, and it is still ahead 5 s later, we broadcast `{:hello, node()}` and the histories bring it. A request that brings nothing doubles the wait for the next one, up to 5 min.
- Compatible: it is one more cast to `Crdt.Replica`. The contract already says a malformed or unknown message is ignored, and the implementations we checked do (`fepecas` prints a notice and drops it; `daherrerag/treedoc-nerves` counts it as ignored). Nothing in an operation changes. A node that doesn't send summaries simply isn't used to detect what is missing; one that doesn't understand them loses nothing.
- Validated like a clock in an operation: `node` an atom other than `nil`, `true`, `false`; at most 10 000 entries, atoms to integers >= 0. Anything else is ignored.
- Cost, measured (`mix test --only medicion`): six nodes, 3000 operations each, 120 s with no edits: 220 packets and 12 445 bytes on the distribution links in total, ticks included (about 104 B/s for the six), no history request. For comparison, one round where every node broadcasts its whole history (what a periodic resend costs per period) was 90 005 packets and 162 MB.

## Discovery

Every 2 s, one UDP packet `crdt-treedoc-1 <node name>` to `233.252.1.32:45892`, TTL 1. On hearing one of another node not yet connected, `Node.connect/1`. Our nodes can also ask epmd on every address of their /24 which nodes it runs, every 10 s, but only after `CpdDoc.barrido(:encender)`: it is off by default, because 254 connection attempts every 10 s per node load the router. Connecting to any one node is enough: Erlang connects you to the rest.

Our implementation, tests and why it converges: [documento/](documento/).
