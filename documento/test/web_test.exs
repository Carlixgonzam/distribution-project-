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
    end
  end
end
