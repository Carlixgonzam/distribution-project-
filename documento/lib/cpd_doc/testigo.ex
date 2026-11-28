defmodule CpdDoc.Testigo do
  # Durable witness of the highest seq each of our names reserved.
  #
  # It lives next to the log (`<log>.testigo`) and is written with fsync
  # before the log, for every local batch. If the log later has fewer ops of
  # a name than the witness says, the log lost ops that may already be on
  # other nodes, and that name must never number again. A name can also be
  # marked `:retirado` for good.

  def ruta(archivo) do
    archivo <> ".testigo"
  end

  def leer(ruta) do
    case File.read(ruta) do
      {:ok, datos} -> decodificar(datos)
      {:error, :enoent} -> :ausente
      {:error, _} -> :corrupto
    end
  end

  def escribir(ruta, testigo) do
    binario = :erlang.term_to_binary(testigo)
    temporal = ruta <> ".tmp"

    with :ok <- File.write(temporal, <<:erlang.crc32(binario)::32, binario::binary>>, [:sync]) do
      File.rename(temporal, ruta)
    end
  end

  def apartar(ruta) do
    File.rename(ruta, "#{ruta}.danado-#{System.os_time(:second)}")
  end

  def retirados(testigo, maximos) do
    for {nombre, alto} <- testigo,
        retirado?(alto, Map.get(maximos, nombre, 0)),
        into: MapSet.new() do
      nombre
    end
  end

  defp retirado?(:retirado, _maximo) do
    true
  end

  defp retirado?(alto, maximo) do
    alto > maximo
  end

  defp decodificar(<<suma::32, binario::binary>>) do
    if :erlang.crc32(binario) == suma do
      valido(:erlang.binary_to_term(binario))
    else
      :corrupto
    end
  rescue
    ArgumentError -> :corrupto
  end

  defp decodificar(_datos) do
    :corrupto
  end

  defp valido(testigo) when is_map(testigo) do
    if Enum.all?(testigo, fn {nombre, alto} -> is_atom(nombre) and alto?(alto) end) do
      {:ok, testigo}
    else
      :corrupto
    end
  end

  defp valido(_otro) do
    :corrupto
  end

  defp alto?(:retirado) do
    true
  end

  defp alto?(alto) do
    is_integer(alto) and alto >= 0
  end
end
