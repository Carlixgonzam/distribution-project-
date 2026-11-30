# Why the document converges, and under which assumptions

The document is Treedoc [T] as an operation-based CRDT (CmRDT, [S] §2.4), with causal delivery, following the class contract ([PROTOCOL.md](../PROTOCOL.md)). Every claim below is one of three kinds, and says which:

- **proven**: follows from the code by the argument given here, for every execution;
- **tested**: checked by the named tests (random or real-node), not proven in general;
- **conditional**: holds only while the stated assumption holds (another replica keeps the operation, the network heals, the disk keeps what it says it wrote).

References, each checked against the PDF:

- [T] Preguiça, Marquès, Shapiro, Leția. A commutative replicated data type for cooperative editing. ICDCS 2009.
- [S] Shapiro, Preguiça, Baquero, Zawirski. Conflict-free Replicated Data Types. INRIA RR-7687, 2011.
- [A] Almeida. Approaches to Conflict-free Replicated Data Types. ACM Computing Surveys 57(2), 2024.

## 0. Summary

| claim | kind | where |
|---|---|---|
| concurrent `aplicar/2` effects commute, also a delete before its insert | proven (§2), tested | `treedoc_test.exs` |
| an operation is applied at most once, and only after what its clock says it depends on | proven (§3.1) | `causal_test.exs` |
| every operation is eventually applied everywhere | **conditional** (§3.2): some reachable replica keeps it durably, the network heals, the disk recovers | `cluster_test.exs`, `recuperacion_test.exs` |
| a name never numbers two different operations the same | **conditional** (§4): the log or its witness survives, or a peer reports first | `recuperacion_test.exs`, `replica_test.exs` |
| a new PosID lands strictly between its neighbours | proven (§5) | `treedoc_test.exs` |
| two words typed at the same place don't interleave | proven only for the pattern of §6, tested at random | `treedoc_test.exs` |
| replicas that applied the same operations show the same text (SEC) | proven from the rows above by [S] Theorem 2.2, **given** the delivery of the third row | §1 |

## 1. The theorem we rely on, and what it assumes

[S] Theorem 2.2: "Assuming causal delivery of updates and method termination, any op-based object that satisfies the commutativity property for all concurrent updates, and whose delivery precondition is satisfied by causal delivery, is SEC." Its proof assumes "delivery of updates to all correct replicas by reliable causal broadcast" ([S] §2.4: "delivers every message to every recipient exactly once and in an order consistent with happened-before").

What each hypothesis is here:

- **Commutativity of concurrent updates**: proven, §2.
- **Method termination**: `preparar_*` and `aplicar/2` are finite folds over the document. Proven by inspection.
- **Delivery precondition** (a delete needs its insert): causal delivery gives it, §2.
- **Reliable causal broadcast**: *causal* and *at most once* are proven (§3.1). *Every operation reaches every correct replica* is not proven: it depends on another replica still holding the operation and on the network healing (§3.2). We test it; we don't claim it in general.

So the conclusion we can state is: **replicas that applied the same set of operations show the same text (proven); every replica eventually applies every operation as long as the conditions of §3.2 hold (conditional, tested).**

The code follows the prepare/effect split of [S] §2.4 and [A] §3.1:

| | where | what |
|---|---|---|
| prepare | `Treedoc.preparar_insercion/5`, `preparar_insercion_tras/5`, `preparar_borrado/3`, `preparar_borrado_ids/2`, only on the node that edits | reads the state, picks the PosIDs |
| effect | `Treedoc.aplicar/2`, on every node | adds the char, or the tombstone |

## 2. Concurrent operations commute (proven)

The argument of [T] §2.2, for this code:

- `aplicar/2` of an insert puts `pos => ch` in a map; of a delete, adds `pos` to a set of tombstones. The text is the in-order walk of the map's keys (`menor?`, [T] §3.1) minus the tombstones.
- Two inserts with different PosIDs touch different keys: they commute. Two inserts never share a PosID if every author's `{seq, node}` is unique (§4) and the last step carries it (§5 and `Mensaje.leer`, which rejects an insert whose last step is not `{vc[from], from}`). If a broken peer did reuse one, `Map.update` keeps `min(ch1, ch2)` in either order, so even then the state doesn't depend on order.
- Deletes only grow a set: they commute with each other and with inserts. A delete applied **before** its insert (a peer that doesn't deliver causally) leaves the tombstone in the set, and the insert that comes later is hidden: same final state. We don't need this (causal delivery orders them), but it holds.

Tests: "aplicar conmuta aunque no haya entrega causal…" (300 random histories applied in shuffled, non-causal orders give the same document), "3 réplicas con entrega causal en órdenes aleatorios convergen", Figures 3 and 4 of [T].

## 3. Delivery

### 3.1 At most once, and in causal order (proven)

`CpdDoc.Causal` is the rule of the contract. For an operation from `i` with clock `m` at a replica with clock `vc`:

- `m[i] <= vc[i]`: duplicate, dropped. Since `vc[i]` only grows, an operation is applied at most once.
- `m[i] == vc[i] + 1` and `m[k] <= vc[k]` for every other `k`: applied. Every operation it depends on was applied before.
- otherwise it waits in the buffer, and is retried after each application.

This doesn't depend on FIFO links: any arrival order gives the same applied set. Test: `causal_test.exs` (every permutation of a causal history), "4 réplicas, cada operación llega entre 1 y 3 veces en cualquier orden".

### 3.2 Every operation reaches everyone (conditional)

Messages are lost when a link drops, a node is offline, the buffer is full, or the disk can't write. These are the mechanisms that bring an operation back, and each one's assumption:

| mechanism | what it does | assumption |
|---|---|---|
| forwarding | every operation applied from the network is sent once to every neighbour | the node that applied it is connected to the others at that moment |
| history on `:nodeup` | each node broadcasts its whole history (coalesced: at most one every 2 s) | the two nodes connect again |
| `{:hello, node()}` on start, on `unirse`, and when something is missing | each neighbour broadcasts its whole history (coalesced the same way) | some neighbour has the missing operation |
| something is missing | per author, the highest `seq` that the buffer waits for, or that a neighbour's clock summary has applied, above ours. If a deficit seen 5 s ago is still open, `{:hello, node()}`; a request after which none of what it was for arrived doubles the wait, up to 5 min. A full buffer (50 000) asks at once | same as above |
| clock summary `{:reloj, node, vc}` | every node broadcasts its clock every 30 s ±20 %; never forwarded | the summary of some node that has the operation reaches us |
| disk failure on a remote operation | it isn't applied, the clock doesn't move, it waits in the buffer; the replica retries the disk with backoff (1 s, doubling, up to 60 s) and then applies what is pending, without needing anyone to send it again | the disk comes back before the replica restarts; after a restart, the `hello` of the start gets it again |

The summary covers the case nothing else notices: an operation lost while connected, with no later operation of that author, so nothing waits for it. Test: "perdida estando conectado, sin nada en espera y con su autor ya desconectado…" (with summaries off, the same test fails). Its cost, measured with six nodes and 3000 operations each, in 120 s with no edits: 220 packets and 12 445 bytes on the distribution links (ticks included), no history request. A periodic resend of every history instead would cost 162 MB per round with that history (same measurement). That is why the periodic message is the clock, not the history.

Why a stuck buffer makes progress with one answer: a neighbour sends its history in the order it applied it, which is causal, and Erlang keeps order between two processes. So every operation of that stream arrives after its dependencies from the same stream, and is applied or dropped on arrival.

The general assumption, which no code can remove: **an operation that no reachable replica keeps durably is lost.** Each node keeps every operation it applied in its log, its own and others', so the condition is "one node that has it comes back". §7 shows the case where it doesn't, as a test.

Tests: `cluster_test.exs` (chain A‑B‑C, partition that heals, late node, restart, stress with cuts) and `recuperacion_test.exs` ("…lo que espera por una operación perdida pide historial y se destraba", "con el buffer lleno…", the disk tests), `replica_test.exs` ("…la deja en espera y reintenta sola").

## 4. Sequence numbers, and the assumptions behind "never repeat"

If a name numbered two different operations the same, the others would drop the second as a duplicate and the documents would differ for ever. Where the guarantee comes from, and where it stops:

- **The log** (`CpdDoc.Historial`). Every local batch is written with one `fsync` before it is applied or sent. Each line is `{:h, time, op}` (the time is only for the History tab); lines of the earlier format, the op alone, still load. On restart the log rebuilds document and clock, and numbering goes on. A cut last line is truncated (that batch never left the node). Each line has a CRC32; a damaged line in the middle keeps the valid prefix and moves the file aside. Ops loaded from the log go through `Mensaje.leer_guardada`, the structural check without the last-step rule of §5, so a log written by an older version still loads.
- **The witness** (`CpdDoc.Testigo`, `<log>.testigo`). Before every local batch, the highest `seq` of that name is written to the witness, with `fsync` and an atomic rename, and only then to the log. On start, a name whose witness is above what the log has lost operations it may have sent. It is retired: on a laptop editing is blocked (restart with another name); on the Pi the epoch is deleted if it belongs to that name, so the next boot has a new name.

| what happened | detected by | result |
|---|---|---|
| log deleted, witness kept | witness > log | name retired |
| log empty (0 bytes) | witness > log | name retired |
| whole lines removed from the end | witness > log | name retired |
| a line damaged in the middle | CRC | prefix kept, file aside, name blocked (laptop) / new epoch (Pi) |
| witness damaged | CRC | the current name is retired, new epoch |
| no witness, log present (older version) | | witness built from the log, keeps numbering |
| log and witness both gone, a peer has our operations | a peer sends an op of our name with `seq` above our clock | name retired from then on |
| disk full / write fails | the write returns an error | nothing applied or sent; local edits refused until the disk is back (§3.2) |
| crash between the witness and the log | witness > log | name retired, **although nothing was sent** (a false alarm, safe) |
| on the Pi, log and witness missing at start | | the epoch is deleted: a name that never sent anything costs nothing to change |

Assumptions, stated plainly. The guarantee holds if **the log or the witness survives**, or a peer reports our operations **before** the first new edit. It does **not** hold if:

- log and witness are both lost and the node edits before any peer reports (laptop that reuses its name, or a Pi whose epoch file survives alone in a wiped `/data`, which our start code prevents by deleting the epoch when log and witness are missing);
- the disk acknowledges an `fsync` it didn't do;
- two Pis draw the same random epoch (24 bits) with the same hostname and IP.

Tests: `recuperacion_test.exs` (describe "3. identidad"), `replica_test.exs` ("la época de la Pi se olvida si el log no prueba que sea segura"), `historial_test.exs`.

## 5. A new PosID lands strictly between its neighbours (proven)

Let `p` be the visible char left of the cursor, or the **left border** when inserting at index 0. The left border is written `[]` in the code but it is *not* compared with `menor?`: `menor?([], x)` treats `[]` as the root, which is after every PosID that starts with bit 0 (another group can create those, e.g. `[{0, 1, team}]`). Read `p = ⊥` for the border, below everything.

Let `f` be the next PosID after `p` in the full order, tombstones included (for `⊥`, the first PosID of the document), or `nil`. Let `d` be the new `{seq, node}`. In the code (`nuevo_posid/4`), for `⊥` the prefix test uses `[]`, which is a prefix of everything:

| case | new PosID | why `p < new < f` |
|---|---|---|
| `f == nil` | `p ++ [{1, d}]` (`[{1, d}]` for `⊥`) | right child of `p`, after everything in the subtree of `p`, and `p` is the last |
| `p` is a prefix of `f` (always, for `⊥`) | `f ++ [{0, d}]` | left child of `f`: before `f`. After `p`: `f` continues `p` with a bit-1 step (since `p < f`), and so does the new one. For `⊥`, `f` is the minimum and the new one is below it |
| otherwise | `p ++ [{1, d}]` | after `p`. `f` is not in the subtree of `p`, and `p`'s subtree has no element after `p` (it would come before `f`), so the new right child is still before `f` |

The paper's Algorithm 1 ([T] §3.2) has four cases because its paths may mix steps with and without a disambiguator. Here every step has one (the contract's format), so mini-siblings never need the extra cases. We looked for a counterexample with adjacent real PosIDs, tombstones and the balanced paste below, and found none; the random tests agree.

A paste is placed as a balanced subtree: the middle char goes between `p` and `f` by the table, the left half in its left subtree and the right half in its right, recursively. The new subtree is empty and lies between `p` and `f`. A child can have a smaller `seq` than its parent, because the bit, not the `seq`, decides the side. Each PosID ends in its own `{seq, node}`.

Tests: "[] es la raíz para menor?, no −∞; insertar al inicio queda antes de un PosID externo con bit 0", "insertar tras un PosID…", "insertar texto y borrar rangos coinciden con un String en 500 ediciones", "pegar 5000 caracteres…".

## 6. Interleaving (proven for one pattern only)

[A] §9.2 lists Treedoc among the CRDTs with the interleaving anomaly ("Hello Al Ciharcliee!"). What we can prove for this variant:

**Pattern.** Two runs start concurrently in the same gap `(p₀, f₀)`, and each author edits only inside their own run (typing forwards, backwards, in the middle, deleting) until they see the other's run. Then the two runs don't interleave.

**Why.** Both first chars are placed from the same `(p₀, f₀)`, so by §5 they are siblings with the same parent and bit: their subtrees are disjoint and each is contiguous in the in-order walk. Any later insert of an author inside their run has `p` or `f` (the one the new PosID hangs from) inside their own first char's subtree: in the middle both neighbours are; at the left edge `f` is the first element of the run (case 2 of §5); at the right edge `p` is the last (case 3). So the run stays in its subtree.

**Not claimed.** Runs that start in different gaps and grow towards each other, or edits after seeing the other's run, or three-way patterns. Treedoc can still interleave there.

Tests: "sin intercalado: dos tramos empezados a la vez, cada uno editado solo por dentro (300 ejecuciones)", the Alice/Charlie forwards and backwards tests, and "escrituras simultáneas en la misma posición…" with real nodes.

## 7. Offline and back (`CpdDoc.salir/0`, `CpdDoc.unirse/0`)

Offline, the replica drops every remote operation, doesn't answer `hello` or `:nodeup`, and broadcasts nothing; the Erlang node stays connected. It is a partition at the replica, as in Diego's leave/join. Local edits go on and go to the log. The state is in `<log>.fuera`, so it survives a restart.

`unirse` sends the whole history to every neighbour, and `{:hello, node()}`; each one answers with its own. The offline edits were made on a clock that doesn't include what was dropped, so they are concurrent with it and commute (§2).

**Decision: drop, not keep.** We could keep what arrives offline in a separate durable buffer, but then `salir` would no longer simulate a partition, which is the point of the demo, and it would duplicate the log machinery. Instead the condition is explicit: **an operation dropped while offline comes back on `unirse` if at least one node that has it is reachable then.** Every node keeps every operation it applied, so normally there are several copies.

| case | result | test (`recuperacion_test.exs`) |
|---|---|---|
| an operation waiting in the buffer when leaving | applied on `unirse`, when what it waited for comes | "una operación en espera al salir…" |
| restart while offline | still offline, `unirse` converges | "reiniciar estando fuera…" |
| two nodes offline at once | each brings its own on `unirse`; all converge after both | "dos nodos fuera a la vez…" |
| the author is gone on return | another node that applied it sends it | "el autor ya no está al volver…" |
| the only copy is lost (author connected only to the offline node, then gone for good) | **can't be recovered**: it exists nowhere. The others converge without it | "si la única copia se pierde…" |

## 8. Trust boundary, and what can't bring a node down

The cookie lets any connected node run any code here (`:rpc`), so there is no security against a peer. What we do is avoid accidents:

- Calls that change the document or the offline state (`{:local, _}`, `:salir`, `:unirse`) are answered `{:error, :solo_local}` if they come from another node. Reads (`:estado`, `:texto`, `:documento`, `:historial`) are allowed: Diego's web shows other nodes with them.
- `{:hello, node}` and `:nodeup` are answered by a broadcast of the history (all communication between nodes is broadcast), coalesced: one broadcast answers every request that arrived before it, at most one every 2 s, and one that comes inside those 2 s is answered when they end. A `hello` naming an atom that isn't connected opens no connection.
- A clock summary moves no data by itself; at worst it makes us ask for histories, spaced as above.
- No size limit beyond the contract's (`vc` up to 10 000 entries). A grapheme of any size and a path of any length are accepted.

| input or event | what happens | test |
|---|---|---|
| any term as `cast`, `send` or `call` to `Crdt.Replica` | ignored, counted in `ignoradas`; an unknown call answers `{:error, :desconocida}` | `replica_test.exs`, `cluster_test.exs` (1500 random terms from another node) |
| an insert whose last PosID step isn't `{vc[from], from}` | rejected, counted in `ignoradas`, not forwarded | `mensaje_test.exs`, `recuperacion_test.exs` |
| a `ch` of megabytes with many graphemes, a clock with 10 000+ entries | rejected without walking it | `mensaje_test.exs` |
| one grapheme of 4101 bytes, a path of 20 000 steps | accepted (no limit in the contract) | `mensaje_test.exs` |
| invalid UTF‑8 starting with a pictograph (`<<194, 169, 224>>`) | rejected (before, `String.first/1` raised and took the replica down) | `mensaje_test.exs` |
| 100 `hello` in a row | one broadcast of the history answers them all; one more `hello` inside the next 2 s is answered when they end | `recuperacion_test.exs` |
| a malformed clock summary | ignored, counted in `ignoradas` | `recuperacion_test.exs` |
| an edit or `salir` called from another node | `{:error, :solo_local}` | `recuperacion_test.exs` |
| out of order, repeated, waiting for one that never comes | waits (buffer of 50 000; beyond it the new waiting op is rejected and a `hello` is sent; what unblocks always gets in, because it doesn't wait) | `causal_test.exs`, `replica_test.exs`, `recuperacion_test.exs` |
| the disk fails (local or remote write, witness) | nothing applied or sent; retry with backoff; local edits answer `{:error, :disco_recuperando}` meanwhile; lines that did reach the log are applied and sent on recovery, never renumbered | `replica_test.exs`, `recuperacion_test.exs` |
| a log cut at any byte, or with any byte changed | truncated, or the valid prefix kept and the file moved aside | `historial_test.exs` |
| any `cast`/`call` to `CpdDoc.Descubrimiento` or `CpdDoc.Red` | ignored | `descubrimiento_test.exs` |
| the replica killed | the supervisor starts it again from its log and it catches up | `cluster_test.exs` |
| garbage UDP packets, a flood of announced names | ignored; at most 256 names become atoms | `descubrimiento_test.exs` |

## 9. Network

- **Discovery** (`CpdDoc.Descubrimiento`): the contract's multicast announcement every 2 s, and, only if turned on (`CpdDoc.barrido(:encender)`), a sweep of the /24 every 10 s that asks each address's epmd which nodes it runs. Both can be turned off and on from the console (`CpdDoc.descubrimiento/1`, `CpdDoc.barrido/1`). Connecting to one node is enough: Erlang connects the rest.
- **`prevent_overlapping_partitions false`.** With the OTP default, when one link drops, `global` also cuts the node's other links. We saw it with 3 nodes. We use no global names.

| value | what it is | source |
|---|---|---|
| `@grupo {233, 252, 1, 32}`, `@puerto 45_892`, `@etiqueta "crdt-treedoc-1 "`, every 2 s from the start | the announcement | contract (`fepecas/treedoc`, `INTEGRATION.md` L2) |
| `@barrer_cada 10_000`, first sweep after 1 s | sweep of the /24 | our choice |
| `@reintentar 30_000`, `@max_nombres 256`, `@nombre` regex | retry, atom cap, valid names | taken from `andresmosqueraw/treedoc-op-nerves` |
| sweep off by default on every node (`CpdDoc.barrido/1`, `CPD_DOC_BARRIDO=on` on a laptop) | | our choice: with several Pis it loaded the router's Wi‑Fi |

## 10. Why op-based

The first version was delta-state (Almeida, Shoker, Baquero 2018). [A] Table 2 compares the approaches; these rows are from it:

| [A] Table 2 row | op-based (now) | delta-state (before) |
|---|---|---|
| messaging (usual) | causal broadcast | epidemic at-least-once |
| open vs. closed systems | fixed set of participants | dynamic independent groups |
| message size | normally small | possibly small |
| partition tolerance | unsuitable for long partitions | good |

And one row that is ours, not the table's: op-based needs a durable log (§4); delta-state doesn't. We moved to op-based so all the groups edit one document with the same contract.

## 11. Limitations

- **Tombstones and history grow for ever.** Removing tombstones needs causal stability ([A] §4.1 defines it; [A] §9.2: "Tombstone removal can be achieved resorting to causal stability") or the distributed commit of [T] §4.2, and every participant known. [A] §4.2 (the partially ordered log) uses causal stability to prune; we have no such log. Fine for a demo.
- **A request sends whole histories.** Coalesced and spaced, but with six nodes one request costs every neighbour's history to every node: 162 MB on the network with 3000 operations per node and deep paths (measured). It happens on connections and when something is really missing, never periodically.
- **What the summary can't detect.** An operation that no reachable node has applied (§7), or one whose author's summary never arrives and that no other node has. It also assumes a summary is not older than the operations its sender already forwarded to us; Erlang keeps order between two processes, so it holds while the link doesn't change.
- **Typing char by char at the end makes the path one step longer per char.** The §4.1 balancing of [T] reuses disambiguators, and the contract wants the operation's own in the last step.
- **The clock gets one entry per node name.** A retired name, or a Pi that changes IP, adds one.
- **Known integration block with Angie (f249d58).** Her implementation rejects one valid grapheme of 4101 bytes (limit 4096), and after insert–delete–insert her second insert has `vc[from] = 3` and last step `seq = 2`. We follow the contract and reject it; then every later op of hers waits here for ever (the `hello` requests back off up to 5 min). **We don't claim compatibility with her implementation until that is fixed on her side.** Test: "bloqueo de integración conocido (Angie, f249d58)".
