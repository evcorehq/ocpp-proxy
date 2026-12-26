import Config

# The tests start the parts that they need, so the application starts nothing
# by itself in the test environment.
config :ocpp_proxy, start_services: config_env() != :test
