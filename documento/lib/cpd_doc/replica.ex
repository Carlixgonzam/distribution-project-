defmodule CpdDoc.Replica do
  use GenServer

  alias CpdDoc.Causal
  alias CpdDoc.Historial
  alias CpdDoc.Mensaje
  alias CpdDoc.Testigo
  alias CpdDoc.Treedoc

  @config %{
    max_espera: 50_000,
    disco_base_ms: 1_000,
    disco_max_ms: 60_000,
    pedir_tras_ms: 5_000,
    pedir_max_ms: 300_000,
    revisar_cada_ms: 1_000,
    ventana_historial_ms: 2_000,
    resumen_cada_ms: 30_000
  }

  def start_link(_) do
    GenServer.start_link(__MODULE__, :ok, name: Mensaje.nombre())
  end

  def init(:ok) do
    case archivo() do
      nil ->
        IO.puts("réplica no iniciada: arranca el nodo con --name <nombre>@<ip> --cookie cpd2026")
        :ignore

      archivo ->
        arrancar(archivo)
    end
  end

  def handle_call(peticion, {pid, _}, estado)
      when is_pid(pid) and node(pid) != node() and
             (peticion in [:salir, :unirse] or
                (is_tuple(peticion) and tuple_size(peticion) == 2 and elem(peticion, 0) == :local)) do
    {:reply, {:error, :solo_local}, estado}
  end

  def handle_call({:local, _}, _de, %{bloqueado: true} = estado) do
    {:reply, {:error, :reiniciar_con_otro_nombre}, estado}
  end

  def handle_call({:local, _}, _de, %{disco: %{}} = estado) do
    {:reply, {:error, :disco_recuperando}, estado}
  end

  # Web edit with the author's own seq it was computed on (Sebastián's check).
  # Remote authors don't move it, so they never make an edit stale. A retry
  # of an edit already applied (lost HTTP reply) is recognised from our own
  # ops after that seq, which are in the log, so it holds across restarts.
  def handle_call({:local, {:editar_web, base, edicion}}, de, estado) when is_integer(base) do
    yo = nombre_actual() || estado.yo
    actual = Map.get(estado.vc, yo, 0)

    cond do
      base == actual -> handle_call({:local, {:editar, edicion}}, de, estado)
      repetida?(estado, yo, base, edicion) -> {:reply, :ok, estado}
      true -> {:reply, {:error, :obsoleta}, estado}
    end
  end

  def handle_call({:local, {:insertar, i, texto}}, _de, estado) when is_binary(texto) do
    if String.valid?(texto) do
      insertar(i, String.graphemes(texto), estado)
    else
      {:reply, {:error, :texto_invalido}, estado}
    end
  end

  def handle_call({:local, {:borrar, i, n}}, _de, estado) do
    case Treedoc.preparar_borrado(estado.doc, i, n) do
      {:ok, posids} -> borrar(posids, estado)
      {:error, razon} -> {:reply, {:error, razon}, estado}
    end
  end

  def handle_call({:local, {:editar, %{del: ids, ancla: ancla, ins: texto}}}, _de, estado)
      when is_list(ids) and is_list(ancla) and is_binary(texto) do
    with true <- String.valid?(texto),
         {:ok, posids} <- Treedoc.preparar_borrado_ids(estado.doc, ids) do
      editar(posids, ancla, String.graphemes(texto), estado)
    else
      false -> {:reply, {:error, :texto_invalido}, estado}
      {:error, razon} -> {:reply, {:error, razon}, estado}
    end
  end

  def handle_call({:local, _}, _de, estado) do
    {:reply, {:error, :argumentos_invalidos}, estado}
  end

  def handle_call(:salir, _de, estado) do
    case File.write(marca_fuera(estado.archivo), "", [:sync]) do
      :ok -> {:reply, :ok, %{estado | fuera: true}}
      {:error, razon} -> {:reply, {:error, {:disco, razon}}, estado}
    end
  end

  def handle_call(:unirse, _de, %{fuera: false} = estado) do
    {:reply, :ok, estado}
  end

  def handle_call(:unirse, _de, estado) do
    case File.rm(marca_fuera(estado.archivo)) do
      resultado when resultado in [:ok, {:error, :enoent}] ->
        estado = %{estado | fuera: false}
        enviar_historial(estado)
        difundir(estado, {:hello, node()})
        {:reply, :ok, estado}

      {:error, razon} ->
        {:reply, {:error, {:disco, razon}}, estado}
    end
  end

  def handle_call(:texto, _de, estado) do
    {:reply, Treedoc.texto(estado.doc), estado}
  end

  def handle_call(:historial, _de, estado) do
    {:reply, Enum.reverse(estado.historial), estado}
  end

  # Every applied op, in applied order, with the time (ms since 1970) this
  # node wrote it to its log, or nil if the log line is older than that.
  def handle_call(:registro, _de, estado) do
    registro =
      for op <- Enum.reverse(estado.historial) do
        {op, Map.get(estado.horas, id(op))}
      end

    {:reply, registro, estado}
  end

  def handle_call(:documento, _de, estado) do
    {:reply, estado.doc, estado}
  end

  def handle_call(:estado, _de, estado) do
    resumen = %{
      nodo: node(),
      autor: estado.yo,
      vecinos: Node.list(),
      reloj: estado.vc,
      en_espera: en_espera(estado),
      historial: estado.n_historial,
      caracteres: map_size(estado.doc.atomos),
      borrados: MapSet.size(estado.doc.borrados),
      recibidas: estado.recibidas,
      duplicadas: estado.duplicadas,
      ignoradas: estado.ignoradas,
      rechazadas: estado.rechazadas,
      pedidos: estado.pedidos,
      enviados: Process.get(:enviados, {0, 0}),
      atrasado: atrasado?(estado),
      bloqueado: estado.bloqueado,
      retirados: MapSet.to_list(estado.retirados),
      fuera: estado.fuera,
      descartadas: estado.descartadas,
      disco: disco(estado.disco),
      archivo: estado.archivo
    }

    {:reply, resumen, estado}
  end

  def handle_call(_otra, _de, estado) do
    {:reply, {:error, :desconocida}, estado}
  end

  def handle_cast({:remote, _crudo}, %{fuera: true} = estado) do
    {:noreply, %{estado | descartadas: estado.descartadas + 1}}
  end

  def handle_cast({:remote, crudo}, estado) do
    case Mensaje.leer(crudo) do
      {:ok, op} -> remota(op, vigilar_identidad(op, estado))
      :error -> {:noreply, %{estado | ignoradas: estado.ignoradas + 1}}
    end
  end

  def handle_cast({:hello, nodo}, estado) when is_atom(nodo) do
    {:noreply, pedir_envio(estado)}
  end

  def handle_cast({:reloj, _, _} = resumen, estado) do
    case Mensaje.leer_reloj(resumen) do
      {:ok, _nodo, vc} -> {:noreply, conocer(estado, vc)}
      :error -> {:noreply, %{estado | ignoradas: estado.ignoradas + 1}}
    end
  end

  def handle_cast(_otro, estado) do
    {:noreply, %{estado | ignoradas: estado.ignoradas + 1}}
  end

  def handle_info({:nodeup, _nodo}, estado) do
    {:noreply, recordar_nombre(pedir_envio(estado))}
  end

  def handle_info(:enviar_historiales, estado) do
    enviar_historial(estado)
    {:noreply, %{estado | ultimo_envio: ahora(), envio_programado: false}}
  end

  def handle_info(:resumen, estado) do
    programar_resumen(estado.config)
    difundir(estado, {:reloj, node(), estado.vc})
    {:noreply, estado}
  end

  def handle_info(:revisar, estado) do
    Process.send_after(self(), :revisar, estado.config.revisar_cada_ms)
    {:noreply, revisar_espera(estado)}
  end

  def handle_info(:reintentar_disco, %{disco: %{}} = estado) do
    recuperar_disco(estado)
  end

  def handle_info(_otro, estado) do
    {:noreply, estado}
  end

  defp arrancar(archivo) do
    with {:ok, fd} <- Historial.abrir(archivo),
         {:ok, registro, fd, bloqueado} <- cargar(archivo, fd) do
      :net_kernel.monitor_nodes(true)
      ops = sin_repetidas(Enum.map(registro, fn {op, _hora} -> op end))
      {testigo, retirados} = identidad(archivo, ops, reloj(ops))
      config = Map.merge(@config, Map.new(Application.get_env(:cpd_doc, :replica, [])))

      estado = %{
        doc: reconstruir(ops),
        vc: reloj(ops),
        espera: [],
        historial: Enum.reverse(ops),
        n_historial: length(ops),
        horas: Map.new(registro, fn {op, hora} -> {id(op), hora} end),
        fd: fd,
        archivo: archivo,
        yo: nombre_actual(),
        bloqueado: bloqueado or retirado_ahora?(retirados),
        testigo: testigo,
        retirados: retirados,
        fuera: File.exists?(marca_fuera(archivo)),
        disco: :ok,
        config: config,
        falta: nil,
        pedido_para: %{},
        ultimo_pedido: nil,
        pedir_cada: config.pedir_tras_ms,
        conocido: %{},
        ultimo_envio: nil,
        envio_programado: false,
        recibidas: 0,
        descartadas: 0,
        duplicadas: 0,
        ignoradas: 0,
        rechazadas: 0,
        pedidos: 0
      }

      Process.send_after(self(), :revisar, config.revisar_cada_ms)
      programar_resumen(config)

      if Node.list() != [] do
        enviar_historial(estado)
        difundir(estado, {:hello, node()})
      end

      {:ok, estado}
    else
      {:error, razon} ->
        IO.puts("réplica no iniciada: no se pudo abrir #{archivo} (#{inspect(razon)})")
        :ignore
    end
  end

  defp cargar(archivo, fd) do
    case Historial.cargar_registro(archivo) do
      {:ok, registro} -> {:ok, registro, fd, false}
      {:corrupto, prefijo, linea} -> recuperar(archivo, fd, prefijo, linea)
      {:error, razon} -> {:error, razon}
    end
  end

  defp recuperar(archivo, fd, prefijo, linea) do
    :file.close(fd)

    case Historial.apartar(archivo, prefijo) do
      {:ok, fd} ->
        olvidar_epoca()
        bloqueado = Node.alive?()
        avisar_corrupto(linea, length(prefijo), bloqueado)
        {:ok, prefijo, fd, bloqueado}

      {:error, razon} ->
        {:error, razon}
    end
  end

  defp identidad(archivo, ops, maximos) do
    ruta = Testigo.ruta(archivo)

    case Testigo.leer(ruta) do
      {:ok, testigo} ->
        retirados = Testigo.retirados(testigo, maximos)
        avisar_retirados(retirados)

        if epoca_retirada?(retirados) do
          olvidar_epoca()
        end

        {testigo, retirados}

      :ausente ->
        if ops == [] do
          olvidar_epoca()
        end

        guardar_testigo(ruta, maximos)
        {maximos, MapSet.new()}

      :corrupto ->
        IO.puts("testigo #{ruta} dañado: no se sabe qué números usó este nodo, cambia de nombre")
        Testigo.apartar(ruta)
        olvidar_epoca()
        retirados = MapSet.new(List.wrap(nombre_actual()))
        testigo = Enum.reduce(retirados, maximos, fn n, t -> Map.put(t, n, :retirado) end)
        guardar_testigo(ruta, testigo)
        {testigo, retirados}
    end
  end

  defp guardar_testigo(ruta, testigo) do
    case Testigo.escribir(ruta, testigo) do
      :ok -> :ok
      {:error, razon} -> IO.puts("no se pudo guardar #{ruta}: #{inspect(razon)}")
    end
  end

  defp avisar_retirados(retirados) do
    for nombre <- retirados do
      IO.puts("#{nombre} ya no puede editar: su log perdió operaciones que pudo haber enviado")
    end
  end

  defp retirado_ahora?(retirados) do
    Node.alive?() and MapSet.member?(retirados, node())
  end

  defp epoca_retirada?(retirados) do
    with ruta when ruta != nil <- Application.get_env(:cpd_doc, :epoca),
         {:ok, epoca} <- File.read(ruta) do
      Enum.any?(retirados, fn n -> String.contains?(Atom.to_string(n), "-#{epoca}@") end)
    else
      _ -> false
    end
  end

  defp olvidar_epoca() do
    case Application.get_env(:cpd_doc, :epoca) do
      nil -> :ok
      epoca -> File.rm(epoca)
    end
  end

  defp avisar_corrupto(linea, n, bloqueado) do
    IO.puts("historial dañado en la línea #{linea}: se conservan #{n} operaciones")

    if bloqueado do
      IO.puts("reinicia el nodo con otro nombre para volver a editar")
    end
  end

  defp sin_repetidas(ops) do
    sin_repetidas_desde(%{}, ops)
  end

  defp sin_repetidas_desde(vc0, ops) do
    {unicas, _vc} =
      Enum.reduce(ops, {[], vc0}, fn op, {unicas, vc} ->
        if Causal.clasificar(vc, op) == :duplicada do
          {unicas, vc}
        else
          {[op | unicas], Causal.entregar(vc, op)}
        end
      end)

    Enum.reverse(unicas)
  end

  defp reconstruir(ops) do
    Enum.reduce(ops, Treedoc.nuevo(), fn op, doc -> Treedoc.aplicar(doc, op) end)
  end

  defp reloj(ops) do
    Enum.reduce(ops, %{}, fn op, vc -> Causal.entregar(vc, op) end)
  end

  defp recordar_nombre(estado) do
    if Node.alive?() do
      %{estado | yo: node()}
    else
      estado
    end
  end

  defp nombre_actual() do
    if Node.alive?() do
      node()
    else
      nil
    end
  end

  defp en_espera(estado) do
    Enum.map(estado.espera, fn op ->
      {op.from, op.vc[op.from], Causal.faltan(estado.vc, op)}
    end)
  end

  defp disco(:ok) do
    :ok
  end

  defp disco(fallo) do
    {:fallando, fallo.intentos, fallo.proximo_ms, fallo.razon}
  end

  defp insertar(i, caracteres, estado) do
    case autor(estado, caracteres) do
      {:ok, yo, estado} -> insertar(i, caracteres, yo, estado)
      {:error, razon} -> {:reply, {:error, razon}, estado}
    end
  end

  defp insertar(i, caracteres, yo, estado) do
    seq0 = Map.get(estado.vc, yo, 0)

    case Treedoc.preparar_insercion(estado.doc, i, caracteres, seq0, yo) do
      {:ok, posids} -> locales(inserciones(posids, seq0 + 1, yo, estado.vc), estado)
      {:error, razon} -> {:reply, {:error, razon}, estado}
    end
  end

  defp borrar(posids, estado) do
    case autor(estado, posids) do
      {:ok, yo, estado} ->
        locales(borrados(posids, Map.get(estado.vc, yo, 0) + 1, yo, estado.vc), estado)

      {:error, razon} ->
        {:reply, {:error, razon}, estado}
    end
  end

  defp editar(posids, ancla, caracteres, estado) do
    case autor(estado, posids ++ caracteres) do
      {:ok, nil, estado} -> {:reply, :ok, estado}
      {:ok, yo, estado} -> editar(posids, ancla, caracteres, yo, estado)
      {:error, razon} -> {:reply, {:error, razon}, estado}
    end
  end

  defp editar(posids, ancla, caracteres, yo, estado) do
    seq0 = Map.get(estado.vc, yo, 0)
    dels = borrados(posids, seq0 + 1, yo, estado.vc)
    seq1 = seq0 + length(dels)

    case insertar_tras(estado.doc, ancla, caracteres, seq1, yo) do
      {:ok, nuevos} -> locales(dels ++ inserciones(nuevos, seq1 + 1, yo, estado.vc), estado)
      {:error, razon} -> {:reply, {:error, razon}, estado}
    end
  end

  defp repetida?(estado, yo, base, %{del: ids, ins: texto})
       when is_list(ids) and is_binary(texto) do
    propias =
      Enum.sort_by(
        for(op <- estado.historial, op.from == yo, op.vc[yo] > base, do: op),
        fn op -> op.vc[yo] end
      )

    {dels, resto} = Enum.split_while(propias, fn op -> op.op == :del end)
    caracteres = if String.valid?(texto), do: String.graphemes(texto), else: [nil]
    ins = Enum.take(resto, length(caracteres))

    (dels != [] or caracteres != []) and
      Enum.map(ins, fn op -> Map.get(op, :ch) end) == caracteres and
      Enum.all?(dels, fn op -> op.pos in ids end) and
      Enum.all?(ids, fn id -> MapSet.member?(estado.doc.borrados, id) end)
  end

  defp repetida?(_estado, _yo, _base, _edicion) do
    false
  end

  defp insertar_tras(_doc, _ancla, [], _seq, _yo) do
    {:ok, []}
  end

  defp insertar_tras(doc, ancla, caracteres, seq, yo) do
    Treedoc.preparar_insercion_tras(doc, ancla, caracteres, seq, yo)
  end

  defp inserciones([], _seq, _yo, _vc) do
    []
  end

  defp inserciones([{posid, caracter} | resto], seq, yo, vc) do
    op = %{op: :ins, from: yo, vc: Map.put(vc, yo, seq), pos: posid, ch: caracter}
    [op | inserciones(resto, seq + 1, yo, vc)]
  end

  defp borrados([], _seq, _yo, _vc) do
    []
  end

  defp borrados([posid | resto], seq, yo, vc) do
    op = %{op: :del, from: yo, vc: Map.put(vc, yo, seq), pos: posid}
    [op | borrados(resto, seq + 1, yo, vc)]
  end

  defp autor(estado, []) do
    {:ok, nil, estado}
  end

  defp autor(estado, _) do
    yo = nombre_actual() || estado.yo

    cond do
      yo == nil -> {:error, :sin_red}
      MapSet.member?(estado.retirados, yo) -> {:error, :reiniciar_con_otro_nombre}
      true -> {:ok, yo, %{estado | yo: yo}}
    end
  end

  defp locales([], estado) do
    {:reply, :ok, estado}
  end

  defp locales(ops, estado) do
    if Enum.all?(ops, fn op -> Mensaje.leer(op) != :error end) do
      guardar(ops, estado)
    else
      {:reply, {:error, :operacion_invalida}, estado}
    end
  end

  defp guardar(ops, estado) do
    ultima = List.last(ops)
    testigo = Map.put(estado.testigo, ultima.from, ultima.vc[ultima.from])

    with :ok <- Testigo.escribir(Testigo.ruta(estado.archivo), testigo),
         estado = %{estado | testigo: testigo},
         hora = System.os_time(:millisecond),
         :ok <- Historial.agregar(estado.fd, ops, hora) do
      estado = aplicar(ops, estado)

      for op <- ops do
        difundir(estado, {:remote, op})
      end

      {:reply, :ok, anotar(estado, ops, hora)}
    else
      {:error, razon} -> {:reply, {:error, {:disco, razon}}, fallo_disco(estado, razon)}
    end
  end

  defp aplicar(ops, estado) do
    Enum.reduce(ops, estado, fn op, e ->
      %{e | doc: Treedoc.aplicar(e.doc, op), vc: Causal.entregar(e.vc, op)}
    end)
  end

  defp vigilar_identidad(op, estado) do
    nombre = nombre_actual() || estado.yo

    if op.from == nombre and not MapSet.member?(estado.retirados, nombre) and
         op.vc[nombre] > Map.get(estado.vc, nombre, 0) do
      retirar(nombre, estado)
    else
      estado
    end
  end

  defp retirar(nombre, estado) do
    IO.puts("otro nodo tiene operaciones de #{nombre} que este log no tiene: se perdió el log")
    IO.puts("#{nombre} deja de editar; reinicia con otro nombre (en la Pi basta reiniciar)")
    testigo = Map.put(estado.testigo, nombre, :retirado)
    guardar_testigo(Testigo.ruta(estado.archivo), testigo)
    olvidar_epoca()
    %{estado | testigo: testigo, retirados: MapSet.put(estado.retirados, nombre), bloqueado: true}
  end

  defp remota(op, %{disco: %{}} = estado) do
    if Causal.clasificar(estado.vc, op) == :duplicada do
      {:noreply, %{estado | duplicadas: estado.duplicadas + 1}}
    else
      {:noreply, encolar(op, estado)}
    end
  end

  defp remota(op, estado) do
    case Causal.recibir(estado.vc, estado.espera, op) do
      {_vc, _espera, [], :duplicada} ->
        {:noreply, %{estado | duplicadas: estado.duplicadas + 1}}

      {_vc, _espera, [], :espera} ->
        {:noreply, encolar(op, estado)}

      {vc, espera, aplicadas, :aplicada} ->
        hora = System.os_time(:millisecond)

        case Historial.agregar(estado.fd, aplicadas, hora) do
          :ok ->
            {:noreply, aplicar_remotas(aplicadas, %{estado | vc: vc, espera: espera}, hora)}

          {:error, razon} ->
            {:noreply, fallo_disco(encolar(op, estado), razon)}
        end
    end
  end

  defp encolar(op, estado) do
    espera = Causal.encolar(estado.espera, op)

    cond do
      espera == estado.espera ->
        estado

      length(espera) > estado.config.max_espera ->
        estado = %{estado | rechazadas: estado.rechazadas + 1}
        pedir_historiales(estado, objetivo(estado))

      true ->
        %{estado | espera: espera}
    end
  end

  defp aplicar_remotas([], estado, _hora) do
    estado
  end

  defp aplicar_remotas(ops, estado, hora) do
    doc = Enum.reduce(ops, estado.doc, fn op, doc -> Treedoc.aplicar(doc, op) end)

    for op <- ops do
      difundir(estado, {:remote, op})
    end

    anotar(%{estado | doc: doc, recibidas: estado.recibidas + length(ops)}, ops, hora)
  end

  # `hora` is the time written with these ops in the log, so the History
  # tab shows the same before and after a restart.
  defp anotar(estado, ops, hora) do
    anotar_registro(estado, Enum.map(ops, fn op -> {op, hora} end))
  end

  defp anotar_registro(estado, registro) do
    ops = Enum.map(registro, fn {op, _hora} -> op end)

    %{
      estado
      | historial: Enum.reverse(ops, estado.historial),
        n_historial: estado.n_historial + length(ops),
        horas: Enum.reduce(registro, estado.horas, fn {op, h}, m -> Map.put_new(m, id(op), h) end)
    }
  end

  defp id(op) do
    {op.from, op.vc[op.from]}
  end

  defp fallo_disco(estado, razon) do
    intentos =
      case estado.disco do
        :ok -> 1
        fallo -> fallo.intentos + 1
      end

    ms =
      min(estado.config.disco_base_ms * Integer.pow(2, intentos - 1), estado.config.disco_max_ms)

    IO.puts("no se pudo escribir en #{estado.archivo} (#{inspect(razon)}): reintento en #{ms} ms")
    Process.send_after(self(), :reintentar_disco, ms)
    %{estado | disco: %{intentos: intentos, proximo_ms: ms, razon: razon}}
  end

  defp recuperar_disco(estado) do
    :file.close(estado.fd)

    case Historial.abrir(estado.archivo) do
      {:ok, fd} -> releer(%{estado | fd: fd})
      {:error, razon} -> {:noreply, fallo_disco(estado, razon)}
    end
  end

  defp releer(estado) do
    case Historial.cargar_registro(estado.archivo) do
      {:ok, registro} -> reanudar(incorporar(Enum.drop(registro, estado.n_historial), estado))
      {:corrupto, _prefijo, _linea} -> {:stop, :historial_danado, estado}
      {:error, razon} -> {:noreply, fallo_disco(estado, razon)}
    end
  end

  defp reanudar(estado) do
    {vc, espera, aplicadas} = Causal.vaciar(estado.vc, estado.espera)

    hora = System.os_time(:millisecond)

    with :ok <- Historial.agregar(estado.fd, aplicadas, hora),
         :ok <- corregir_testigo(estado) do
      IO.puts("disco recuperado: #{length(aplicadas)} operaciones en espera aplicadas")
      estado = %{estado | vc: vc, espera: espera, disco: :ok}
      {:noreply, aplicar_remotas(aplicadas, estado, hora)}
    else
      {:error, razon} -> {:noreply, fallo_disco(estado, razon)}
    end
  end

  # Lines that reached the log before the disk failed, with their times.
  defp incorporar(registro, estado) do
    horas = Map.new(registro, fn {op, hora} -> {id(op), hora} end)
    nuevas = sin_repetidas_desde(estado.vc, Enum.map(registro, fn {op, _hora} -> op end))
    estado = aplicar(nuevas, estado)

    for op <- nuevas do
      difundir(estado, {:remote, op})
    end

    anotar_registro(estado, Enum.map(nuevas, fn op -> {op, horas[id(op)]} end))
  end

  defp corregir_testigo(%{yo: nil}) do
    :ok
  end

  defp corregir_testigo(estado) do
    case Map.get(estado.testigo, estado.yo) do
      alto when is_integer(alto) ->
        Testigo.escribir(
          Testigo.ruta(estado.archivo),
          Map.put(estado.testigo, estado.yo, max(alto, Map.get(estado.vc, estado.yo, 0)))
        )

      _ ->
        :ok
    end
  end

  # What is missing, per author: the highest seq that the buffer waits for or
  # that a neighbour's clock (its `{:reloj, …}` summary) has applied, when it
  # is above ours. The neighbour's clock covers the case nothing else notices:
  # an op lost while connected, with no later op waiting on it.
  defp objetivo(estado) do
    metas =
      Enum.reduce(estado.espera, estado.conocido, fn op, metas ->
        Map.merge(metas, op.vc, fn _k, a, b -> max(a, b) end)
      end)

    for {k, n} <- metas, n > Map.get(estado.vc, k, 0), into: %{}, do: {k, n}
  end

  defp sin_cumplir(metas, vc) do
    for {k, n} <- metas, n > Map.get(vc, k, 0), into: %{}, do: {k, n}
  end

  # Ask for histories when something seen missing 5 s ago is still missing.
  # Deficits that close by themselves (an op that was on its way) ask nothing.
  defp revisar_espera(estado) do
    t = ahora()
    metas = objetivo(estado)

    case estado.falta do
      _ when metas == %{} ->
        %{estado | falta: nil}

      nil ->
        %{estado | falta: {metas, t}}

      {antes, desde} ->
        pendientes = sin_cumplir(antes, estado.vc)

        cond do
          pendientes == %{} -> %{estado | falta: {metas, t}}
          t - desde < estado.config.pedir_tras_ms or estado.disco != :ok -> estado
          true -> %{pedir_historiales(estado, pendientes) | falta: {metas, t}}
        end
    end
  end

  defp conocer(estado, vc) do
    %{estado | conocido: Map.merge(estado.conocido, vc, fn _k, a, b -> max(a, b) end)}
  end

  defp atrasado?(estado) do
    sin_cumplir(estado.conocido, estado.vc) != %{}
  end

  defp programar_resumen(config) do
    cada = config.resumen_cada_ms

    Process.send_after(
      self(),
      :resumen,
      cada - div(cada, 5) + :rand.uniform(div(cada, 5) * 2 + 1) - 1
    )
  end

  defp pedir_historiales(%{fuera: true} = estado, _metas) do
    estado
  end

  # Each request makes every neighbour broadcast its whole history, so they
  # are spaced: at most one per pedir_cada, which doubles (up to
  # pedir_max_ms) while none of what the last request was for has arrived.
  # An author whose ops we reject (another group breaking the contract)
  # stays missing for ever and ends up asked for every 5 min.
  defp pedir_historiales(estado, metas) do
    t = ahora()

    cond do
      estado.ultimo_pedido != nil and t - estado.ultimo_pedido < estado.pedir_cada ->
        estado

      estado.ultimo_pedido != nil and estado.pedido_para != %{} and
          sin_cumplir(estado.pedido_para, estado.vc) == estado.pedido_para ->
        pedir(estado, t, metas, min(estado.pedir_cada * 2, estado.config.pedir_max_ms))

      true ->
        pedir(estado, t, metas, estado.config.pedir_tras_ms)
    end
  end

  defp pedir(estado, t, metas, cada) do
    difundir(estado, {:hello, node()})

    %{
      estado
      | ultimo_pedido: t,
        pedir_cada: cada,
        pedido_para: metas,
        pedidos: estado.pedidos + 1
    }
  end

  # A history requested by `:nodeup` or `hello` goes out as one broadcast, at
  # most once per ventana_historial_ms: many requests in a row (a node that
  # starts, six that connect at once, repeated `hello`) are answered by one.
  defp pedir_envio(%{fuera: true} = estado) do
    estado
  end

  defp pedir_envio(%{envio_programado: true} = estado) do
    estado
  end

  defp pedir_envio(estado) do
    espera =
      case estado.ultimo_envio do
        nil -> 0
        t -> max(t + estado.config.ventana_historial_ms - ahora(), 0)
      end

    Process.send_after(self(), :enviar_historiales, espera)
    %{estado | envio_programado: true}
  end

  defp enviar_historial(estado) do
    for op <- Enum.reverse(estado.historial) do
      difundir(estado, {:remote, op})
    end

    :ok
  end

  defp difundir(%{fuera: true}, _mensaje) do
    :ok
  end

  defp difundir(_estado, mensaje) do
    vecinos = Node.list()

    for n <- vecinos do
      GenServer.cast({Mensaje.nombre(), n}, mensaje)
    end

    contar_envio(mensaje, length(vecinos))
  end

  # Messages and bytes (external term size) this replica sent, to measure.
  defp contar_envio(mensaje, copias) do
    {m, b} = Process.get(:enviados, {0, 0})
    Process.put(:enviados, {m + copias, b + copias * :erlang.external_size(mensaje)})
    :ok
  end

  defp ahora() do
    System.monotonic_time(:millisecond)
  end

  defp marca_fuera(archivo) do
    archivo <> ".fuera"
  end

  defp archivo() do
    case Application.get_env(:cpd_doc, :historial) do
      nil -> archivo_por_nombre()
      ruta -> ruta
    end
  end

  defp archivo_por_nombre() do
    if Node.alive?() do
      [nombre, _] = String.split(Atom.to_string(node()), "@")
      Path.join(Application.get_env(:cpd_doc, :datos, "datos"), nombre <> ".log")
    else
      nil
    end
  end
end
