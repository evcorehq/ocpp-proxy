[
  # Dialyzer infers from the code of mint_web_socket that WebSocket.new/4 only
  # returns errors. Its own type specification and our tests say otherwise.
  {"lib/ocpp_proxy/upstream.ex", :pattern_match},
  {"test/support/fake_station.ex", :pattern_match}
]
