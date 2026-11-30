defmodule CpdDoc.Web.Adaptador do
  # What Diego's web (CpdDoc.Web) asks a replica, answered by ours.
  #
  # Ours is asked first; a node of Diego's implementation doesn't know our
  # calls, so then his own call is passed through unchanged. That way the
  # Nodes view shows his nodes too. Only reads go to other nodes: edits are
  # always on this node.

  alias CpdDoc.Mensaje
  alias CpdDoc.Treedoc

  def preguntar(nodo, :status, espera) do
    case llamar(nodo, :estado, espera) do
      %{reloj: _} = estado -> estado(estado)
      {:error, :unreachable} = error -> error
      _ -> llamar(nodo, :status, espera)
    end
  end

  def preguntar(nodo, :text, espera) do
    case llamar(nodo, :texto, espera) do
      texto when is_binary(texto) -> texto
      {:error, :unreachable} = error -> error
      _ -> llamar(nodo, :text, espera)
    end
  end

  def preguntar(nodo, :debug, espera) do
    case llamar(nodo, :documento, espera) do
      %{atomos: _, borrados: _} = doc -> filas(doc)
      {:error, :unreachable} = error -> error
      _ -> llamar(nodo, :debug, espera)
    end
  end

  def preguntar(nodo, :history, espera) do
    case llamar(nodo, :historial, espera) do
      ops when is_list(ops) -> ops
      {:error, :unreachable} = error -> error
      _ -> llamar(nodo, :history, espera)
    end
  end

  def preguntar(_nodo, _otra, _espera) do
    {:error, :desconocida}
  end

  # The History tab: every applied op of `nodo`, grouped into edits, newest
  # first. Ours only (another implementation has no `:registro`).
  def historia(nodo, espera) do
    with registro when is_list(registro) <- llamar(nodo, :registro, espera),
         %{atomos: _} = doc <- llamar(nodo, :documento, espera) do
      {:ok, length(registro), ediciones(registro, doc)}
    else
      {:error, :unreachable} = error -> error
      _ -> {:error, :no_disponible}
    end
  end

  # Consecutive ops of the same author, of the same kind, with consecutive
  # seq and written within 1.5 s of each other, are one edit: a word typed
  # or deleted shows as one row, not one per char.
  def ediciones(registro, doc) do
    registro
    |> Enum.reduce([], fn {op, hora}, grupos -> agrupar(grupos, op, hora) end)
    |> Enum.map(fn grupo -> cerrar(grupo, doc) end)
  end

  defp agrupar([g | resto] = grupos, op, hora) do
    seq = op.vc[op.from]

    if g.from == op.from and g.op == op.op and seq == g.hasta + 1 and cerca?(g.ultima, hora) do
      [%{g | hasta: seq, ultima: hora, ops: [op | g.ops]} | resto]
    else
      [grupo(op, hora) | grupos]
    end
  end

  defp agrupar([], op, hora) do
    [grupo(op, hora)]
  end

  defp grupo(op, hora) do
    seq = op.vc[op.from]
    %{from: op.from, op: op.op, desde: seq, hasta: seq, hora: hora, ultima: hora, ops: [op]}
  end

  defp cerca?(nil, nil), do: true
  defp cerca?(a, b) when is_integer(a) and is_integer(b), do: b - a <= 1_500
  defp cerca?(_a, _b), do: false

  # The text in document order. A delete shows the char it deleted: the
  # tombstone keeps it.
  defp cerrar(g, doc) do
    ordenadas = Enum.sort(g.ops, fn a, b -> Treedoc.menor?(a.pos, b.pos) end)

    texto =
      Enum.map_join(ordenadas, fn
        %{op: :ins, ch: ch} -> ch
        %{op: :del, pos: pos} -> Map.get(doc.atomos, pos, "")
      end)

    %{
      at: g.hora,
      from: g.from,
      op: Atom.to_string(g.op),
      text: texto,
      seq: [g.desde, g.hasta],
      count: length(g.ops)
    }
  end

  def editar(%{del: ids, anchor: ancla, ins: texto, seq: base}) when is_integer(base) do
    CpdDoc.editar_web(base, %{del: ids, ancla: ancla, ins: texto})
  end

  def editar(%{del: ids, anchor: ancla, ins: texto}) do
    CpdDoc.editar(%{del: ids, ancla: ancla, ins: texto})
  end

  def estado(e) do
    %{
      node: e.nodo,
      author: e.autor,
      peers: e.vecinos,
      clock: e.reloj,
      waiting: e.en_espera,
      history: e.historial,
      chars: e.caracteres,
      dead: e.borrados,
      received: e.recibidas,
      duplicates: e.duplicadas,
      ignored: e.ignoradas,
      blocked: e.bloqueado,
      left: e.fuera,
      file: e.archivo
    }
  end

  def filas(doc) do
    for {posid, caracter} <- Treedoc.orden(doc) do
      {caracter, posid, MapSet.member?(doc.borrados, posid)}
    end
  end

  defp llamar(nodo, peticion, espera) do
    GenServer.call({Mensaje.nombre(), nodo}, peticion, espera)
  catch
    :exit, _ -> {:error, :unreachable}
  end
end
