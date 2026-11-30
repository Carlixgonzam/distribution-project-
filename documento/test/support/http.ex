defmodule CpdDoc.WebTest.Http do
  def post(cuerpo) do
    Application.load(:plug)

    conn =
      Plug.Test.conn(:post, "/edit", Jason.encode!(cuerpo))
      |> Plug.Conn.put_req_header("content-type", "application/json")

    respuesta = CpdDoc.Web.call(conn, CpdDoc.Web.init([]))
    {respuesta.status, Jason.decode!(respuesta.resp_body)}
  end
end
