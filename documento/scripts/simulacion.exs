# Driver of scripts/simulacion.sh. Runs on a hidden node: it isn't in the
# nodes' Node.list(), so it receives no broadcast and changes no clock.
#
# Six processes of this implementation, sim1..sim6@127.0.0.1, web on
# 4301..4306, data in <work>/simN. Two "windows" per node speak to the web
# exactly as Diego's page does (GET /state, POST /edit with {del, after,
# ins, seq}; on 409 the same edit again on the fresh state). Phases:
#
#   1 concurrent edits (inserts, deletes, replacements) from 12 windows, some
#     POSTs sent twice as if the reply had been lost
#   2 sim3 leaves (salir) while everyone edits, then comes back (unirse)
#   3 sim4 and sim5 leave at once, edit, come back one after the other
#   4 sim2 stops cleanly and sim6 is killed with kill -9 while everyone
#     edits; both start again from their logs
#   5 the disk of sim1 fails (log read-only and its fd closed) while the
#     others edit, then comes back
#   6 a reply lost across a crash: sim2 applies a marker, is killed, starts
#     again, and the browser sends the same POST again
#
# Then: the six must have the same text, clock and set of op ids {from, seq},
# each marker exactly once, nothing waiting, nobody blocked. Then the six are
# stopped and started again, and the same must hold, equal to before.

[root, work, _cookie] = System.argv()
{:ok, _} = Application.ensure_all_started(:inets)
:rand.seed(:exsss, {System.os_time(), 2026, 4218})

defmodule Sim do
  @n 6
  @puerto0 4300

  def nodos(), do: for(i <- 1..@n, do: nodo(i))
  def nodo(i), do: :"sim#{i}@127.0.0.1"
  def puerto(i), do: @puerto0 + i

  # ---- processes -------------------------------------------------------

  def arrancar(root, work, i) do
    datos = Path.join(work, "sim#{i}")
    File.mkdir_p!(datos)
    salida = Path.join(work, "sim#{i}.out")

    cmd =
      "cd #{root} && (env MIX_TARGET=host CPD_DOC_WEB=#{puerto(i)} CPD_DOC_DATOS=#{datos} " <>
        "elixir --name #{nodo(i)} --cookie #{Node.get_cookie()} " <>
        "--erl '-kernel inet_dist_listen_min 4218 inet_dist_listen_max 4228 prevent_overlapping_partitions false' " <>
        "-S mix run --no-compile --no-halt >> #{salida} 2>&1 & echo $!)"

    {_pid, 0} = System.cmd("sh", ["-c", cmd])
    :ok
  end

  def esperar_arriba(i) do
    hasta(60_000, fn ->
      Node.connect(nodo(i)) and is_pid(rpc(i, Process, :whereis, [Crdt.Replica])) and
        match?({:ok, _}, get(i, "/state"))
    end) || raise "sim#{i} no arrancó"
  end

  def detener(i) do
    rpc(i, :init, :stop, [])
    hasta(30_000, fn -> :net_adm.ping(nodo(i)) == :pang end)
  end

  def matar(i) do
    System.cmd("kill", ["-9", to_string(rpc(i, :os, :getpid, []))])
    hasta(30_000, fn -> :net_adm.ping(nodo(i)) == :pang end)
  end

  def malla() do
    for i <- 1..@n, j <- 1..@n, i < j, do: rpc(i, CpdDoc, :conectar, [nodo(j)])
    :ok
  end

  def rpc(i, m, f, a) do
    :erpc.call(nodo(i), m, f, a, 30_000)
  catch
    _, e -> {:error, e}
  end

  # ---- HTTP, as Diego's page ------------------------------------------

  def get(i, ruta) do
    case :httpc.request(
           :get,
           {~c"http://127.0.0.1:#{puerto(i)}#{ruta}", []},
           [timeout: 10_000],
           []
         ) do
      {:ok, {{_, 200, _}, _, cuerpo}} -> {:ok, Jason.decode!(cuerpo)}
      otro -> {:error, otro}
    end
  end

  def post(i, cuerpo) do
    pedido =
      {~c"http://127.0.0.1:#{puerto(i)}/edit", [], ~c"application/json", Jason.encode!(cuerpo)}

    case :httpc.request(:post, pedido, [timeout: 10_000], []) do
      {:ok, {{_, codigo, _}, _, respuesta}} -> {codigo, Jason.decode!(respuesta)}
      otro -> {:error, otro}
    end
  end

  # One edit from a window: built on the state the window last read, as
  # editFor/2 of the page does. `perder` sends it twice, ignoring the first
  # reply (the reply that was lost).
  def editar(i, perder?) do
    with {:ok, st} <- get(i, "/state") do
      cuerpo = edicion(st)

      if perder? do
        case post(i, cuerpo) do
          {200, _} -> resultado(i, post(i, cuerpo), cuerpo, :reintento, 0)
          primera -> resultado(i, primera, cuerpo, :normal, 0)
        end
      else
        resultado(i, post(i, cuerpo), cuerpo, :normal, 0)
      end
    else
      _ -> :sin_respuesta
    end
  end

  # 409: another window of this node edited first. The page keeps what the
  # user typed and sends it again on the fresh state: same chars, same
  # anchor, same ids to delete, the new seq.
  defp resultado(_i, {200, _}, _cuerpo, :reintento, _), do: :reintento_ok
  defp resultado(_i, {200, _}, _cuerpo, :normal, 0), do: :ok
  defp resultado(_i, {200, _}, _cuerpo, :normal, _), do: :ok_tras_409
  defp resultado(_i, {409, _}, _cuerpo, :reintento, _), do: :reintento_409
  defp resultado(_i, {409, _}, _cuerpo, :normal, 5), do: :abandonada_409

  defp resultado(i, {409, st}, cuerpo, :normal, n),
    do: resultado(i, post(i, %{cuerpo | seq: st["seq"]}), cuerpo, :normal, n + 1)

  defp resultado(_i, {422, _}, _cuerpo, _, _), do: :rechazada
  defp resultado(_i, _otro, _cuerpo, _, _), do: :sin_respuesta

  defp edicion(st) do
    atomos = st["chars"]
    n = length(atomos)
    r = :rand.uniform()

    cond do
      n > 0 and r < 0.3 ->
        i = :rand.uniform(n) - 1
        borrar = Enum.slice(atomos, i, :rand.uniform(3))
        %{del: Enum.map(borrar, & &1["id"]), after: ancla(atomos, i), ins: "", seq: st["seq"]}

      n > 0 and r < 0.45 ->
        i = :rand.uniform(n) - 1
        borrar = Enum.slice(atomos, i, :rand.uniform(2))

        %{
          del: Enum.map(borrar, & &1["id"]),
          after: ancla(atomos, i),
          ins: texto(),
          seq: st["seq"]
        }

      true ->
        i = :rand.uniform(n + 1) - 1
        %{del: [], after: ancla(atomos, i), ins: texto(), seq: st["seq"]}
    end
  end

  defp ancla(_atomos, 0), do: []
  defp ancla(atomos, i), do: Enum.at(atomos, i - 1)["id"]
  defp texto(), do: Enum.random(["a", "bc", "ñ", "xyz", " ", "\n", "👍🏽", "é"])

  # Two windows per node, `k` edits each, all at once. A tenth of the POSTs
  # lose their reply.
  def ventanas(nodos, k) do
    tareas =
      for i <- nodos, _ventana <- 1..2 do
        Task.async(fn ->
          for _ <- 1..k do
            Process.sleep(:rand.uniform(40))
            editar(i, :rand.uniform(10) == 1)
          end
        end)
      end

    Enum.flat_map(tareas, fn t -> Task.await(t, 300_000) end)
  end

  # ---- checks ------------------------------------------------------------

  def foto(i) do
    e = rpc(i, CpdDoc, :estado, [])
    ids = MapSet.new(for op <- rpc(i, CpdDoc, :historial, []), do: {op.from, op.vc[op.from]})

    %{
      texto: rpc(i, CpdDoc, :texto, []),
      reloj: e.reloj,
      ids: ids,
      espera: e.en_espera,
      bloqueado: e.bloqueado,
      fuera: e.fuera,
      disco: e.disco
    }
  end

  def convergidos(nodos) do
    hasta(180_000, fn ->
      fotos = Enum.map(nodos, &foto/1)

      Enum.all?(fotos, fn f -> f.espera == [] end) and
        length(Enum.uniq_by(fotos, fn f -> {f.texto, f.reloj, f.ids} end)) == 1
    end)
  end

  def hasta(ms, f) do
    limite = System.monotonic_time(:millisecond) + ms

    Stream.repeatedly(fn ->
      ok = f.()
      unless ok, do: Process.sleep(250)
      ok
    end)
    |> Enum.find(fn ok -> ok or System.monotonic_time(:millisecond) > limite end)
  end
end

todos = Enum.to_list(1..6)
paso = fn nombre -> IO.puts("== #{nombre}") end

cuenta = fn resultados ->
  Enum.frequencies(resultados) |> Enum.sort() |> Enum.map_join(", ", fn {k, v} -> "#{k} #{v}" end)
end

paso.("arrancando 6 nodos")
for i <- todos, do: Sim.arrancar(root, work, i)
for i <- todos, do: Sim.esperar_arriba(i)
Sim.malla()
IO.puts("   #{Enum.join(Sim.nodos(), ", ")}; web en http://localhost:4301 … 4306")

paso.("1 ediciones concurrentes, 12 ventanas")
r1 = Sim.ventanas(todos, 25)
IO.puts("   " <> cuenta.(r1))

paso.("2 sim3 sale mientras todos editan, y vuelve")
:ok = Sim.rpc(3, CpdDoc, :salir, [])
r2 = Sim.ventanas(todos, 10)
:ok = Sim.rpc(3, CpdDoc, :unirse, [])
IO.puts("   " <> cuenta.(r2))

paso.("3 sim4 y sim5 salen a la vez, editan y vuelven uno tras otro")
:ok = Sim.rpc(4, CpdDoc, :salir, [])
:ok = Sim.rpc(5, CpdDoc, :salir, [])
r3 = Sim.ventanas(todos, 10)
:ok = Sim.rpc(4, CpdDoc, :unirse, [])
Process.sleep(1_000)
:ok = Sim.rpc(5, CpdDoc, :unirse, [])
IO.puts("   " <> cuenta.(r3))

paso.(
  "4 sim2 se detiene y sim6 muere con kill -9 mientras los demás editan; vuelven desde su log"
)

editando = Task.async(fn -> Sim.ventanas([1, 3, 4, 5], 15) end)
Process.sleep(500)
Sim.detener(2)
Sim.matar(6)
Process.sleep(1_000)
Sim.arrancar(root, work, 2)
Sim.arrancar(root, work, 6)
r4 = Task.await(editando, 300_000)
Sim.esperar_arriba(2)
Sim.esperar_arriba(6)
Sim.malla()
IO.puts("   " <> cuenta.(r4))

paso.("5 falla el disco de sim1 mientras los demás editan, y vuelve")
log1 = Path.join([work, "sim1", "sim1.log"])
File.chmod!(log1, 0o444)
# Evaluated on sim1, so the fun exists there (a fun of this script lives in
# a module only this node has).
{_, _} =
  Sim.rpc(1, Code, :eval_string, [
    "Process.whereis(Crdt.Replica) |> :sys.replace_state(fn e -> :file.close(e.fd) && e end)"
  ])

r5 = Sim.ventanas(todos, 8)
disco_fallando = match?({:fallando, _, _, _}, Sim.rpc(1, CpdDoc, :estado, []).disco)
File.chmod!(log1, 0o644)
disco_vuelve = Sim.hasta(120_000, fn -> Sim.rpc(1, CpdDoc, :estado, []).disco == :ok end)

IO.puts(
  "   " <>
    cuenta.(r5) <>
    "; disco de sim1 fallando: #{disco_fallando}, recuperado: #{disco_vuelve == true}"
)

paso.(
  "6 respuestas perdidas sin más ediciones después, para poder contarlas: una por nodo, y una a través de una caída de sim2"
)

marcas =
  for i <- todos do
    marca = "«M#{i}»"
    {:ok, st} = Sim.get(i, "/state")
    cuerpo = %{del: [], after: [], ins: marca, seq: st["seq"]}
    _perdida = Sim.post(i, cuerpo)
    {200, _} = Sim.post(i, cuerpo)
    marca
  end

IO.puts("   las 6 respuestas repetidas: 200")

paso.(
  "   respuesta perdida a través de una caída: sim2 aplica, muere, vuelve, y llega el mismo POST"
)

{:ok, st} = Sim.get(2, "/state")
marca_caida = "«caída»"
cuerpo = %{del: [], after: [], ins: marca_caida, seq: st["seq"]}
{200, _} = Sim.post(2, cuerpo)
Sim.matar(2)
Sim.arrancar(root, work, 2)
Sim.esperar_arriba(2)
Sim.malla()
{codigo_caida, _} = Sim.post(2, cuerpo)
IO.puts("   el reintento respondió #{codigo_caida}")
marcas = marcas ++ [marca_caida]

comprobar = fn etiqueta ->
  paso.("comprobación #{etiqueta}")
  ok = Sim.convergidos(todos) == true
  fotos = Enum.map(todos, &Sim.foto/1)
  [f | _] = fotos
  veces = for m <- marcas, do: {m, length(String.split(f.texto, m)) - 1}

  bloqueados =
    for {x, i} <- Enum.zip(fotos, todos), x.bloqueado or x.fuera or x.disco != :ok, do: i

  completos =
    Enum.all?(f.reloj, fn {k, n} -> Enum.all?(1..n, fn s -> MapSet.member?(f.ids, {k, s}) end) end)

  IO.puts("   mismo texto, reloj e ids en los 6: #{ok}")

  IO.puts(
    "   #{String.length(f.texto)} caracteres visibles, #{MapSet.size(f.ids)} operaciones, reloj #{inspect(f.reloj)}"
  )

  IO.puts("   ids = 1..reloj[autor] para cada autor, sin huecos: #{completos}")
  IO.puts("   cada marca exactamente una vez: #{inspect(veces)}")
  IO.puts("   bloqueados, fuera o con disco fallando: #{inspect(bloqueados)}")

  {ok and completos and Enum.all?(veces, fn {_, v} -> v == 1 end) and bloqueados == [], f}
end

{ok1, antes} = comprobar.("tras las fases")

paso.("reiniciando los 6 procesos")
for i <- todos, do: Sim.detener(i)
for i <- todos, do: Sim.arrancar(root, work, i)
for i <- todos, do: Sim.esperar_arriba(i)
Sim.malla()
{ok2, despues} = comprobar.("tras reiniciar")
igual = {antes.texto, antes.reloj, antes.ids} == {despues.texto, despues.reloj, despues.ids}
IO.puts("   igual que antes de reiniciar: #{igual}")

resultados = r1 ++ r2 ++ r3 ++ r4 ++ r5
reintento_409 = Enum.count(resultados, &(&1 == :reintento_409))

IO.puts(
  "== reintentos de una edición ya aplicada respondidos 409 (duplicarían texto en la página): #{reintento_409}"
)

exito =
  ok1 and ok2 and igual and disco_fallando and disco_vuelve == true and codigo_caida == 200 and
    reintento_409 == 0

for i <- todos, do: Sim.detener(i)
IO.puts(if exito, do: "== RESULTADO: OK", else: "== RESULTADO: FALLÓ")
System.halt(if exito, do: 0, else: 1)
