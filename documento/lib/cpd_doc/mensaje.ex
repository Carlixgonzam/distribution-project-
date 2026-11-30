defmodule CpdDoc.Mensaje do
  @nombre Crdt.Replica
  @max_vc 10_000

  def nombre() do
    @nombre
  end

  def leer(%{op: :ins, from: from, vc: vc, pos: pos} = op) do
    case leer_guardada(op) do
      {:ok, op} -> if propio_ultimo_paso?(from, vc, pos), do: {:ok, op}, else: :error
      :error -> :error
    end
  end

  def leer(op) do
    leer_guardada(op)
  end

  def leer_guardada(%{op: :ins, from: from, vc: vc, pos: pos, ch: ch}) do
    if base?(from, vc, pos) and caracter?(ch) do
      {:ok, %{op: :ins, from: from, vc: vc, pos: pos, ch: ch}}
    else
      :error
    end
  end

  def leer_guardada(%{op: :del, from: from, vc: vc, pos: pos}) do
    if base?(from, vc, pos) do
      {:ok, %{op: :del, from: from, vc: vc, pos: pos}}
    else
      :error
    end
  end

  def leer_guardada(_) do
    :error
  end

  def leer_reloj({:reloj, nodo, vc}) do
    if nodo?(nodo) and vc?(vc) do
      {:ok, nodo, vc}
    else
      :error
    end
  end

  def leer_reloj(_) do
    :error
  end

  defp propio_ultimo_paso?(from, vc, pos) do
    case List.last(pos) do
      {_bit, seq, nodo} -> nodo == from and seq == Map.get(vc, from)
      _ -> false
    end
  end

  def caracter?(ch) when is_binary(ch) do
    String.first(ch) == ch and String.valid?(ch)
  rescue
    ArgumentError -> false
  end

  def caracter?(_) do
    false
  end

  defp base?(from, vc, pos) do
    nodo?(from) and vc?(vc) and propio?(Map.get(vc, from)) and pos != [] and pasos?(pos)
  end

  defp nodo?(from) do
    is_atom(from) and from not in [nil, true, false]
  end

  defp vc?(vc) when is_map(vc) and map_size(vc) <= @max_vc do
    Enum.all?(vc, fn {k, n} -> is_atom(k) and is_integer(n) and n >= 0 end)
  end

  defp vc?(_) do
    false
  end

  defp propio?(n) when is_integer(n) and n >= 1 do
    true
  end

  defp propio?(_) do
    false
  end

  defp pasos?([]) do
    true
  end

  defp pasos?([{bit, seq, nodo} | resto])
       when bit in [0, 1] and is_integer(seq) and seq >= 1 and is_atom(nodo) do
    pasos?(resto)
  end

  defp pasos?(_) do
    false
  end
end
