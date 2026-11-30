defmodule CpdDoc.WebTest do
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn
  import CpdDoc.Nodos, only: [llamar: 3, llamar: 4, eventualmente: 1]

  alias CpdDoc.Web.Adaptador

  @moduletag :tmp_dir

  defp pedir(metodo, ruta, cuerpo \\ nil) do
    conn =
      if cuerpo do
        metodo
        |> conn(ruta, Jason.encode!(cuerpo))
        |> put_req_header("content-type", "application/json")
      else
        conn(metodo, ruta)
      end

    respuesta = CpdDoc.Web.call(conn, CpdDoc.Web.init([]))
    {respuesta.status, Jason.decode!(respuesta.resp_body)}
  end

  describe "las rutas de la interfaz de Diego sobre nuestra réplica" do
    setup %{tmp_dir: dir} do
      Application.put_env(:cpd_doc, :historial, Path.join(dir, "w.log"))
      on_exit(fn -> Application.delete_env(:cpd_doc, :historial) end)
      start_supervised!(CpdDoc.Replica)
      :ok
    end

    test "página, estado, raw, operaciones y nodos responden con las formas que espera la página" do
      x = %{op: :ins, from: :x, vc: %{x: 1}, pos: [{1, 1, :x}], ch: "h"}
      GenServer.cast(Crdt.Replica, {:remote, x})

      GenServer.cast(
        Crdt.Replica,
        {:remote, %{op: :del, from: :x, vc: %{x: 2}, pos: [{1, 1, :x}]}}
      )

      GenServer.cast(Crdt.Replica, {:remote, %{x | vc: %{x: 3}, pos: [{1, 3, :x}], ch: "i"}})
      assert CpdDoc.texto() == "i"

      respuesta = CpdDoc.Web.call(conn(:get, "/"), CpdDoc.Web.init([]))
      assert respuesta.status == 200
      assert respuesta.resp_body =~ "Masters of treedoc"

      assert {200, estado} = pedir(:get, "/state")
      assert estado["chars"] == [%{"ch" => "i", "id" => [[1, 3, "x"]]}]
      assert estado["clock"] == %{"x" => 3}
      assert estado["left"] == false
      assert estado["waiting"] == 0

      assert {200, %{"status" => s}} = pedir(:get, "/api/status")
      assert %{"chars" => 2, "dead" => 1, "history" => 3, "blocked" => false, "waiting" => []} = s

      assert {200, %{"rows" => filas, "total" => 2}} = pedir(:get, "/api/raw")
      assert Enum.map(filas, fn f -> {f["ch"], f["dead"]} end) == [{"h", true}, {"i", false}]

      assert {200, %{"ops" => ops, "total" => 3}} = pedir(:get, "/api/ops")

      assert Enum.map(ops, fn o -> {o["op"], o["seq"]} end) == [
               {"ins", 1},
               {"del", 2},
               {"ins", 3}
             ]

      assert {200, %{"text" => "i"}} = pedir(:get, "/api/doc")
      assert {200, %{"rows" => [%{"self" => true}]}} = pedir(:get, "/api/peers")
      assert {404, _} = pedir(:get, "/api/status?node=nadie@nada")
    end

    test "editar sin red responde 422 con el motivo y el estado; un id desconocido también" do
      assert {422, %{"error" => ":sin_red", "chars" => []}} =
               pedir(:post, "/edit", %{del: [], after: [], ins: "x"})

      assert {422, %{"error" => "invalid id"}} =
               pedir(:post, "/edit", %{del: [[1, 1, "átomo que no existe"]], after: [], ins: ""})

      assert {400, _} = pedir(:post, "/edit", %{nada: 1})
    end
  end

  describe "History" do
    setup %{tmp_dir: dir} do
      Application.put_env(:cpd_doc, :historial, Path.join(dir, "h.log"))
      on_exit(fn -> Application.delete_env(:cpd_doc, :historial) end)
      start_supervised!(CpdDoc.Replica)
      :ok
    end

    test "agrupa en ediciones: palabra escrita, borrado, otro autor; la más nueva primero" do
      x = :"x@127.0.0.1"
      y = :"y@127.0.0.1"
      ins = fn de, seq, pos, ch -> %{op: :ins, from: de, vc: %{de => seq}, pos: pos, ch: ch} end
      del = fn de, seq, pos -> %{op: :del, from: de, vc: %{de => seq}, pos: pos} end
      h = [{1, 1, x}]
      o = [{1, 1, x}, {1, 2, x}]
      l = [{1, 1, x}, {1, 2, x}, {1, 3, x}]

      for op <- [
            ins.(x, 1, h, "h"),
            ins.(x, 2, o, "o"),
            ins.(x, 3, l, "l"),
            del.(x, 4, o),
            del.(x, 5, l),
            ins.(y, 1, [{0, 1, y}], "Y")
          ] do
        GenServer.cast(Crdt.Replica, {:remote, op})
      end

      assert CpdDoc.texto() == "Yh"
      assert {200, %{"total" => 6, "edits" => ediciones}} = pedir(:get, "/api/history")

      assert Enum.map(ediciones, fn e -> {e["from"], e["op"], e["text"], e["seq"], e["count"]} end) ==
               [
                 {"y@127.0.0.1", "ins", "Y", [1, 1], 1},
                 {"x@127.0.0.1", "del", "ol", [4, 5], 2},
                 {"x@127.0.0.1", "ins", "hol", [1, 3], 3}
               ]

      assert Enum.all?(ediciones, fn e -> is_integer(e["at"]) end)
      assert {200, %{"total" => 6, "same" => true}} = pedir(:get, "/api/history?known=6")

      # The times are in the log: they come back after a restart.
      horas = Enum.map(ediciones, fn e -> e["at"] end)
      stop_supervised!(CpdDoc.Replica)
      start_supervised!(CpdDoc.Replica)
      {200, %{"edits" => otra_vez}} = pedir(:get, "/api/history")
      assert Enum.map(otra_vez, fn e -> e["at"] end) == horas
    end

    test "ediciones separadas en el tiempo o interrumpidas por otro autor son filas distintas" do
      x = :x
      y = :y
      ahora = 1_800_000_000_000
      a = %{op: :ins, from: x, vc: %{x: 1}, pos: [{1, 1, x}], ch: "a"}
      b = %{op: :ins, from: x, vc: %{x: 2}, pos: [{1, 1, x}, {1, 2, x}], ch: "b"}
      c = %{op: :ins, from: x, vc: %{x: 3}, pos: [{1, 1, x}, {1, 2, x}, {1, 3, x}], ch: "c"}
      z = %{op: :ins, from: y, vc: %{y: 1}, pos: [{0, 1, y}], ch: "z"}
      doc = Enum.reduce([a, b, c, z], CpdDoc.Treedoc.nuevo(), &CpdDoc.Treedoc.aplicar(&2, &1))

      textos = fn registro -> Enum.map(Adaptador.ediciones(registro, doc), & &1.text) end
      assert textos.([{a, ahora}, {b, ahora + 100}, {c, ahora + 200}]) == ["abc"]
      assert textos.([{a, ahora}, {b, ahora + 100}, {c, ahora + 5_000}]) == ["c", "ab"]
      assert textos.([{a, ahora}, {z, ahora + 50}, {b, ahora + 100}]) == ["b", "z", "a"]
      assert textos.([{a, nil}, {b, nil}]) == ["ab"]
    end
  end

  describe "con nodos reales" do
    setup %{tmp_dir: dir} do
      nodos =
        for n <- [:a, :b] do
          CpdDoc.Nodos.iniciar(:"#{n}#{System.unique_integer([:positive])}", dir)
        end

      on_exit(fn -> Enum.each(nodos, fn {pid, _} -> :peer.stop(pid) end) end)
      [{pa, a}, {pb, b}] = nodos
      true = llamar(pa, Node, :connect, [b])
      %{pa: pa, pb: pb, a: a, b: b}
    end

    test "respuesta HTTP perdida: el servidor aplica «A», el navegador reenvía el mismo POST y queda una sola «A»",
         c do
      editar = fn cuerpo -> llamar(c.pa, CpdDoc.Web.Adaptador, :editar, [cuerpo]) end
      post = %{del: [], anchor: [], ins: "A", seq: 0}

      assert editar.(post) == :ok
      assert editar.(post) == :ok
      assert llamar(c.pa, CpdDoc, :texto) == "A"

      :ok = llamar(c.pa, CpdDoc.Nodos, :reiniciar_replica, [:nada])
      assert editar.(post) == :ok
      assert llamar(c.pa, CpdDoc, :texto) == "A"
      assert eventualmente(fn -> llamar(c.pb, CpdDoc, :texto) == "A" end)
      assert llamar(c.pa, CpdDoc, :estado).reloj[c.a] == 1
    end

    test "dos ventanas en el mismo nodo: la obsoleta se rechaza sin aplicar; un autor remoto no la vuelve obsoleta",
         c do
      editar = fn cuerpo -> llamar(c.pa, CpdDoc.Web.Adaptador, :editar, [cuerpo]) end

      assert editar.(%{del: [], anchor: [], ins: "A", seq: 0}) == :ok
      assert editar.(%{del: [], anchor: [], ins: "B", seq: 0}) == {:error, :obsoleta}
      assert llamar(c.pa, CpdDoc, :texto) == "A"
      assert editar.(%{del: [], anchor: [], ins: "B", seq: 1}) == :ok
      assert llamar(c.pa, CpdDoc, :texto) == "BA"

      :ok = llamar(c.pb, CpdDoc, :insertar, [0, "x"])
      assert eventualmente(fn -> llamar(c.pa, CpdDoc, :texto) == "xBA" end)
      assert editar.(%{del: [], anchor: [], ins: "C", seq: 2}) == :ok
      assert eventualmente(fn -> llamar(c.pb, CpdDoc, :texto) =~ "C" end)
    end

    test "por HTTP: 409 con el estado actual y su seq cuando la edición es obsoleta", c do
      :ok =
        llamar(c.pa, CpdDoc.Web.Adaptador, :editar, [%{del: [], anchor: [], ins: "A", seq: 0}])

      {estado, cuerpo} =
        llamar(c.pa, CpdDoc.WebTest.Http, :post, [%{del: [], after: [], ins: "B", seq: 0}])

      assert estado == 409
      assert cuerpo["stale"] == true
      assert cuerpo["seq"] == 1
      assert Enum.map(cuerpo["chars"], fn ch -> ch["ch"] end) == ["A"]
    end

    test "la edición por PosID de la página llega por broadcast, y cada nodo ve el estado del otro",
         c do
      :ok = llamar(c.pa, Adaptador, :editar, [%{del: [], anchor: [], ins: "hola"}])
      assert eventualmente(fn -> llamar(c.pb, CpdDoc, :texto) == "hola" end)

      [{"h", h, false}, {"o", o, false} | _] =
        llamar(c.pa, Adaptador, :preguntar, [c.a, :debug, 2_000])

      :ok = llamar(c.pb, Adaptador, :editar, [%{del: [o], anchor: h, ins: "u"}])
      assert eventualmente(fn -> llamar(c.pa, CpdDoc, :texto) == "hula" end)

      :ok = llamar(c.pb, CpdDoc, :salir)
      estado_b = llamar(c.pa, Adaptador, :preguntar, [c.b, :status, 2_000])
      assert estado_b.left == true
      assert estado_b.clock == %{c.a => 4, c.b => 2}

      assert llamar(c.pa, Adaptador, :preguntar, [:"nadie@127.0.0.1", :status, 500]) ==
               {:error, :unreachable}

      # b's History seen from a: b's replacement and a's "hola", grouped.
      {:ok, 6, ediciones} = llamar(c.pa, Adaptador, :historia, [c.b, 2_000])

      assert Enum.map(ediciones, fn e -> {e.from, e.op, e.text} end) == [
               {c.b, "ins", "u"},
               {c.b, "del", "o"},
               {c.a, "ins", "hola"}
             ]
    end
  end
end
