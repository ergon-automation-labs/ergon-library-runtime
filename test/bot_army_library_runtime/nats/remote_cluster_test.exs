defmodule BotArmyLibraryRuntime.NATS.RemoteClusterTest do
  use ExUnit.Case

  alias BotArmyLibraryRuntime.NATS.RemoteCluster

  @moduletag :nats

  # A cross-node link is the second way into a broker: `Connection`'s guard never
  # runs, because this path bypasses server resolution. The one call site that did
  # this by hand — bot_army_companion's PARA fallback — carried `port: 4222` as a
  # literal and closed with `Gnat.close/1`, a function that does not exist. So it
  # would have published to production from a test run, and crashed the caller
  # instead of reporting "PARA did not answer".
  #
  # These tests pin the three properties: a test run refuses :4222 without
  # connecting, the port comes from the caller, and every path closes the link.
  #
  # The transport runs inside a Task, so it reports to a registered name rather than
  # a process the test can send to. These tests are not async for that reason.

  @sink :remote_cluster_test_sink

  defmodule ReplyingTransport do
    @moduledoc false
    def start(settings), do: report({:start, settings}) && {:ok, :fake_conn}

    def request(_conn, subject, payload, opts) do
      report({:request, subject, payload, opts})
      {:ok, %{body: "{\"ok\":true}"}}
    end

    def stop(conn), do: report({:stop, conn}) && :ok

    defp report(event), do: send(:remote_cluster_test_sink, {:transport, event}) && true
  end

  defmodule TimingOutTransport do
    @moduledoc false
    def start(settings),
      do: send(:remote_cluster_test_sink, {:transport, {:start, settings}}) && {:ok, :fake_conn}

    def request(_c, _s, _p, _o), do: {:error, :timeout}
    def stop(conn), do: send(:remote_cluster_test_sink, {:transport, {:stop, conn}}) && :ok
  end

  defmodule RefusingTransport do
    @moduledoc false
    def start(_settings), do: {:error, :econnrefused}
    def request(_c, _s, _p, _o), do: {:error, :never}
    def stop(_c), do: :ok
  end

  defmodule ExplodingTransport do
    @moduledoc false
    def start(_settings), do: raise("boom")
    def request(_c, _s, _p, _o), do: {:error, :never}
    def stop(_c), do: :ok
  end

  defmodule UnclosableTransport do
    @moduledoc false
    def start(_settings), do: {:ok, :fake_conn}
    def request(_c, _s, _p, _o), do: {:ok, %{body: "kept"}}
    def stop(_c), do: exit(:noproc)
  end

  setup do
    Process.register(self(), @sink)

    on_exit(fn ->
      # The test process dies with the test; the name must not outlive it.
      if Process.whereis(@sink) == self(), do: Process.unregister(@sink)
    end)

    :ok
  end

  describe "in a test run" do
    test "refuses the fleet broker without opening a connection" do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :fleet_broker_in_test} =
                   RemoteCluster.request(
                     "100.90.128.89",
                     4222,
                     "para.fs.write",
                     "{}",
                     transport: ReplyingTransport
                   )
        end)

      refute_receive {:transport, _event}, 50
      assert log =~ "may not open a link to 100.90.128.89:4222"
      assert log =~ "allow_fleet_broker_in_test"
    end

    test "a port that is not the fleet's is asked as given" do
      assert {:ok, "{\"ok\":true}"} =
               RemoteCluster.request("100.90.128.89", 4223, "para.fs.write", "{}",
                 transport: ReplyingTransport
               )

      assert_received {:transport, {:start, %{host: "100.90.128.89", port: 4223}}}
      assert_received {:transport, {:request, "para.fs.write", "{}", _opts}}
      assert_received {:transport, {:stop, :fake_conn}}
    end

    test "the explicit escape hatch opens the fleet broker" do
      Application.put_env(:bot_army_library_runtime, :allow_fleet_broker_in_test, true)

      on_exit(fn ->
        Application.delete_env(:bot_army_library_runtime, :allow_fleet_broker_in_test)
      end)

      assert {:ok, "{\"ok\":true}"} =
               RemoteCluster.request("100.90.128.89", 4222, "para.fs.write", "{}",
                 transport: ReplyingTransport
               )

      assert_received {:transport, {:start, %{port: 4222}}}
    end
  end

  describe "the reply contract" do
    test "a reply arrives as the raw body; the caller decodes" do
      assert {:ok, "{\"ok\":true}"} =
               RemoteCluster.request("localhost", 4223, "para.fs.write", "{}",
                 transport: ReplyingTransport
               )
    end

    test "a timeout is an error, and the link is still closed" do
      assert {:error, :timeout} =
               RemoteCluster.request("localhost", 4223, "para.fs.write", "{}",
                 transport: TimingOutTransport
               )

      assert_received {:transport, {:stop, :fake_conn}}
    end

    test "a refused connection is reported, not raised" do
      assert {:error, :econnrefused} =
               RemoteCluster.request("localhost", 4223, "para.fs.write", "{}",
                 transport: RefusingTransport
               )
    end

    test "a starter that raises becomes an error the caller can print" do
      assert {:error, {:connect_exit, _reason}} =
               RemoteCluster.request("localhost", 4223, "para.fs.write", "{}",
                 transport: ExplodingTransport
               )
    end

    test "a link that will not close does not turn a good reply into an error" do
      assert {:ok, "kept"} =
               RemoteCluster.request("localhost", 4223, "para.fs.write", "{}",
                 transport: UnclosableTransport
               )
    end
  end
end
