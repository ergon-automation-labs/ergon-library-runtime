defmodule BotArmyLibraryRuntime.LeaderElectionLeaseHealthTest do
  @moduledoc """
  A health door may only report what it measured — so the election measures its own
  lease reads, and this file asserts it says so.

  Measured on air 2026-12-10: `$KV.LEADER_ELECTION.gtd` held a single space (a probe
  that meant to read it), `lease_read/1` could not decode it, every renewal was
  rejected `wrong last sequence: 2409950` for fourteen minutes, gtd served none of its
  54 subjects — and every health door answered `healthy`. The read error was the one
  fact that explained the outage, and nothing reported it.
  """
  use ExUnit.Case, async: false
  @moduletag :core

  alias BotArmyLibraryRuntime.LeaderElection

  # Same harness as leader_election_test.exs: a real ephemeral broker, a real Gnat
  # conn, real JetStream CAS. The health fields are only meaningful against a store
  # that can actually reject a write.
  defmodule TestConnServer do
    use GenServer
    def start_link(gnat), do: GenServer.start_link(__MODULE__, gnat)
    @impl true
    def init(gnat), do: {:ok, gnat}
    @impl true
    def handle_call(:get_connection, _from, gnat), do: {:reply, {:ok, gnat}, gnat}
  end

  def noop_callback(_role), do: :ok

  describe "lease_health/1 (pure)" do
    test "no KV lease means nothing to measure, and it says which mode" do
      assert %{verdict: :not_applicable, reason: "mode: nil"} =
               LeaderElection.lease_health(%{mode: nil})

      assert %{verdict: :not_applicable} =
               LeaderElection.lease_health(%{mode: :heartbeat, renew_failures: 99})
    end

    test "a clean lease is ok and names the counter it read" do
      state = %{mode: :kv, renew_failures: 0, lease_last_read_error: nil}

      assert %{verdict: :ok, reason: "renew_failures: 0"} = LeaderElection.lease_health(state)
    end

    test "a failing renewal is degraded and names the count" do
      state = %{mode: :kv, renew_failures: 3, lease_last_read_error: nil}

      assert %{verdict: :degraded, reason: "renew_failures: 3"} =
               LeaderElection.lease_health(state)
    end

    test "an unreadable record is degraded, and the read error outranks the counter" do
      # Both fields fired during the outage. The read error is the cause; the counter
      # is the symptom, so the reason must name the cause.
      state = %{mode: :kv, renew_failures: 78, lease_last_read_error: "corrupt_lease"}

      assert %{verdict: :degraded, reason: reason} = LeaderElection.lease_health(state)
      assert reason =~ "lease_last_read_error: corrupt_lease"
    end
  end

  describe "KV lease mode (integration)" do
    setup do
      case BotArmyLibraryRuntime.TestHelpers.start_test_nats(js: true) do
        {:ok, {_pid, port}} ->
          on_exit(fn -> System.cmd("pkill", ["-f", "nats-server.*#{port}"]) end)
          {:ok, port: port}

        {:error, reason} ->
          {:skip, "local nats-server unavailable: #{inspect(reason)}"}
      end
    end

    defp start_shared_conn(port) do
      {:ok, gnat} = Gnat.start_link(%{host: "localhost", port: port})
      {:ok, conn_server} = TestConnServer.start_link(gnat)

      on_exit(fn ->
        if Process.alive?(conn_server), do: GenServer.stop(conn_server)
        if Process.alive?(gnat), do: GenServer.stop(gnat)
      end)

      {gnat, conn_server}
    end

    # `heal: false` in the corruption case below: this test is about what the door
    # REPORTS for an unreadable record, not about the repair (which has its own test,
    # `leader_election_heal_test.exs`). With healing on, the corrupt window is one tick.
    defp start_kv_election(conn_server, service, node_name, role \\ :primary, opts \\ []) do
      base = [
        service: service,
        name: :"#{service}_#{node_name}",
        node_name: node_name,
        default_role: role,
        on_role_change: {__MODULE__, :noop_callback, []},
        connection_server: conn_server,
        lease_ttl_ms: 300,
        lease_probe_ms: 100,
        acquire_jitter_max_ms: 25,
        heartbeat_timeout_ms: 150,
        check_interval_ms: 100
      ]

      {:ok, pid} = LeaderElection.start_link(base ++ opts)

      on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
      pid
    end

    defp status(pid), do: GenServer.call(pid, :get_status)

    # Overwrite the lease record out of band with bytes no JSON decoder accepts —
    # exactly what a stray `req` payload does to a KV subject.
    defp corrupt_lease(gnat, service, payload) do
      {:ok, _} = Gnat.request(gnat, "$KV.LEADER_ELECTION.#{service}", payload)
      :ok
    end

    test "a healthy primary names the holder it wrote; a standby names the one it read",
         %{port: port} do
      {_gnat, conn} = start_shared_conn(port)
      leader = start_kv_election(conn, "kv_health_ok", "nodeA", :primary)
      standby = start_kv_election(conn, "kv_health_ok", "nodeB", :standby)

      Process.sleep(600)
      a = status(leader)
      b = status(standby)

      assert a.is_leader
      assert a.lease_health == :ok
      assert a.lease.renew_failures == 0
      assert a.lease.holder == "nodeA"
      assert is_integer(a.lease.revision) and a.lease.revision > 0
      assert is_binary(a.lease.last_ok_at)
      assert a.lease.last_read_error == nil

      # A primary renews without reading, so it has no read timestamp yet. A standby
      # reads every tick, and what it read must be on the record.
      assert b.is_leader == false
      assert b.lease_health == :ok
      assert b.lease.holder == "nodeA"
      assert is_binary(b.lease.last_read_at), "last_read_at must be measured, not assumed"
      assert b.lease.last_read_error == nil
    end

    test "an unreadable record is reported, and does not demote a serving primary", %{port: port} do
      {gnat, conn} = start_shared_conn(port)
      pid = start_kv_election(conn, "kv_health_corrupt", "nodeA", :primary, heal: false)

      Process.sleep(400)
      assert %{is_leader: true, lease_health: :ok} = status(pid)

      :ok = corrupt_lease(gnat, "kv_health_corrupt", " ")

      Process.sleep(500)
      s = status(pid)

      # The report: the read failure is named, and health is not "ok".
      assert s.lease_health == :degraded

      assert s.lease_health_reason =~ "corrupt_lease",
             "reason was #{inspect(s.lease_health_reason)}"

      assert s.lease.last_read_error == "corrupt_lease"

      # The decision: still serving. An unreadable record is not a rival and must not
      # be able to turn a primary into silence (that is the 2026-12-10 outage).
      assert s.is_leader
    end
  end
end
