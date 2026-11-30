defmodule CpdDoc.Historial do
  alias CpdDoc.Mensaje

  def abrir(archivo) do
    with :ok <- File.mkdir_p(Path.dirname(archivo)),
         :ok <- cortar_linea_incompleta(archivo) do
      :file.open(archivo, [:append, :binary, :raw])
    end
  end

  def cargar(archivo) do
    case cargar_registro(archivo) do
      {:ok, registro} -> {:ok, solo_ops(registro)}
      {:corrupto, registro, linea} -> {:corrupto, solo_ops(registro), linea}
      {:error, razon} -> {:error, razon}
    end
  end

  # Like cargar/1, each op with the time (ms since 1970) this node wrote it,
  # or nil for a line written before lines carried it.
  def cargar_registro(archivo) do
    case File.read(archivo) do
      {:ok, datos} -> leer_lineas(String.split(datos, "\n", trim: true), 1, [])
      {:error, :enoent} -> {:ok, []}
      {:error, razon} -> {:error, razon}
    end
  end

  def agregar(fd, ops) do
    agregar(fd, ops, System.os_time(:millisecond))
  end

  def agregar(fd, ops, hora) do
    agregar_registro(fd, Enum.map(ops, fn op -> {op, hora} end))
  end

  def agregar_registro(_fd, []) do
    :ok
  end

  def agregar_registro(fd, registro) do
    lineas = Enum.map(registro, fn {op, hora} -> [codificar(op, hora), ?\n] end)

    with :ok <- :file.write(fd, lineas) do
      :file.sync(fd)
    end
  end

  # `prefijo` is a list of ops or of {op, time}; the times are kept.
  def apartar(archivo, prefijo) do
    registro =
      Enum.map(prefijo, fn
        {op, hora} -> {op, hora}
        op -> {op, nil}
      end)

    with :ok <- File.rename(archivo, "#{archivo}.danado-#{System.os_time(:second)}"),
         {:ok, fd} <- abrir(archivo),
         :ok <- agregar_registro(fd, registro) do
      {:ok, fd}
    end
  end

  defp solo_ops(registro) do
    Enum.map(registro, fn {op, _hora} -> op end)
  end

  defp leer_lineas([], _n, registro) do
    {:ok, Enum.reverse(registro)}
  end

  defp leer_lineas([linea | resto], n, registro) do
    case decodificar(linea) do
      {:ok, op, hora} -> leer_lineas(resto, n + 1, [{op, hora} | registro])
      :error -> {:corrupto, Enum.reverse(registro), n}
    end
  end

  # A line is {:h, time, op}; older lines are the op alone.
  defp codificar(op, nil) do
    linea(op)
  end

  defp codificar(op, hora) do
    linea({:h, hora, op})
  end

  defp linea(termino) do
    binario = :erlang.term_to_binary(termino)
    Base.encode64(<<:erlang.crc32(binario)::32, binario::binary>>)
  end

  defp decodificar(linea) do
    case Base.decode64(linea) do
      {:ok, <<suma::32, binario::binary>>} -> verificar(suma, binario)
      _ -> :error
    end
  end

  defp verificar(suma, binario) do
    if :erlang.crc32(binario) == suma do
      con_hora(:erlang.binary_to_term(binario))
    else
      :error
    end
  rescue
    ArgumentError -> :error
  end

  defp con_hora({:h, hora, op}) when is_integer(hora) do
    case Mensaje.leer_guardada(op) do
      {:ok, op} -> {:ok, op, hora}
      :error -> :error
    end
  end

  defp con_hora(op) do
    case Mensaje.leer_guardada(op) do
      {:ok, op} -> {:ok, op, nil}
      :error -> :error
    end
  end

  defp cortar_linea_incompleta(archivo) do
    case File.read(archivo) do
      {:ok, datos} -> cortar(archivo, datos)
      {:error, _} -> :ok
    end
  end

  defp cortar(archivo, datos) do
    if datos == "" or String.ends_with?(datos, "\n") do
      :ok
    else
      truncar(archivo, despues_del_ultimo_salto(datos))
    end
  end

  defp despues_del_ultimo_salto(datos) do
    case :binary.matches(datos, "\n") do
      [] ->
        0

      saltos ->
        {posicion, _} = List.last(saltos)
        posicion + 1
    end
  end

  defp truncar(archivo, posicion) do
    with {:ok, f} <- :file.open(archivo, [:read, :write, :binary, :raw]),
         {:ok, _} <- :file.position(f, posicion),
         :ok <- :file.truncate(f),
         :ok <- :file.sync(f) do
      :file.close(f)
    end
  end
end
