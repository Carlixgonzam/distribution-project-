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
