defmodule CpdDoc.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children =
      if Application.get_env(:cpd_doc, :arrancar, true) do
        [CpdDoc.Replica, CpdDoc.Descubrimiento] ++ web() ++ target_children()
      else
        []
      end

    opts = [strategy: :one_for_one, name: CpdDoc.Supervisor]
    Supervisor.start_link(children, opts)
  end

  defp web() do
    case Application.get_env(:cpd_doc, :web) do
      nil ->
        []

      puerto ->
        IO.puts("interfaz web en http://localhost:#{puerto}")
        ip = Application.get_env(:cpd_doc, :web_ip, {127, 0, 0, 1})
        [{Bandit, plug: CpdDoc.Web, scheme: :http, ip: ip, port: puerto}]
    end
  end

  if Mix.target() == :host do
    defp target_children() do
      []
    end
  else
    defp target_children() do
      [CpdDoc.Red]
    end
  end
end
