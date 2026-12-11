defmodule BotArmyLibraryRuntime.LeaderElectionWedgeTest do
  @moduledoc """
  Three consecutive rejections behind the same store sequence must page somebody.

  Measured 2026-12-10: gtd logged `lease renew failed … wrong last sequence: 2409950`
  every eleven seconds for fourteen minutes, served none of its 54 subjects, and no
  notification was emitted anywhere. The wedge was found because a human asked why GTD
  was quiet. A repeated identical CAS rejection is the least ambiguous "this node is
  stuck" signal the fleet produces, so it must produce a page — one per wedge, naming
  the four facts I reconstructed by hand: the service, the sequence it is stuck behind,
  the revision it believes it holds, and when it last renewed.

  Driver: the record is overwritten out of band with bytes no decoder accepts, which is
  the real 2026-12-10 mechanism. Pages travel over a real broker: `publish:` is a
  transport seam (same shape as `connection_server:`), so the subscriber here receives
  exactly the payload production would publish on the army bus.
  """
  use ExUnit.Case, async: false
  @moduletag :core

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

  # `WEDGE_PROBE_PORT=4224` targets an already-running broker (the reserved test
  # broker) instead of spawning an ephemeral one — that is how the live proof runs.
  setup do
    case probe_port() do
      {:ok, port} ->
        # An externally-owned broker (the reserved 4224 test broker) is not ours to
        # kill; only a server this test spawned is reaped.
        {:ok, port: port}

      :ephemeral ->
        start_ephemeral()
    end
  end

  defp probe_port do
    case System.get_env("WEDGE_PROBE_PORT") do
      nil -> :ephemeral
      "" -> :ephemeral
      s -> {:ok, String.to_integer(s)}
    end
  end

  defp start_ephemeral do
    case BotArmyLibraryRuntime.TestHelpers.start_test_nats(js: true) do
      {:ok, {_pid, port}} ->
        on_exit(fn -> System.cmd("pkill", ["-f", "nats-server.*#{port}"]) end)
        {:ok, port: port}

      {:error, reason} ->
        {:skip, "local nats-server unavailable: #{inspect(reason)}"}
    end
  end

  # Every publish the election makes goes through this: a real NATS publish on the
  # test broker, and a copy to the test process so it can be counted.
  defp recording_publish(gnat) do
    me = self()

    fn subject, payload ->
      send(me, {:published, subject, payload})
      Gnat.pub(gnat, subject, Jason.encode!(payload))
    end
  end

  defp start_election(port, service, publish) do
    {:ok, gnat} = Gnat.start_link(%{host: "localhost", port: port})
    {:ok, conn_server} = TestConnServer.start_link(gnat)

    {:ok, pid} =
      LeaderElection.start_link(
        service: service,
        name: nil,
        node_name: "air",
        default_role: :primary,
        on_role_change: {__MODULE__, :noop_callback, []},
        connection_server: conn_server,
        publish: publish,
        # The alarm must fire whether or not a remedy exists: here the record stays
        # broken on purpose, which is the "cannot heal" case (read-only store,
        # denied DEL, operator freeze).
        heal: false,
        lease_ttl_ms: 3_000,
        # Renew every 100ms: three rejections arrive in ~300ms instead of 33s.
        lease_probe_ms: 100,
        acquire_jitter_max_ms: 20,
        heartbeat_timeout_ms: 30_000,
        check_interval_ms: 100
      )

    on_exit(fn ->
      if Process.alive?(pid), do: GenServer.stop(pid)
      if Process.alive?(conn_server), do: GenServer.stop(conn_server)
      if Process.alive?(gnat), do: GenServer.stop(gnat)
    end)

    {gnat, pid}
  end

  defp status(pid), do: GenServer.call(pid, :get_status)

  defp await(fun, deadline_ms \\ 2_000, step_ms \\ 25) do
    deadline = System.monotonic_time(:millisecond) + deadline_ms
    do_await(fun, deadline, step_ms)
  end

  defp do_await(fun, deadline, step_ms) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        _ = Process.sleep(step_ms)
        do_await(fun, deadline, step_ms)
    end
  end

  # Collect every publish the election makes during `window_ms` — nothing is
  # discarded, so a test can ask about two subjects from one window.
  defp collect(window_ms) do
    do_collect(System.monotonic_time(:millisecond) + window_ms, [])
  end

  defp do_collect(deadline, acc) do
    if System.monotonic_time(:millisecond) >= deadline do
      Enum.reverse(acc)
    else
      receive do
        {:published, subject, payload} -> do_collect(deadline, [{subject, payload} | acc])
      after
        50 -> do_collect(deadline, acc)
      end
    end
  end

  defp pages(published, subject), do: for({^subject, payload} <- published, do: payload)

  # A KV delete is a publish with KV-Operation: DEL. Best effort: the key is a
  # throwaway and an unwritten one does not matter.
  defp delete_key(gnat, service) do
    Gnat.request(gnat, "$KV.LEADER_ELECTION.#{service}", "", headers: [{"KV-Operation", "DEL"}])
    :ok
  end

  defp corruption(gnat, service) do
    {:ok, _} = Gnat.request(gnat, "$KV.LEADER_ELECTION.#{service}", " ")
    :ok
  end

  # Repair: a valid record naming us, fresh. The next renewal then succeeds, which is
  # what "a successful renewal clears the wedge" needs in order to happen.
  defp repair(gnat, service, node) do
    payload =
      Jason.encode!(%{
        "holder" => node,
        "service" => service,
        "renewed_at" => DateTime.to_iso8601(DateTime.utc_now()),
        "expires_at" =>
          DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), 30_000, :millisecond))
      })

    {:ok, _} = Gnat.request(gnat, "$KV.LEADER_ELECTION.#{service}", payload)
    :ok
  end

  test "3 rejections page once, 30 in one wedge stay one page, a success re-arms",
       %{port: port} do
    # A fresh key per run: a leftover record from an interrupted run (this test
    # deliberately corrupts one) would block the next run's acquisition, which is
    # task 7e3e137d's problem and not this test's.
    service = "wedge_probe_" <> Base.encode16(:crypto.strong_rand_bytes(3), case: :lower)
    {:ok, gnat} = Gnat.start_link(%{host: "localhost", port: port})
    publish = recording_publish(gnat)
    {elec_gnat, pid} = start_election(port, service, publish)

    # `is_leader` is true from init in heartbeat mode (default_role), before any lease
    # exists — the acquisition is what this test needs, and the revision is its proof.
    assert await(fn -> is_integer(status(pid).lease.revision) end, 3_000),
           "the probe never acquired the lease"

    seq_before = status(pid).lease.revision
    assert is_integer(seq_before)

    # ── the wedge ─────────────────────────────────────────────────────────────────
    :ok = corruption(elec_gnat, service)

    assert await(fn -> status(pid).lease.wedge_rejections >= 3 end, 3_000),
           "three rejections were never counted"

    published = collect(800)
    pages = pages(published, "notification.route.request")
    assert length(pages) == 1, "expected exactly one page, got #{length(pages)}"

    # One `bot.<service>.leader.wedged` per page, on the bus as well.
    assert length(pages(published, "bot.#{service}.leader.wedged")) == 1

    [page] = pages

    if System.get_env("WEDGE_PROBE_PORT") do
      IO.puts("\nLIVE PROBE notification.route.request <- " <> Jason.encode!(page, pretty: true))
    end

    assert page["urgency"] == "high"
    assert page["category"] == "infrastructure"
    assert page["title"] =~ service

    # The four facts, each on the page: service, stuck sequence, local revision,
    # last successful renewal.
    wedged = status(pid)

    assert page["stuck_sequence"] == wedged.lease.wedged_sequence,
           "the page names #{inspect(page["stuck_sequence"])} but the election is stuck " <>
             "behind #{inspect(wedged.lease.wedged_sequence)}"

    assert page["local_revision"] == wedged.lease.revision
    assert is_integer(page["stuck_sequence"])
    assert is_binary(page["last_ok_at"])
    assert page["rejections"] >= 3
    assert is_binary(page["text"])
    assert page["text"] =~ "behind store sequence"

    # ── thirty rejections in the same wedge: still one page ───────────────────────
    more = pages(collect(1_200), "notification.route.request")
    assert more == [], "the same wedge paged again: #{inspect(more)}"
    assert status(pid).lease.wedge_rejections > 3

    # ── a successful renewal clears the wedge ────────────────────────────────────
    :ok = repair(elec_gnat, service, "air")

    assert await(fn -> status(pid).lease.wedged_sequence == nil end, 3_000),
           "the wedge was not cleared by a successful renewal"

    cleared = status(pid)
    assert cleared.lease.wedge_rejections == 0
    assert cleared.is_leader

    # ── a second wedge pages again ───────────────────────────────────────────────
    :ok = corruption(elec_gnat, service)

    assert await(fn -> status(pid).lease.wedge_rejections >= 3 end, 3_000)
    second = collect(800)
    assert length(pages(second, "notification.route.request")) == 1

    # The second wedge pages on the bus too, exactly once.
    assert [again] = pages(second, "bot.#{service}.leader.wedged")
    assert again["wedge_since"] != nil

    # Leave the reserved test broker tidy.
    delete_key(elec_gnat, service)
  end
end
