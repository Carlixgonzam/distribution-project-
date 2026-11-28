defmodule CpdDoc.MensajeTest do
  use ExUnit.Case, async: true

  alias CpdDoc.Mensaje

  @ins %{
    op: :ins,
    from: :"crdt1@127.0.0.1",
    vc: %{"crdt1@127.0.0.1": 1},
    pos: [{1, 1, :"crdt1@127.0.0.1"}],
    ch: "h"
  }
  @del %{
    op: :del,
    from: :b@x,
    vc: %{"crdt1@127.0.0.1": 1, b@x: 1},
    pos: [{1, 1, :"crdt1@127.0.0.1"}]
  }

  test "acepta los ejemplos del contrato y descarta claves de más" do
    assert Mensaje.leer(@ins) == {:ok, @ins}
    assert Mensaje.leer(@del) == {:ok, @del}
    assert Mensaje.leer(Map.put(@ins, :extra, 1)) == {:ok, @ins}
    assert {:ok, _} = Mensaje.leer(%{@ins | ch: "é"})
    assert {:ok, _} = Mensaje.leer(%{@ins | ch: "👍🏽"})
  end

  test "rechaza cualquier otra forma" do
    malos = [
      %{},
      :basura,
      Map.delete(@ins, :ch),
      %{@ins | op: :otra},
      %{@ins | ch: "ab"},
      %{@ins | ch: ""},
      %{@ins | ch: <<255>>},
      %{@ins | ch: <<194, 169, 224>>},
      %{@ins | ch: ~c"a"},
      %{@ins | from: "texto"},
      %{@ins | from: nil},
      %{@ins | vc: %{}},
      %{@ins | vc: %{"crdt1@127.0.0.1": 0}},
      %{@ins | vc: %{"crdt1@127.0.0.1": 1, otro: -1}},
      %{@ins | vc: [{:a, 1}]},
      %{@ins | pos: []},
      %{@ins | pos: [{2, 1, :a}]},
      %{@ins | pos: [{1, 0, :a}]},
      %{@ins | pos: [{1, 1, "a"}]},
      %{@ins | pos: [{1, 1, :a} | :impropia]},
      %{@ins | pos: [{1, 1}]}
    ]

    for m <- malos do
      assert Mensaje.leer(m) == :error, inspect(m)
    end
  end

  test "20 000 entradas al azar nunca lanzan error y lo aceptado vuelve a pasar la validación" do
    for _ <- 1..20_000 do
      entrada = CpdDoc.Azar.mensaje()

      case Mensaje.leer(entrada) do
        :error -> :ok
        {:ok, op} -> assert Mensaje.leer(op) == {:ok, op}
      end

      case entrada do
        {:remote, op} -> Mensaje.leer(op)
        _ -> :ok
      end
    end
  end

  test "un grafema de muchos bytes y un camino largo se aceptan, como en el contrato" do
    acentos = "e" <> String.duplicate("\u0301", 40)
    camino = for seq <- 1..20_000, do: {1, seq, :"crdt1@127.0.0.1"}
    largo = %{@ins | vc: %{"crdt1@127.0.0.1": 20_000}, pos: camino}

    assert byte_size(acentos) == 81
    # Angie (f249d58) caps a grapheme at 4096 bytes; the contract has no cap.
    grande = "e" <> String.duplicate("\u0301", 2050)
    assert byte_size(grande) == 4101
    assert {:ok, _} = Mensaje.leer(%{@ins | ch: grande})
    assert {:ok, _} = Mensaje.leer(%{@ins | ch: acentos})
    assert {:ok, _} = Mensaje.leer(%{@ins | ch: "👨‍👩‍👧‍👦"})
    assert {:ok, _} = Mensaje.leer(largo)
    assert {:ok, _} = Mensaje.leer(%{@del | pos: camino})
  end

  test "un carácter gigante se rechaza sin recorrerlo" do
    enorme = String.duplicate("a", 50_000_000)
    assert Mensaje.leer(%{@ins | ch: enorme}) == :error

    # The best of 5 runs, so a loaded machine doesn't fail it: walking 50 MB
    # takes far more than 10 ms, the first grapheme far less.
    mejor =
      Enum.min(
        for _ <- 1..5, do: elem(:timer.tc(fn -> Mensaje.leer(%{@ins | ch: enorme}) end), 0)
      )

    assert mejor < 10_000
  end

  test "una inserción cuyo último paso no es su propio {seq, from} se rechaza" do
    otro = %{op: :ins, from: :a, vc: %{a: 1}, pos: [{1, 9, :b}], ch: "x"}

    assert Mensaje.leer(otro) == :error
    assert Mensaje.leer(%{otro | pos: [{1, 1, :b}]}) == :error
    assert Mensaje.leer(%{otro | pos: [{1, 2, :a}]}) == :error

    assert Mensaje.leer(%{otro | pos: [{1, 9, :b}, {0, 1, :a}]}) ==
             {:ok, %{otro | pos: [{1, 9, :b}, {0, 1, :a}]}}

    assert Mensaje.leer(%{otro | pos: [{1, 1, :a}]}) == {:ok, %{otro | pos: [{1, 1, :a}]}}
  end

  test "un borrado puede nombrar el PosID de otro autor" do
    del = %{op: :del, from: :a, vc: %{a: 2, b: 9}, pos: [{1, 9, :b}]}
    assert Mensaje.leer(del) == {:ok, del}
  end

  test "lo ya guardado en un log se sigue cargando aunque no cumpla la regla del último paso" do
    viejo = %{op: :ins, from: :a, vc: %{a: 1}, pos: [{1, 9, :b}], ch: "x"}
    assert Mensaje.leer_guardada(viejo) == {:ok, viejo}
  end
end
