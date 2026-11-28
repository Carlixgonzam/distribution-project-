defmodule CpdDoc.Nodos do
  def iniciar(nombre, dir) do
    iniciar(nombre, dir, [])
  end

  def iniciar(nombre, dir, config) do
    rutas = Enum.flat_map(:code.get_path(), fn ruta -> [~c"-pa", ruta] end)
    args = rutas ++ [~c"-connect_all", ~c"false", ~c"-setcookie", ~c"cpd2026"]

    {:ok, pid, nodo} =
      :peer.start(%{
        name: nombre,
        host: ~c"127.0.0.1",
        longnames: true,
        args: args,
        connection: :standard_io
      })

    :ok = llamar(pid, __MODULE__, :arrancar, [Path.join(dir, "#{nombre}.log"), config])
    {pid, nodo}
  end

  def iniciar_sin_nombre(etiqueta, dir) do
    rutas = Enum.flat_map(:code.get_path(), fn ruta -> [~c"-pa", ruta] end)
    args = rutas ++ [~c"-connect_all", ~c"false"]
    {:ok, pid, _sin_nombre} = :peer.start(%{args: args, connection: :standard_io})
    :ok = llamar(pid, __MODULE__, :arrancar, [Path.join(dir, "#{etiqueta}.log"), []])
    pid
  end

  def distribuir(nombre) do
    System.cmd("epmd", ["-daemon"])
    {:ok, _} = Node.start(nombre, name_domain: :longnames)
    Node.set_cookie(:cpd2026)
    :ok
  end

  def editar_al_azar(n) do
    for _ <- 1..n do
      Process.sleep(:rand.uniform(15))
      largo = String.length(CpdDoc.texto())

      if largo > 0 and :rand.uniform(3) == 1 do
        CpdDoc.borrar(:rand.uniform(largo) - 1, 1)
      else
        CpdDoc.insertar(:rand.uniform(largo + 1) - 1, Enum.random(["a", "bc", "ñ", "👍🏽"]))
      end
    end

    :ok
  end

  def arrancar(archivo, config) do
    Application.load(:cpd_doc)
    Application.put_env(:cpd_doc, :historial, archivo)
    Application.put_env(:cpd_doc, :replica, config)
    hijos = [CpdDoc.Replica]
    {:ok, sup} = Supervisor.start_link(hijos, strategy: :one_for_one, name: CpdDoc.Supervisor)
    Process.unlink(sup)
    :ok
  end

  def reiniciar_replica(accion) do
    :ok = Supervisor.terminate_child(CpdDoc.Supervisor, CpdDoc.Replica)
    tocar(accion, archivo())
    {:ok, _} = Supervisor.restart_child(CpdDoc.Supervisor, CpdDoc.Replica)
    :ok
  end

  defp tocar(:nada, _log) do
    :ok
  end

  defp tocar(:borrar_log, log) do
    File.rm!(log)
  end

  defp tocar(:vaciar_log, log) do
    File.write!(log, "")
  end

  defp tocar({:dejar_lineas, n}, log) do
    lineas = Enum.take(String.split(File.read!(log), "\n", trim: true), n)
    File.write!(log, Enum.map(lineas, fn l -> l <> "\n" end))
  end

  defp tocar(:borrar_log_y_testigo, log) do
    File.rm!(log)
    File.rm!(CpdDoc.Testigo.ruta(log))
  end

  defp tocar(:borrar_testigo, log) do
    File.rm!(CpdDoc.Testigo.ruta(log))
  end

  defp tocar(:danar_testigo, log) do
    File.write!(CpdDoc.Testigo.ruta(log), "basura")
  end

  def romper_disco() do
    File.chmod!(archivo(), 0o444)
    :sys.replace_state(Crdt.Replica, fn e -> :file.close(e.fd) && e end)
    :ok
  end

  def arreglar_disco() do
    File.chmod!(archivo(), 0o644)
  end

  # A local insert that reached the log just before the disk failed: it is on
  # disk with the next seq, but the replica never applied or sent it.
  def linea_escrita_antes_del_fallo(caracter) do
    e = :sys.get_state(Crdt.Replica)
    seq = Map.get(e.vc, e.yo, 0) + 1

    {:ok, [{posid, ^caracter}]} =
      CpdDoc.Treedoc.preparar_insercion(e.doc, 0, [caracter], seq - 1, e.yo)

    op = %{op: :ins, from: e.yo, vc: Map.put(e.vc, e.yo, seq), pos: posid, ch: caracter}

    linea =
      Base.encode64(
        <<:erlang.crc32(:erlang.term_to_binary(op))::32, :erlang.term_to_binary(op)::binary>>
      )

    :sys.suspend(Crdt.Replica)
    File.chmod!(archivo(), 0o644)
    File.write!(archivo(), linea <> "\n", [:append])
    File.chmod!(archivo(), 0o444)
    :sys.resume(Crdt.Replica)
    seq
  end

  # As if what was dropped offline had been lost in the network: back online
  # without the history exchange of unirse.
  def volver_sin_avisar() do
    File.rm(archivo() <> ".fuera")
    :sys.replace_state(Crdt.Replica, fn e -> %{e | fuera: false} end)
    :ok
  end

  def poner_en_espera(op) do
    :sys.replace_state(Crdt.Replica, fn e -> %{e | espera: [op]} end)
    :ok
  end

  # Bytes and packets this node has sent over all its distribution links,
  # ticks and Erlang framing included.
  def trafico_red() do
    Enum.reduce(:erlang.system_info(:dist_ctrl), {0, 0}, fn
      {_nodo, puerto}, {bytes, paquetes} when is_port(puerto) ->
        {:ok, [send_oct: b, send_cnt: p]} = :inet.getstat(puerto, [:send_oct, :send_cnt])
        {bytes + b, paquetes + p}

      _, acumulado ->
        acumulado
    end)
  end

  def archivo() do
    Application.get_env(:cpd_doc, :historial)
  end

  def llamar(pid, m, f) do
    llamar(pid, m, f, [])
  end

  def llamar(pid, m, f, a) do
    :peer.call(pid, m, f, a, 30_000)
  end

  def eventualmente(f) do
    eventualmente(f, 100)
  end

  def eventualmente(f, 0) do
    f.()
  end

  def eventualmente(f, intentos) do
    if f.() do
      true
    else
      Process.sleep(100)
      eventualmente(f, intentos - 1)
    end
  end
end
