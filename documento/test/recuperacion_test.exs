defmodule CpdDoc.RecuperacionTest do
  use ExUnit.Case, async: false

  import CpdDoc.Nodos, only: [llamar: 3, llamar: 4, eventualmente: 1]

  @moduletag :tmp_dir
  @moduletag timeout: 180_000

  @rapida [
    pedir_tras_ms: 300,
    pedir_max_ms: 2_400,
    revisar_cada_ms: 100,
    disco_base_ms: 100,
    disco_max_ms: 400
  ]

  setup %{tmp_dir: dir} = contexto do
    config = Map.get(contexto, :config, @rapida)

    nodos =
      for n <- [:a, :b, :c] do
        CpdDoc.Nodos.iniciar(:"#{n}#{System.unique_integer([:positive])}", dir, config)
      end

    on_exit(fn ->
      for {pid, _} <- nodos do
        try do
          :peer.stop(pid)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    [{pa, a}, {pb, b}, {pc, c}] = nodos
    %{pa: pa, pb: pb, pc: pc, a: a, b: b, c: c, todos: [pa, pb, pc]}
  end

  defp unir(pid, nodo) do
    true = llamar(pid, Node, :connect, [nodo])
  end

  defp malla(c) do
    unir(c.pa, c.b)
    unir(c.pa, c.c)
    unir(c.pb, c.c)
  end

  defp texto(pid) do
    llamar(pid, CpdDoc, :texto)
  end

  defp estado(pid) do
    llamar(pid, CpdDoc, :estado)
  end

  defp iguales?(pids, esperado) do
    Enum.all?(pids, fn p -> texto(p) == esperado end)
  end

  defp inyectar(pid, op) do
    :ok = llamar(pid, GenServer, :cast, [Crdt.Replica, {:remote, op}])
  end

  defp reiniciar(pid, accion) do
    :ok = llamar(pid, CpdDoc.Nodos, :reiniciar_replica, [accion])
  end

  describe "1. disco" do
    test "una edición local que falla deja editar solo tras recuperar, y no repite el seq de una línea que sí llegó al log",
         c do
      malla(c)
      :ok = llamar(c.pb, CpdDoc, :insertar, [0, "ab"])
      assert eventualmente(fn -> iguales?(c.todos, "ab") end)

      :ok = llamar(c.pb, CpdDoc.Nodos, :romper_disco, [])
      assert {:error, {:disco, _}} = llamar(c.pb, CpdDoc, :insertar, [2, "c"])
      assert llamar(c.pb, CpdDoc, :insertar, [2, "c"]) == {:error, :disco_recuperando}

      # A line that did reach the log (written, sync not confirmed) as seq 3.
      assert llamar(c.pb, CpdDoc.Nodos, :linea_escrita_antes_del_fallo, ["X"]) == 3
      llamar(c.pb, CpdDoc.Nodos, :arreglar_disco, [])

      assert eventualmente(fn -> iguales?(c.todos, "Xab") end)
      assert eventualmente(fn -> estado(c.pb).disco == :ok end)
      :ok = llamar(c.pb, CpdDoc, :insertar, [3, "d"])
      assert eventualmente(fn -> iguales?(c.todos, "Xabd") end)
      assert estado(c.pa).reloj[c.b] == 4
    end
  end

  describe "2. buffer causal" do
    test "sin reconexión ni edición nueva, lo que espera por una operación perdida pide historial y se destraba",
         c do
      unir(c.pa, c.b)
      :ok = llamar(c.pb, CpdDoc, :salir)
      :ok = llamar(c.pa, CpdDoc, :insertar, [0, "abcdef"])
      ops = llamar(c.pa, CpdDoc, :historial)
      :ok = llamar(c.pb, CpdDoc.Nodos, :volver_sin_avisar, [])

      # A:1 is lost for good on this path, the others arrive out of order.
      for i <- [5, 2, 4, 1] do
        inyectar(c.pb, Enum.at(ops, i))
      end

      assert texto(c.pb) == ""
      assert length(estado(c.pb).en_espera) == 4
      assert eventualmente(fn -> texto(c.pb) == "abcdef" end)
      assert estado(c.pb).en_espera == []
    end

    @tag config: Keyword.put(@rapida, :max_espera, 2)
    test "con el buffer lleno lo rechazado vuelve con la reconciliación", c do
      unir(c.pa, c.b)
      :ok = llamar(c.pb, CpdDoc, :salir)
      :ok = llamar(c.pa, CpdDoc, :insertar, [0, "abcdef"])
      ops = llamar(c.pa, CpdDoc, :historial)
      :ok = llamar(c.pb, CpdDoc.Nodos, :volver_sin_avisar, [])

      for i <- [5, 2, 4, 1, 3] do
        inyectar(c.pb, Enum.at(ops, i))
      end

      assert eventualmente(fn -> texto(c.pb) == "abcdef" end)
      assert estado(c.pb).rechazadas >= 3
      assert estado(c.pb).en_espera == []
    end
  end

  describe "3. identidad" do
    test "log borrado con el testigo intacto: la identidad no vuelve a numerar", c do
      malla(c)
      :ok = llamar(c.pb, CpdDoc, :insertar, [0, "ab"])
      assert eventualmente(fn -> iguales?(c.todos, "ab") end)

      reiniciar(c.pb, :borrar_log)
      assert llamar(c.pb, CpdDoc, :insertar, [0, "x"]) == {:error, :reiniciar_con_otro_nombre}
      assert estado(c.pb).bloqueado
      assert eventualmente(fn -> texto(c.pb) == "ab" end)
      assert estado(c.pa).reloj[c.b] == 2
    end

    test "log al que le faltan líneas completas, o vacío: también se bloquea", c do
      malla(c)
      :ok = llamar(c.pb, CpdDoc, :insertar, [0, "abc"])
      assert eventualmente(fn -> iguales?(c.todos, "abc") end)

      reiniciar(c.pb, {:dejar_lineas, 1})
      assert llamar(c.pb, CpdDoc, :insertar, [0, "x"]) == {:error, :reiniciar_con_otro_nombre}

      :ok = llamar(c.pc, CpdDoc, :insertar, [0, "z"])
      reiniciar(c.pc, :vaciar_log)
      assert llamar(c.pc, CpdDoc, :insertar, [0, "x"]) == {:error, :reiniciar_con_otro_nombre}
    end

    test "testigo dañado: se bloquea; sin testigo pero con log (versión anterior): sigue numerando",
         c do
      malla(c)
      :ok = llamar(c.pb, CpdDoc, :insertar, [0, "ab"])
      :ok = llamar(c.pc, CpdDoc, :insertar, [0, "cd"])
      assert eventualmente(fn -> iguales?(c.todos, texto(c.pa)) and texto(c.pa) =~ "ab" end)

      reiniciar(c.pb, :danar_testigo)
      assert llamar(c.pb, CpdDoc, :insertar, [0, "x"]) == {:error, :reiniciar_con_otro_nombre}

      reiniciar(c.pc, :borrar_testigo)
      :ok = llamar(c.pc, CpdDoc, :insertar, [0, "e"])
      assert eventualmente(fn -> estado(c.pa).reloj[c.c] == 3 end)
    end

    test "log y testigo perdidos: un vecino devuelve operaciones propias y la identidad se retira",
         c do
      malla(c)
      :ok = llamar(c.pb, CpdDoc, :insertar, [0, "ab"])
      assert eventualmente(fn -> iguales?(c.todos, "ab") end)

      reiniciar(c.pb, :borrar_log_y_testigo)
      assert eventualmente(fn -> estado(c.pb).bloqueado end)
      assert llamar(c.pb, CpdDoc, :insertar, [0, "x"]) == {:error, :reiniciar_con_otro_nombre}
      assert texto(c.pb) == "ab"
    end
  end

  describe "4. validación" do
    test "una inserción con el último paso ajeno no se aplica en ningún nodo ni se reenvía", c do
      malla(c)
      otro = :"team@127.0.0.1"
      mala = %{op: :ins, from: otro, vc: %{otro => 1}, pos: [{1, 9, c.b}], ch: "x"}
      buena = %{mala | pos: [{1, 1, otro}]}

      inyectar(c.pa, mala)
      assert estado(c.pa).ignoradas == 1
      inyectar(c.pa, buena)
      assert eventualmente(fn -> iguales?(c.todos, "x") end)
      assert Enum.all?(c.todos, fn p -> estado(p).reloj[otro] == 1 end)
    end
  end

  describe "4b. bloqueo de integración conocido (Angie, f249d58)" do
    test "insertar–borrar–insertar con el último paso en seq 2 y vc[from] 3: se rechaza, lo siguiente espera y los pedidos se espacian",
         c do
      unir(c.pa, c.b)
      angie = :"angie@127.0.0.1"
      ins1 = %{op: :ins, from: angie, vc: %{angie => 1}, pos: [{1, 1, angie}], ch: "a"}
      del = %{op: :del, from: angie, vc: %{angie => 2}, pos: [{1, 1, angie}]}
      ins2 = %{ins1 | vc: %{angie => 3}, pos: [{1, 1, angie}, {1, 2, angie}], ch: "b"}

      ins3 = %{
        ins1
        | vc: %{angie => 4},
          pos: [{1, 1, angie}, {1, 2, angie}, {1, 4, angie}],
          ch: "c"
      }

      for op <- [ins1, del, ins2, ins3] do
        inyectar(c.pa, op)
      end

      e = estado(c.pa)
      assert e.ignoradas == 1
      assert e.reloj[angie] == 2
      assert [{^angie, 4, %{^angie => 3}}] = e.en_espera

      # pedir_tras_ms 300 and a 2400 ms cap: without backoff, about 13
      # requests in 4 s; with it, 300 + 600 + 1200 + 2400 ms.
      Process.sleep(4_000)
      assert estado(c.pa).pedidos in 3..5
    end
  end

  describe "5. fuera de línea" do
    test "una operación en espera al salir se resuelve al unirse", c do
      malla(c)
      :ok = llamar(c.pc, CpdDoc, :salir)
      :ok = llamar(c.pa, CpdDoc, :insertar, [0, "xy"])
      [_x, y] = llamar(c.pa, CpdDoc, :historial)
      :ok = llamar(c.pc, CpdDoc.Nodos, :poner_en_espera, [y])

      :ok = llamar(c.pc, CpdDoc, :unirse)
      assert eventualmente(fn -> iguales?(c.todos, "xy") end)
      assert estado(c.pc).en_espera == []
    end

    test "reiniciar estando fuera sigue fuera; al unirse converge", c do
      malla(c)
      :ok = llamar(c.pc, CpdDoc, :salir)
      reiniciar(c.pc, :nada)
      assert estado(c.pc).fuera

      :ok = llamar(c.pc, CpdDoc, :insertar, [0, "C"])
      :ok = llamar(c.pa, CpdDoc, :insertar, [0, "A"])
      assert eventualmente(fn -> iguales?([c.pa, c.pb], "A") end)
      assert texto(c.pc) == "C"

      :ok = llamar(c.pc, CpdDoc, :unirse)

      assert eventualmente(fn ->
               iguales?(c.todos, texto(c.pa)) and String.length(texto(c.pa)) == 2
             end)
    end

    test "dos nodos fuera a la vez: cada uno trae lo suyo al unirse", c do
      malla(c)
      :ok = llamar(c.pb, CpdDoc, :salir)
      :ok = llamar(c.pc, CpdDoc, :salir)
      :ok = llamar(c.pa, CpdDoc, :insertar, [0, "a"])
      :ok = llamar(c.pb, CpdDoc, :insertar, [0, "b"])
      :ok = llamar(c.pc, CpdDoc, :insertar, [0, "c"])

      :ok = llamar(c.pb, CpdDoc, :unirse)

      assert eventualmente(fn ->
               iguales?([c.pa, c.pb], texto(c.pa)) and String.length(texto(c.pa)) == 2
             end)

      assert texto(c.pc) == "c"

      :ok = llamar(c.pc, CpdDoc, :unirse)

      assert eventualmente(fn ->
               iguales?(c.todos, texto(c.pa)) and String.length(texto(c.pa)) == 3
             end)
    end

    test "el autor ya no está al volver: otro nodo que lo tiene se lo da", c do
      malla(c)
      :ok = llamar(c.pc, CpdDoc, :salir)
      :ok = llamar(c.pa, CpdDoc, :insertar, [0, "de A"])
      assert eventualmente(fn -> texto(c.pb) == "de A" end)
      :peer.stop(c.pa)

      :ok = llamar(c.pc, CpdDoc, :unirse)
      assert eventualmente(fn -> texto(c.pc) == "de A" end)
    end

    test "si la única copia se pierde mientras el otro está fuera, no hay de dónde recuperarla",
         c do
      unir(c.pa, c.c)
      :ok = llamar(c.pc, CpdDoc, :salir)
      :ok = llamar(c.pa, CpdDoc, :insertar, [0, "solo A"])
      :peer.stop(c.pa)

      unir(c.pb, c.c)
      :ok = llamar(c.pb, CpdDoc, :insertar, [0, "B"])
      :ok = llamar(c.pc, CpdDoc, :unirse)
      assert eventualmente(fn -> iguales?([c.pb, c.pc], "B") end)
      refute Map.has_key?(estado(c.pc).reloj, c.a)
    end
  end

  describe "2b. operación perdida que nadie espera" do
    @tag config: Keyword.put(@rapida, :resumen_cada_ms, 200)
    test "perdida estando conectado, sin nada en espera y con su autor ya desconectado: el resumen de reloj de otro nodo la trae",
         c do
      malla(c)
      # Let the histories of the nodeups (2 s window) go out first, so they
      # can't bring the lost op.
      Process.sleep(2_500)
      :ok = llamar(c.pb, CpdDoc, :salir)
      :ok = llamar(c.pa, CpdDoc, :insertar, [0, "x"])
      assert eventualmente(fn -> texto(c.pc) == "x" end)

      # b lost a:1 while connected; nothing later waits on it, and a leaves.
      :ok = llamar(c.pb, CpdDoc.Nodos, :volver_sin_avisar, [])
      :peer.stop(c.pa)
      assert texto(c.pb) == ""
      assert estado(c.pb).en_espera == []

      # No nodeup, no manual hello, no new edit.
      assert eventualmente(fn -> texto(c.pb) == "x" end)
      assert estado(c.pb).pedidos >= 1
    end

    @tag config: Keyword.put(@rapida, :resumen_cada_ms, 200)
    test "en fase estable los resúmenes no disparan pedidos de historial", c do
      malla(c)

      for p <- c.todos do
        :ok = llamar(p, CpdDoc, :insertar, [0, "ab"])
      end

      assert eventualmente(fn ->
               iguales?(c.todos, texto(c.pa)) and String.length(texto(c.pa)) == 6
             end)

      Process.sleep(1_000)
      antes = Enum.map(c.todos, fn p -> estado(p).pedidos end)
      Process.sleep(3_000)
      assert Enum.map(c.todos, fn p -> estado(p).pedidos end) == antes
      refute Enum.any?(c.todos, fn p -> estado(p).atrasado end)
    end

    test "un resumen mal formado se ignora", c do
      unir(c.pa, c.b)
      :ok = llamar(c.pb, GenServer, :cast, [{Crdt.Replica, c.a}, {:reloj, "x", %{}}])
      :ok = llamar(c.pb, GenServer, :cast, [{Crdt.Replica, c.a}, {:reloj, c.b, %{c.b => -1}}])
      assert eventualmente(fn -> estado(c.pa).ignoradas == 2 end)
      refute estado(c.pa).atrasado
    end
  end

  describe "6. llamadas y hello" do
    test "editar o salir solo desde el propio nodo; leer sí desde otro", c do
      malla(c)
      replica = {Crdt.Replica, c.a}

      assert llamar(c.pb, GenServer, :call, [replica, {:local, {:insertar, 0, "x"}}]) ==
               {:error, :solo_local}

      assert llamar(c.pb, GenServer, :call, [replica, :salir]) == {:error, :solo_local}
      assert llamar(c.pb, GenServer, :call, [replica, :texto]) == ""
      refute estado(c.pa).fuera
    end

    test "100 hello seguidos: el historial sale por broadcast como mucho dos veces, y el último se atiende",
         c do
      malla(c)
      :ok = llamar(c.pa, CpdDoc, :insertar, [0, String.duplicate("x", 20)])
      assert eventualmente(fn -> iguales?(c.todos, String.duplicate("x", 20)) end)
      # Past the 2 s window of the histories sent on the nodeups of malla/1.
      Process.sleep(2_500)
      antes_b = estado(c.pb).duplicadas
      antes_c = estado(c.pc).duplicadas

      for _ <- 1..100 do
        :ok = llamar(c.pb, GenServer, :cast, [{Crdt.Replica, c.a}, {:hello, c.b}])
      end

      # The 100 arrive before the send fires: one broadcast answers them all
      # (20 ops, to b and to c).
      assert eventualmente(fn -> estado(c.pb).duplicadas - antes_b == 20 end)
      assert eventualmente(fn -> estado(c.pc).duplicadas - antes_c == 20 end)

      # A hello right after that broadcast, inside its 2 s window, is not
      # dropped: it is answered when the window ends.
      :ok = llamar(c.pb, GenServer, :cast, [{Crdt.Replica, c.a}, {:hello, c.b}])
      Process.sleep(500)
      assert estado(c.pb).duplicadas - antes_b == 20
      assert eventualmente(fn -> estado(c.pb).duplicadas - antes_b == 40 end)
      Process.sleep(2_500)
      assert estado(c.pb).duplicadas - antes_b == 40
      assert estado(c.pc).duplicadas - antes_c == 40
    end

    test "un hello que nombra un nodo no conectado no abre conexiones", c do
      unir(c.pa, c.b)
      :ok = llamar(c.pb, GenServer, :cast, [{Crdt.Replica, c.a}, {:hello, :"fantasma@127.0.0.1"}])
      Process.sleep(300)
      assert llamar(c.pa, Node, :list, []) == [c.b]
    end
  end
end
