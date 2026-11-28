import Config

# Add configuration that is only needed when running on the host here.

config :nerves_runtime,
  kv_backend:
    {Nerves.Runtime.KVBackend.InMemory,
     contents: %{
       # The KV store on Nerves systems is typically read from UBoot-env, but
       # this allows us to use a pre-populated InMemory store when running on
       # host for development and testing.
       #
       # https://nerves-runtime.hexdocs.pm/readme.html#using-nerves_runtime-in-tests
       # https://nerves-runtime.hexdocs.pm/readme.html#nerves-system-and-firmware-metadata

       "nerves_fw_active" => "a",
       "a.nerves_fw_architecture" => "generic",
       "a.nerves_fw_description" => "N/A",
       "a.nerves_fw_platform" => "host",
       "a.nerves_fw_version" => "0.0.0"
     }}

config :cpd_doc,
  datos: System.get_env("CPD_DOC_DATOS", "datos"),
  barrido: System.get_env("CPD_DOC_BARRIDO") == "on",
  web:
    (case Integer.parse(System.get_env("CPD_DOC_WEB", "")) do
       {puerto, ""} -> puerto
       _ -> nil
     end),
  arrancar: Mix.env() != :test
