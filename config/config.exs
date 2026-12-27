import Config

# The tests start the parts that they need, so the application starts nothing
# by itself in the test environment.
config :ocpp_proxy, start_services: config_env() != :test

config :ocpp_proxy, ecto_repos: [OcppProxy.Repo]

config :ocpp_proxy, OcppProxy.Repo,
  log: false,
  migration_source: "ocpp_proxy_schema_migrations",
  pool_size: 5

# Elixir has its own JSON module, so the release needs no library for it.
config :postgrex, :json_library, JSON
