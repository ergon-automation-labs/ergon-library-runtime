defmodule BotArmyLibraryRuntime.Health.ResponderLeaseTest do
  @moduledoc """
  The bot health door must repeat the lease measurement, not form its own opinion.

  `bot.gtd.health` answered `healthy` on 2026-12-10 for the fourteen minutes gtd held an
  undecodable lease record and served nothing. `LeaderElection.lease_health/1` measures the
  read; `Responder.lease_status/1` repeats it, and the health payload gains
  `degraded_by` naming the field so a caller learns *what* is wrong.
  """
  use ExUnit.Case, async: false
  @moduletag :core

  alias BotArmyLibraryRuntime.Health.Responder
  alias BotArmyLibraryRuntime.LeaderElection

  defmodule TestConnServer do
    use GenServer
    def start_link(gnat), do: GenServer.start_link(__MODULE__, gnat)
    @impl true
    def init(gnat), do: {:ok, gnat}
    @impl true
    def handle_call(:get_connection, _from, gnat), do: {:reply, {:ok, gnat}, gnat}
  end

  def noop_callback(_role), do: :ok

  describe "lease_status/1 without a lease" do
    test "a bot with no lease configured has nothing to report" do
      assert Responder.lease_status(%{lease_service: nil}) == :skip
    end

    test "a configured lease with no election process is not a false alarm" do
      # The election is a supervised child: if it is missing, `get_status/1` catches the
      # exit and answers a status without lease fields. That is "no measurement", and
      # inventing a verdict from it is how a health door starts lying.
      assert Responder.lease_status(%{lease_service: "responder_lease_absent"}) == :ok
    end
  end

  describe "lease_status/1 with a real election (integration)" do
    setup do
      case BotArmyLibraryRuntime.TestHelpers.start_test_nats(js: true) do
        {:ok, {_pid, port}} ->
          on_exit(fn -> System.cmd("pkill", ["-f", "nats-server.*#{port}"]) end)
          {:ok, port: port}

        {:error, reason} ->
          {:skip, "local nats-server unavailable: #{inspect(reason)}"}
      end
    end

    defp start_election(port, service, opts \\ []) do
      {:ok, gnat} = Gnat.start_link(%{host: "localhost", port: port})
      {:ok, conn_server} = TestConnServer.start_link(gnat)

      base = [
        # No `:name` override: the health door looks the election up by the
        # registered production name, so the test must register the same one.
        service: service,
        node_name: "air",
        default_role: :primary,
        on_role_change: {__MODULE__, :noop_callback, []},
        connection_server: conn_server,
        lease_ttl_ms: 300,
        lease_probe_ms: 100,
        acquire_jitter_max_ms: 25,
        heartbeat_timeout_ms: 150,
        check_interval_ms: 100
      ]

      {:ok, pid} = LeaderElection.start_link(base ++ opts)

      on_exit(fn ->
        if Process.alive?(pid), do: GenServer.stop(pid)
        if Process.alive?(conn_server), do: GenServer.stop(conn_server)
        if Process.alive?(gnat), do: GenServer.stop(gnat)
      end)

      {gnat, pid}
    end

    test "a healthy lease reports ok", %{port: port} do
      {_gnat, _pid} = start_election(port, "responder_lease_ok")
      Process.sleep(400)

      assert Responder.lease_status(%{lease_service: "responder_lease_ok"}) == :ok
    end

    @tag :capture_log
    test "an undecodable lease reports degraded and names the read", %{port: port} do
      # `heal: false`: with healing on the corrupt window lasts one tick and the door
      # would (correctly) be back to :ok. This test is about the report.
      {gnat, _pid} = start_election(port, "responder_lease_corrupt", heal: false)
      Process.sleep(400)
      assert Responder.lease_status(%{lease_service: "responder_lease_corrupt"}) == :ok

      {:ok, _} = Gnat.request(gnat, "$KV.LEADER_ELECTION.responder_lease_corrupt", " ")
      Process.sleep(500)

      assert {:degraded, reason} =
               Responder.lease_status(%{lease_service: "responder_lease_corrupt"})

      assert reason =~ "lease_last_read_error"
      assert reason =~ "corrupt_lease"
    end
  end
end
