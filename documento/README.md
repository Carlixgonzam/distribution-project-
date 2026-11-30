# documento

Shared text document. Every node keeps a full copy as an op-based Treedoc CRDT, applies the others' operations in causal order and broadcasts its own. No central server. It speaks the class contract, so it edits the same document as the other groups ([PROTOCOL.md](../PROTOCOL.md)). Why it converges: [CRDT.md](CRDT.md). Run everything below from this folder.

## Editing (IEx on a laptop, or `ssh` to a Pi)

```elixir
CpdDoc.insertar(0, "Hola mundo")    # at a visible index
CpdDoc.borrar(4, 6)                 # 6 chars from index 4
CpdDoc.texto()
CpdDoc.estado()                     # node, neighbours, clock, waiting operations
CpdDoc.conectar("nombre@192.168.1.23")
CpdDoc.editar(%{del: [posid], ancla: posid, ins: "x"})  # by PosID, atomic (what the web uses)
CpdDoc.salir()                      # offline: neither sends nor receives, the node stays connected
CpdDoc.unirse()                     # back: sends its history, asks for the others', merges by clock
```

Edits only work from the node's own IEx (or its own web). A call from another node that edits, or calls `salir`/`unirse`, answers `{:error, :solo_local}`; reads are allowed.

## Offline edits without disconnecting the node (for the demo)

`CpdDoc.salir()` puts the replica offline. The Erlang node stays connected (`vecinos` still lists the others), but the replica:

- drops every `{:remote, op}` that arrives (counted in `descartadas`) and answers no `{:hello, _}` or `:nodeup`,
- keeps editing locally: each edit goes to the log as always, but nothing is broadcast.

`CpdDoc.unirse()` sends its whole history to every node and `{:hello, node()}`, so every node sends back its own. The vector clocks do the rest (CRDT.md §3): what a node already has is dropped as a duplicate, what is missing is applied in causal order, and the offline edits are concurrent with the others' and commute. The offline state is kept in `<log>.fuera`, so a node that restarts while offline stays offline until `CpdDoc.unirse()`.

What is dropped offline is **not** kept. It comes back on `unirse` only if some node that has it is reachable then. Every node keeps every operation it applied, so normally several do. But if its author was connected only to the offline node and is gone for good, it is lost (CRDT.md §7).

```elixir
# on c
CpdDoc.salir()
CpdDoc.insertar(0, "C ")            # only on c
# on a and b, edits that c doesn't see
CpdDoc.ver()                        # on c: FUERA DE LÍNEA, descartadas > 0
# on c
CpdDoc.unirse()                     # a few ms later all three have the same text
```

## Seeing a node's state (for the demo)

```elixir
CpdDoc.ver()        # panel: node, neighbours, clock, counters, text, raw document, last 10 operations
CpdDoc.raw()        # only the raw part of the panel
CpdDoc.mirar()      # redraws the panel every second for 60 s, to leave it on the TV
CpdDoc.mirar(300)   # the same, for 300 s
```

What each part of the panel is:

- `vecinos`: the nodes this one is connected to right now.
- `reloj`: the vector clock, how many operations of each author this node has applied.
- `FUERA DE LÍNEA`: shown only after `CpdDoc.salir()`, with how many remote operations were dropped.
- `DISCO`: shown only while the log can't be written. Remote operations wait, local edits answer `{:error, :disco_recuperando}`, and the replica retries by itself.
- `BLOQUEADO`: this name can't number again (log damaged or lost, see "Identity" below). Restart with another name.
- `espera`: operations received but waiting for one they depend on (should go back to 0). `recibidas` are the ones applied from the network, `duplicadas` the ones that arrived again and were dropped (normal: every node forwards what it applies, so a node's own operations come back to it), `ignoradas` messages that don't follow the contract.
- `texto`: the whole document as the user sees it, with its line breaks, after `│`.
- `raw`: the Treedoc itself, in the in-order walk: each char with its PosID, a path of `bit·seq·node` steps from the root (bit 0 left, 1 right), and the tombstones marked `borrado`. A path longer than 4 steps shows only its last 2.
- `últimas operaciones`: who did what, as `author #seq`.

On the Pi it works the same over `ssh`, or with the Pi on the classroom TV by HDMI and a USB keyboard.

## Laptop

```sh
mix deps.get
MIX_TARGET=host mix test
MIX_TARGET=host iex --name <name>@<your ip> --cookie cpd2026 \
  --erl "-kernel inet_dist_listen_min 4218 inet_dist_listen_max 4228 prevent_overlapping_partitions false" -S mix
```

- Nodes on the same network find each other by multicast within a few seconds. If not, `CpdDoc.conectar("<node>")`.
- The log is `datos/<name>.log`, next to `datos/<name>.log.testigo`. Never delete them and keep editing under the same name: pick another name instead.
- Discovery from the console of any node (laptop or Pi; it goes back to the defaults when the node restarts):

  ```elixir
  CpdDoc.descubrimiento()            # on or off, sweep on or off, names heard
  CpdDoc.descubrimiento(:apagar)     # no announcing, listening or connecting; links already up stay
  CpdDoc.descubrimiento(:encender)
  CpdDoc.barrido(:encender)          # also ask every address of the /24, every 10 s
  CpdDoc.barrido(:apagar)
  ```

- The sweep is off by default everywhere: it tries a connection to each of the 254 addresses every 10 s, which loads the router's Wi‑Fi. Turn it on only if multicast doesn't get through. `CPD_DOC_BARRIDO=on` turns it on from the start on a laptop.

## Identity: what happens if the log is lost

Next to the log there is a witness, `<log>.testigo`, with the highest sequence number each name reserved, written before every local edit. On start, if the log has fewer operations of a name than the witness says, that name is retired: on a laptop `CpdDoc.insertar` answers `{:error, :reiniciar_con_otro_nombre}` (start with another `--name`); on the Pi the epoch is deleted, so the next boot has a new name. The same happens if a neighbour sends back an operation of ours that our log doesn't have. Details and the cases it does not cover: CRDT.md §4.

## Web interface (Diego's `Crdt.Web`), three nodes on one laptop

The page is Diego's, from `daherrerag/treedoc-nerves` (`lib/crdt/web/index.html` at 018dd39, unchanged). Its server is `CpdDoc.Web`, his `Crdt.Web` with the replica calls going through `CpdDoc.Web.Adaptador`. The page reads `GET /state` (the visible chars with their PosIDs) and sends `POST /edit` with `{del: [ids], after: id, ins: text}`. That edit is applied by PosID, not by index, in one replica call (`CpdDoc.editar/1`): delete, insert, log and broadcast together. Each page talks only to its own node; edits travel between nodes by the Erlang broadcast of PROTOCOL.md.

Once, from this folder:

```sh
mix deps.get
mix compile
```

Three terminals, one node each (name, web port, data folder):

```sh
CPD_DOC_WEB=4001 CPD_DOC_DATOS=datos/a iex --name a@127.0.0.1 --cookie cpd2026 \
  --erl "-kernel inet_dist_listen_min 4218 inet_dist_listen_max 4228 prevent_overlapping_partitions false" -S mix
CPD_DOC_WEB=4002 CPD_DOC_DATOS=datos/b iex --name b@127.0.0.1 --cookie cpd2026 \
  --erl "-kernel inet_dist_listen_min 4218 inet_dist_listen_max 4228 prevent_overlapping_partitions false" -S mix
CPD_DOC_WEB=4003 CPD_DOC_DATOS=datos/c iex --name c@127.0.0.1 --cookie cpd2026 \
  --erl "-kernel inet_dist_listen_min 4218 inet_dist_listen_max 4228 prevent_overlapping_partitions false" -S mix
```

On `127.0.0.1` there is no multicast discovery (the name has no LAN IPv4), so connect them by hand, in the terminal of `c`:

```elixir
CpdDoc.conectar("a@127.0.0.1")
CpdDoc.conectar("b@127.0.0.1")
```

Open one browser tab per node:

- a: http://localhost:4001
- b: http://localhost:4002
- c: http://localhost:4003

The web listens on 127.0.0.1 only. To use the LAN IPv4 instead (and get discovery), put it in `--name`. On the Pi it starts by itself on every interface: `http://<ip of the Pi>:4000` (no login: anyone on the router's network can edit through it).

Two things added to Diego's page, and nothing else of its look:

- **History** tab: every edit applied on the node (or on the one picked in the selector), newest first. One row per edit, not per char: consecutive ops of one author, of the same kind, with consecutive numbers and within 1.5 s of each other. Each row has the time this node wrote it to its log (`—` for lines older than this version), the author, `inserted` or `deleted`, the text (a delete shows the deleted chars) and the op numbers. It stays after a restart, because the time is in the log. The time is local to each node; it doesn't travel in the operations, so the contract doesn't change.
- To **empty the document**, select all the text (Ctrl+A) and delete it: the page sends one edit that deletes every char, and every node ends up empty. The chars stay as tombstones (Raw tab) and in History. A "new document" that forgets the history is not possible without a central server: a node that kept its log would send the old text again.

Leaving and joining are not in Diego's page, which has no buttons for them: run `CpdDoc.salir()` and `CpdDoc.unirse()` in the node's terminal. The page shows the state: `left: not syncing with peers (Crdt.join() to resume)` in the header (the text is Diego's; here the command is `CpdDoc.unirse()`), and `left (not syncing)` in the Nodes tab. The smallest change that would put them in the page is two buttons that `POST /leave` and `POST /join`, with those two routes in `CpdDoc.Web`. It is not done: it changes his page.

### Test guide, from the browsers

Each step says what to look at. Compare at the end in the **Nodes** tab of any page: every row `in sync`, `same ✓`, the same clock.

1. **Concurrent edits.** With the three tabs showing `hola` (typed in a), type at the same time at the start of a, the middle of b and the end of c. In a few seconds the three show the same text, and each word in one piece.
2. **Same place at once.** All three type a different word at the same position, each one only inside their own word. The words should stay whole: that pattern is the one CRDT.md §6 proves. Other patterns may interleave.
3. **Deletes.** Select and delete a range in b while c types inside it. They converge, and what c's page had already sent survives: a delete only marks the chars it saw. Diego's page warns that keystrokes typed over the very chars a remote edit changes at the same moment can be lost in the browser before they are sent (his README, "Limitations").
4. **Leaving and coming back.** In c's terminal `CpdDoc.salir()`. The header of c says `left: …`, and c's row in the Nodes tab of a says `left (not syncing)`. Type in a, b and c: c doesn't see a's and b's, and they don't see c's. `CpdDoc.unirse()` in c: within a second the three show the same text, and the State tab of c shows the clock with every author.
5. **A node goes down and comes back.** Stop b (`System.halt()` in its terminal, or Ctrl‑C twice). Type in a and c; b's tab says it is offline and keeps unsent edits. Start b again with the same command. It loads its log, gets what it missed, and its row is `in sync` again.
6. **The end.** In each tab, Nodes: all rows `in sync` and `same ✓`; State: same `Vector clock`, `Waiting for dependencies (0)`. The Raw tab shows the same entries and tombstones on all three.

### Retries and two windows

The page sends, with each edit, this node's own `seq` that the text it edited had (`/state` gives it). The replica checks it inside the same call that applies the edit:

- equal: the edit is applied;
- different, and our ops after that `seq` are exactly this edit: it is a retry of an edit already applied (the reply was lost), answered `200` and not applied again. It is read from the log, so it also holds after a restart;
- different otherwise: another window of the same node edited first. `409` with the current text and `seq`; the page keeps what the user typed and sends it on top of the new text.

Edits of other nodes don't move this node's `seq`, so they never make an edit stale. After a network error the page sends exactly the same POST again, instead of computing a new edit. Two windows that send exactly the same edit from the same `seq` count as one. A `422` (disk failing, node blocked) shows the error and the page takes the server's text, as Diego's page does: what was typed for that edit is lost.

## Simulation: six copies of this implementation

`scripts/simulacion.sh` (from this folder) starts six OS processes of this code, `sim1@127.0.0.1` … `sim6@127.0.0.1`, each with its own data folder and log, and Diego's web on ports 4301 … 4306 (they must be free). A random private cookie keeps them apart from any class node. A hidden node drives them (`scripts/simulacion.exs`): two windows per node talk to the web exactly as the page does (`GET /state`, `POST /edit` with `seq`, the same edit again on `409`), and some POSTs are sent twice as if the reply had been lost.

```sh
scripts/simulacion.sh          # about 2 minutes; exit 0 if everything holds
KEEP=1 scripts/simulacion.sh   # also keeps the work folder: logs and each node's output
```

Phases: concurrent edits (inserts, deletes, replacements) from 12 windows; a node leaves and comes back; two leave at once; one stops cleanly and another is killed with `kill -9` while the others edit, and both start again from their logs; the disk of one fails (log read-only, its file closed) while the others edit, and comes back; one lost reply per node and one across a crash. At the end, and again after stopping and starting the six, it checks the same text, clock and set of operation ids `{from, seq}` on all six (and ids `1..clock` with no gaps), each lost-reply marker exactly once, nothing waiting, nobody blocked or offline, and the state equal before and after the restart.

It emulates the page's HTTP, not a browser. The page's own JavaScript is tested by the next script.

## The page's JavaScript, against real nodes

`scripts/navegador/correr.sh` starts three nodes of this code (web on 4401 … 4403) and runs Diego's page, as each node serves it, in jsdom: its `<script>` runs unchanged, with the real `fetch`, only wrapped to lose a reply on purpose or to make a window stale. It checks the History tab and emptying the document too, and: a lost reply after the server applied «A» (the page sends the same POST again and there is one «A»), a lost reply while the user keeps typing, two windows of the same node (the stale one gets 409 and nothing is lost or doubled), two nodes typing at once (no 409 from remote authors, nothing lost), the State, Nodes and Raw tabs, and leaving and joining shown in the header. It fails on any JavaScript error.

```sh
(cd scripts/navegador && npm install)   # once: jsdom (Node 18 or later)
scripts/navegador/correr.sh             # about 1 minute; exit 0 if everything holds
```

jsdom runs the code but draws nothing: layout and look are not checked.

## One image for every Pi

Every Pi runs the same code, and they can all run **the same firmware image**. Once it boots there is nothing to set up: the Pi joins the router's Wi‑Fi, finds the others by broadcast and serves the page.

The firmware is how the code gets onto the Pi: with Nerves it is the whole SD card (a small Linux, Erlang and this app), so it is built and burned once, and again only when the code changes. The Wi‑Fi name and password go inside the image, because the Pi has no screen or keyboard to type them.

1. A router as PROTOCOL.md asks (WPA2, no client isolation, multicast allowed). The Pis connect **by Wi‑Fi**: a Pi plugged in only by cable gets an address but doesn't start its node (`CpdDoc.Red` names it after the Wi‑Fi address).
2. One person builds the image, once, with the router's credentials:

   ```sh
   export MIX_TARGET=rpi4 HOTSPOT_SSID="<router>" HOTSPOT_PSK="<password>"
   mix deps.get
   mix firmware
   ```

3. The same image goes on every SD card: `mix burn` once per card, or `fwup _build/rpi4_dev/nerves/images/cpd_doc.fw` on any computer with `fwup`.
4. Each Pi still gets its own identity: its hostname comes from the board's serial number, and on first boot it draws a random epoch that it keeps on its own card. So it is `<hostname>-<epoch>@<ip>`, different on every Pi. Don't copy one Pi's card onto another, or two would share it.
5. In a browser, `http://<ip of the Pi>:4000`, tab **Nodes**: every Pi `in sync` and `same ✓`.

SSH is only needed to get into a Pi (to run `CpdDoc.salir()` in the demo, or look at its console); the page doesn't need it. It accepts only the public keys that were in `~/.ssh` of whoever built the image. If several people need it, put their public keys in that `~/.ssh` before `mix firmware`.

## Raspberry Pi 4

```sh
export MIX_TARGET=rpi4 HOTSPOT_SSID="..." HOTSPOT_PSK="..."
mix deps.get
mix firmware
mix burn
```

`HOTSPOT_SSID` and `HOTSPOT_PSK` are the name and password of the router's Wi‑Fi; the same image works on every Pi (see "One image for every Pi"). The Pi joins it and starts as `<hostname>-<epoch>@<ip>`. It announces itself by multicast every 2 s (the /24 sweep is off unless `CpdDoc.barrido(:encender)`). The log and the epoch live in `/data/cpd_doc`. `ssh nerves-XXXX.local` (its own hostname) opens IEx. SSH only accepts the public keys in `~/.ssh` of whoever built the firmware.
