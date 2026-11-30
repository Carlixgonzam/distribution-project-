defmodule CpdDoc.TraficoTest do
  # mix test --only medicion
  use ExUnit.Case, async: false

  import CpdDoc.Nodos, only: [llamar: 3, llamar: 4, eventualmente: 1]

  @moduletag :medicion
  @moduletag :tmp_dir
  @moduletag timeout: 600_000

  @fase_estable_ms 120_000
  @por_nodo 500

  test "tráfico en fase estable con seis nodos y un historial crecido", %{tmp_dir: dir} do
    nodos =
      for i <- 1..6 do
        CpdDoc.Nodos.iniciar(:"n#{i}x#{System.unique_integer([:positive])}", dir)
      end

    on_exit(fn -> Enum.each(nodos, fn {pid, _} -> :peer.stop(pid) end) end)
    pids = Enum.map(nodos, fn {pid, _} -> pid end)

    for {pid, _} <- nodos, {_, otro} <- nodos, pid != otro do
      llamar(pid, Node, :connect, [otro])
    end

    for pid <- pids, _ <- 1..div(@por_nodo, 50) do
      :ok = llamar(pid, CpdDoc, :insertar, [0, String.duplicate("a", 50)])
    end

    total = 6 * @por_nodo

    assert eventualmente(fn ->
             Enum.all?(pids, fn p -> llamar(p, CpdDoc, :estado).historial == total end)
           end)

    Process.sleep(5_000)
    {app0, red0} = medir(pids)
    Process.sleep(@fase_estable_ms)
    {app1, red1} = medir(pids)

    {mensajes, bytes} = resta(app1, app0)
    {bytes_red, paquetes_red} = resta(red1, red0)
    segundos = div(@fase_estable_ms, 1000)
    pedidos = Enum.sum(Enum.map(pids, fn p -> llamar(p, CpdDoc, :estado).pedidos end))

    {app2, red2} = medir(pids)

    for p <- pids do
      llamar(p, Kernel, :send, [Crdt.Replica, {:nodeup, :medicion@nadie}])
    end

    assert eventualmente(fn -> elem(resta(elem(medir(pids), 0), app2), 0) >= 6 * 5 * total end)
    Process.sleep(2_000)
    {app3, red3} = medir(pids)
    {ronda_m, ronda_b} = resta(app3, app2)
    {ronda_red, _} = resta(red3, red2)

    IO.puts("""

    6 nodos, historial de #{total} operaciones por nodo, fase estable de #{segundos} s sin ediciones
      réplicas (mensajes CpdDoc):   #{mensajes} mensajes, #{bytes} bytes (tamaño externo de los términos)
      red (enlaces de distribución): #{paquetes_red} paquetes, #{bytes_red} bytes (incluye ticks y cabeceras)
      por segundo, los 6 nodos:     #{Float.round(mensajes / segundos, 2)} mensajes, #{Float.round(bytes_red / segundos, 1)} bytes en red
      pedidos de historial en la fase: #{pedidos}
    una ronda de reenvío completo (cada nodo difunde su historial una vez):
      #{ronda_m} mensajes, #{ronda_b} bytes de términos, #{ronda_red} bytes en red
    """)

    assert pedidos == 0
    assert mensajes <= 6 * 5 * (div(segundos * 1000, 24_000) + 1)
  end

  defp medir(pids) do
    pares =
      for p <- pids do
        {llamar(p, CpdDoc, :estado).enviados, llamar(p, CpdDoc.Nodos, :trafico_red)}
      end

    {suma(Enum.map(pares, &elem(&1, 0))), suma(Enum.map(pares, &elem(&1, 1)))}
  end

  defp suma(pares) do
    Enum.reduce(pares, {0, 0}, fn {a, b}, {x, y} -> {a + x, b + y} end)
  end

  defp resta({a, b}, {x, y}) do
    {a - x, b - y}
  end
end
