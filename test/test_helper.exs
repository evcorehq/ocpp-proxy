{:ok, _pid} = OcppProxy.Sessions.start_link([])

ExUnit.start(assert_receive_timeout: 2000)
