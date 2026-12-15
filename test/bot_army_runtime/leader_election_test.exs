defmodule BotArmyLibraryRuntime.LeaderElectionTest do
  use ExUnit.Case, async: false
  @moduletag :core

  alias BotArmyLibraryRuntime.LeaderElection

  defmodule RoleChangeSpy do
    def notify(agent, role), do: Agent.update(agent, fn history -> [role | history] end)
  end

  # A stand-in for NATS.Connection that hands out a real Gnat conn to an
  # ephemeral broker — lets the KV-lease tests run against genuine JetStream
  # CAS without touching the army Connection.
  defmodule TestConnServer do
    use GenServer

    def start_link(gnat) do
      GenServer.start_link(__MODULE__, gnat)
    end

    @impl true
    def init(gnat), do: {:ok, gnat}

    @impl true
    def handle_call(:get_connection, _from, gnat), do: {:reply, {:ok, gnat}, gnat}
  end

  setup do
    {:ok, agent} = Agent.start_link(fn -> [] end)
    %{agent: agent}
  end

  # Poll to a deadline. A test that asserts a timer fired must not also assert that the
  # scheduler ran it on time.
  defp eventually(fun, deadline_ms \\ 2_000, step_ms \\ 25) do
    Enum.reduce_while(1..div(deadline_ms, step_ms), false, fn _, _ ->
      if fun.() do
        {:halt, true}
      else
        Process.sleep(step_ms)
        {:cont, false}
      end
    end)
  end

  defp start_election(service, opts, agent) do
    default_opts = [
      service: service,
      node_name: "air",
      on_role_change: {RoleChangeSpy, :notify, [agent]},
      heartbeat_timeout_ms: 50,
      check_interval_ms: 20
    ]

    {:ok, pid} = LeaderElection.start_link(Keyword.merge(default_opts, opts))
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    pid
  end

  describe "role_from_env/1" do
    test "reads primary/standby, defaults to primary" do
      System.delete_env("TEST_LE_ROLE")
      assert LeaderElection.role_from_env("TEST_LE_ROLE") == :primary

      System.put_env("TEST_LE_ROLE", "standby")
      assert LeaderElection.role_from_env("TEST_LE_ROLE") == :standby

      System.put_env("TEST_LE_ROLE", "primary")
      assert LeaderElection.role_from_env("TEST_LE_ROLE") == :primary
      System.delete_env("TEST_LE_ROLE")
    end
  end

  describe "default_role: :primary" do
    test "re-announces the applied role after boot so a dropped first call is not the only one",
         %{agent: agent} do
      start_election("test_reannounce", [default_role: :primary, reannounce_ms: [40, 120]], agent)

      assert wait_until(fn -> Agent.get(agent, & &1) == [:primary] end, 1_000)

      # The consumer's process did not exist when that first cast went out, so
      # nobody heard it. Nothing else in the system would ever say "primary"
      # again until a real transition.
      Agent.update(agent, fn _ -> [] end)

      assert wait_until(fn -> :primary in Agent.get(agent, & &1) end, 1_000)
    end

    test "is leader immediately, no heartbeat wait", %{agent: agent} do
      start_election("test_primary", [default_role: :primary], agent)
      assert LeaderElection.leader?("test_primary") == true
      assert LeaderElection.get_status("test_primary").role == :primary
    end
  end

  describe "default_role: :standby" do
    test "is standby while it believes the peer is alive", %{agent: agent} do
      start_election("test_standby", [default_role: :standby], agent)
      assert LeaderElection.leader?("test_standby") == false
    end

    @tag :integration
    test "self-promotes to leader after the heartbeat timeout elapses", %{agent: agent} do
      start_election("test_standby_promote", [default_role: :standby], agent)
      assert LeaderElection.leader?("test_standby_promote") == false

      # heartbeat_timeout_ms: 50, check_interval_ms: 20 — plus hysteresis
      # (2 consecutive stale checks); give it plenty of ticks
      Process.sleep(250)

      assert LeaderElection.leader?("test_standby_promote") == true
      # initial startup announcement (:standby) then the promotion (:primary)
      assert Agent.get(agent, & &1) == [:primary, :standby]
    end
  end

  describe "force override" do
    test "pins the named node as leader regardless of default_role", %{agent: agent} do
      start_election("test_force", [default_role: :standby], agent)
      assert LeaderElection.leader?("test_force") == false

      send(
        :"Elixir.BotArmyLibraryRuntime.LeaderElection.test_force",
        {:msg, %{topic: "bot.test_force.leader.force", body: Jason.encode!(%{"node" => "air"})}}
      )

      # `role/1` reads a cache, so it carries no mailbox barrier: the `send` above is
      # not ordered against it. Poll instead (2026-12-11).
      assert eventually(fn -> LeaderElection.leader?("test_force") == true end)
      assert LeaderElection.get_status("test_force").forced_node == "air"
    end

    test "pins the peer as leader, forcing this node to standby", %{agent: agent} do
      start_election("test_force_standby", [default_role: :primary], agent)
      assert LeaderElection.leader?("test_force_standby") == true

      send(
        :"Elixir.BotArmyLibraryRuntime.LeaderElection.test_force_standby",
        {:msg,
         %{topic: "bot.test_force_standby.leader.force", body: Jason.encode!(%{"node" => "mini"})}}
      )

      assert eventually(fn -> LeaderElection.leader?("test_force_standby") == false end)
    end

    test "clearing the override resumes default_role-driven logic", %{agent: agent} do
      start_election("test_force_clear", [default_role: :primary], agent)

      send(
        :"Elixir.BotArmyLibraryRuntime.LeaderElection.test_force_clear",
        {:msg,
         %{topic: "bot.test_force_clear.leader.force", body: Jason.encode!(%{"node" => "mini"})}}
      )

      assert eventually(fn -> LeaderElection.leader?("test_force_clear") == false end)

      send(
        :"Elixir.BotArmyLibraryRuntime.LeaderElection.test_force_clear",
        {:msg,
         %{topic: "bot.test_force_clear.leader.force", body: Jason.encode!(%{"node" => nil})}}
      )

      assert eventually(fn -> LeaderElection.leader?("test_force_clear") == true end)
    end

    test "force override expires after force_ttl_ms", %{agent: agent} do
      # Long heartbeat window so the standby doesn't self-promote via its own
      # hysteresis while the force TTL elapses
      start_election(
        "test_force_ttl",
        [default_role: :standby, force_ttl_ms: 50, heartbeat_timeout_ms: 30_000],
        agent
      )

      assert LeaderElection.leader?("test_force_ttl") == false

      send(
        :"Elixir.BotArmyLibraryRuntime.LeaderElection.test_force_ttl",
        {:msg,
         %{topic: "bot.test_force_ttl.leader.force", body: Jason.encode!(%{"node" => "air"})}}
      )

      assert eventually(fn -> LeaderElection.leader?("test_force_ttl") == true end)

      # The override is bounded at 50ms. Assert the bound, not the timer's
      # punctuality: poll to a deadline instead of sleeping a fixed 250ms against a
      # 150ms timer (that version failed one run in five on a loaded machine).
      assert eventually(fn -> LeaderElection.leader?("test_force_ttl") == false end)
      assert LeaderElection.get_status("test_force_ttl").forced_node == nil
    end
  end

  describe "on_role_change" do
    test "fires only on actual transitions, not on every unrelated 20ms tick", %{agent: agent} do
      start_election("test_callback", [default_role: :standby], agent)

      # Poll to the promotion rather than sleeping a fixed 200ms and asking once.
      # The election promotes on a heartbeat deadline, so a loaded machine made this
      # fail one run in eight with `left: false` — the same defect the force_ttl test
      # below was already rewritten to avoid.
      assert eventually(fn -> LeaderElection.leader?("test_callback") == true end)
      # several ticks elapse at a 20ms interval; only the startup announcement
      # and the single real promotion should have fired the callback.
      assert Agent.get(agent, & &1) == [:primary, :standby]
    end

    test "retries a callback that raises, then keeps the applied role", %{agent: agent} do
      defmodule FlakySpy do
        def notify(nil, _role), do: raise("target not ready")
        def notify(_other, role) when role == :primary, do: :ok
        def notify(:ready, _role), do: :ok
      end

      opts = [
        service: "test_callback_retry",
        node_name: "air",
        default_role: :standby,
        on_role_change: {FlakySpy, :notify, [nil]},
        heartbeat_timeout_ms: 50,
        check_interval_ms: 20
      ]

      {:ok, pid} = LeaderElection.start_link(opts)
      on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

      # The standby announcement raised (arg nil); promotion will retry —
      # give retries (500ms backoff) time to play out, then flip the target
      Process.sleep(1_200)
      assert Process.alive?(pid)
      # The election process itself must not crash from callback failures
      assert LeaderElection.leader?("test_callback_retry") == true
    end
  end

  describe "lease decision helpers (pure)" do
    # Computed per call, not at compile time: as a module attribute this was a
    # time bomb — the .beam outlives the 45s freshness window, so a later run
    # read a "fresh" lease as expired and failed for no reason.
    defp fresh_lease do
      %{"holder" => "mini", "renewed_at" => DateTime.to_iso8601(DateTime.utc_now())}
    end

    defp state_for(node, ttl) do
      %{
        node_name: node,
        default_role: :primary,
        lease_ttl_ms: ttl
      }
    end

    test "fresh foreign lease -> wait" do
      assert LeaderElection.lease_decision(
               state_for("air", 45_000),
               fresh_lease(),
               System.system_time(:millisecond)
             ) ==
               :wait
    end

    test "expired foreign lease -> promote" do
      stale = %{
        "holder" => "mini",
        "renewed_at" =>
          DateTime.utc_now() |> DateTime.add(-60_000, :millisecond) |> DateTime.to_iso8601()
      }

      assert LeaderElection.lease_decision(
               state_for("air", 45_000),
               stale,
               System.system_time(:millisecond)
             ) ==
               :promote
    end

    test "missing lease -> promote (CAS arbitrates)" do
      assert LeaderElection.lease_decision(
               state_for("air", 45_000),
               nil,
               System.system_time(:millisecond)
             ) ==
               :promote
    end

    test "own lease -> renew" do
      assert LeaderElection.lease_decision(
               state_for("mini", 45_000),
               fresh_lease(),
               System.system_time(:millisecond)
             ) ==
               :renew
    end

    test "unparseable renewed_at counts as stale" do
      bad = %{"holder" => "mini", "renewed_at" => "not-a-timestamp"}

      assert LeaderElection.lease_fresh?(bad, System.system_time(:millisecond), 45_000) == false
    end
  end

  # ───────────────────────────────────────────────────────────────────────────
  # KV lease integration: real ephemeral JetStream broker, real CAS.
  # Skips gracefully when nats-server isn't installed (hermetic default).
  # ───────────────────────────────────────────────────────────────────────────
  describe "KV lease mode (integration)" do
    setup do
      case BotArmyLibraryRuntime.TestHelpers.start_test_nats(js: true) do
        {:ok, {_pid, port}} ->
          on_exit(fn ->
            System.cmd("pkill", ["-f", "nats-server.*#{port}"])
          end)

          {:ok, port: port}

        {:error, reason} ->
          {:skip, "local nats-server unavailable: #{inspect(reason)}"}
      end
    end

    # Gnat.start_link/1 registers globally as :Gnat — one conn per VM. All
    # election nodes in a test share it (multiple subs/requests per conn are
    # fine), and lease_record inspects the same conn.
    defp start_shared_conn(port) do
      {:ok, gnat} = Gnat.start_link(%{host: "localhost", port: port})
      {:ok, conn_server} = TestConnServer.start_link(gnat)

      on_exit(fn ->
        if Process.alive?(conn_server), do: GenServer.stop(conn_server)
        if Process.alive?(gnat), do: GenServer.stop(gnat)
      end)

      {gnat, conn_server}
    end

    defp start_kv_election(conn_server, service, node_name, role, extra \\ []) do
      opts =
        [
          service: service,
          # Several candidates for one service share this VM in tests, so skip
          # the per-service name registration (production default is named).
          name: nil,
          node_name: node_name,
          default_role: role,
          on_role_change: {__MODULE__, :noop_callback, []},
          connection_server: conn_server,
          name: :"#{service}_#{node_name}",
          lease_ttl_ms: 300,
          lease_probe_ms: 100,
          # Standbys wait a random 1..N ms before CAS-acquiring; shrink it so
          # failover assertions don't race the jitter ceiling.
          acquire_jitter_max_ms: 25,
          heartbeat_timeout_ms: 150,
          check_interval_ms: 100
        ]
        |> Keyword.merge(extra)

      {:ok, pid} = LeaderElection.start_link(opts)
      on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

      pid
    end

    def noop_callback(_role), do: :ok

    defp lease_record(gnat, service) do
      case Gnat.Jetstream.API.Stream.get_message(gnat, "KV_LEADER_ELECTION", %{
             last_by_subj: "$KV.LEADER_ELECTION.#{service}"
           }) do
        {:ok, msg} -> Jason.decode!(msg.data)
        {:error, reason} -> flunk("lease read failed: #{inspect(reason)}")
      end
    end

    test "primary-biased node acquires the lease; standby waits", %{port: port} do
      {gnat, conn} = start_shared_conn(port)
      pid_a = start_kv_election(conn, "kv_acquire", "nodeA", :primary)
      pid_b = start_kv_election(conn, "kv_acquire", "nodeB", :standby)
      Process.sleep(600)

      assert %{is_leader: true, mode: :kv} = GenServer.call(pid_a, :get_status)
      assert %{is_leader: false} = GenServer.call(pid_b, :get_status)
      assert %{lease_revision: rev} = GenServer.call(pid_a, :get_status)
      assert is_integer(rev) and rev > 0

      # Exactly one holder — verify via the lease record itself
      assert %{"holder" => "nodeA"} = lease_record(gnat, "kv_acquire")
    end

    test "two primaries race: CAS ensures exactly one winner", %{port: port} do
      {gnat, conn} = start_shared_conn(port)
      pid_a = start_kv_election(conn, "kv_race", "nodeA", :primary)
      pid_c = start_kv_election(conn, "kv_race", "nodeC", :primary)
      Process.sleep(800)

      leaders =
        [pid_a, pid_c]
        |> Enum.map(&GenServer.call(&1, :get_status))
        |> Enum.filter(& &1.is_leader)

      assert length(leaders) == 1

      %{"holder" => holder} = lease_record(gnat, "kv_race")
      assert holder in ["nodeA", "nodeC"]

      # The winner holds the fencing revision
      winner = if holder == "nodeA", do: pid_a, else: pid_c
      assert %{lease_revision: rev} = GenServer.call(winner, :get_status)
      assert is_integer(rev) and rev > 0
    end

    # Append a lease record out of band, the way an older-runtime writer (or a
    # write this node never saw) advances the store's last sequence.
    defp advance_lease(gnat, service, holder) do
      payload =
        Jason.encode!(%{
          "holder" => holder,
          "service" => service,
          "renewed_at" => DateTime.to_iso8601(DateTime.utc_now()),
          "expires_at" =>
            DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), 1_000, :millisecond))
        })

      case Gnat.request(gnat, "$KV.LEADER_ELECTION.#{service}", payload) do
        {:ok, %{body: body}} -> Jason.decode!(body)["seq"]
        {:ok, body} when is_binary(body) -> Jason.decode!(body)["seq"]
      end
    end

    test "a leader whose CAS revision went stale adopts the store's sequence instead of
            renewing with it forever (2026-10-19 live: 'wrong last sequence' every tick)",
         %{port: port} do
      {gnat, conn} = start_shared_conn(port)
      pid = start_kv_election(conn, "kv_resync", "nodeA", :primary)
      Process.sleep(600)

      assert %{is_leader: true, lease_revision: rev1} = GenServer.call(pid, :get_status)
      assert is_integer(rev1) and rev1 > 0

      # The store's sequence moves past the revision this node believes it holds,
      # but the record still names us: we are not dispossessed, our CAS is stale.
      observed = advance_lease(gnat, "kv_resync", "nodeA")
      assert observed > rev1

      Process.sleep(600)

      status = GenServer.call(pid, :get_status)
      assert status.is_leader

      # The heal is what matters, not its cadence: the next renew after the
      # rejection must CAS against the sequence the store actually holds.
      assert wait_until(
               fn -> GenServer.call(pid, :get_status).lease_revision >= observed end,
               3_000
             )

      # And renewals work again: the record keeps being rewritten, past the
      # sequence the out-of-band write left behind.
      assert wait_until(fn -> lease_seq(gnat, "kv_resync") > observed end, 3_000)
      assert %{"holder" => "nodeA"} = lease_record(gnat, "kv_resync")
    end

    defp wait_until(fun, timeout_ms) do
      deadline = System.monotonic_time(:millisecond) + timeout_ms
      do_wait_until(fun, deadline)
    end

    defp do_wait_until(fun, deadline) do
      cond do
        fun.() ->
          true

        System.monotonic_time(:millisecond) >= deadline ->
          false

        true ->
          Process.sleep(50)
          do_wait_until(fun, deadline)
      end
    end

    defp lease_seq(gnat, service) do
      {:ok, msg} =
        Gnat.Jetstream.API.Stream.get_message(gnat, "KV_LEADER_ELECTION", %{
          last_by_subj: "$KV.LEADER_ELECTION.#{service}"
        })

      msg.seq
    end

    test "failover: standby promotes after primary dies (lease + heartbeat expire)", %{port: port} do
      {gnat, conn} = start_shared_conn(port)
      pid_a = start_kv_election(conn, "kv_failover", "nodeA", :primary)
      pid_b = start_kv_election(conn, "kv_failover", "nodeB", :standby)
      Process.sleep(600)

      assert %{is_leader: true} = GenServer.call(pid_a, :get_status)

      # Primary dies — lease goes stale (300ms) and heartbeats stop (150ms)
      GenServer.stop(pid_a)
      Process.sleep(1_400)

      # The standby (nodeB) should now hold the lease
      assert %{"holder" => "nodeB"} = lease_record(gnat, "kv_failover")
      assert %{is_leader: true, mode: :kv} = GenServer.call(pid_b, :get_status)
    end
  end
end
