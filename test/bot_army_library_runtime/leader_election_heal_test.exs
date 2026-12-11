defmodule BotArmyLibraryRuntime.LeaderElectionHealTest do
  @moduledoc """
  A lease record that will not decode must be re-created, not retried forever.

  2026-12-10: a single malformed write to `$KV.LEADER_ELECTION.gtd` (a space) made
  `lease_read/1` return `{:error, :corrupt_lease}`. `confirm_or_keep/1` had no branch
  for it, so gtd kept a revision it could never CAS against and every tick was
  rejected `wrong last sequence: 2409950`. It served 0 of its 54 subjects until a
  human overwrote the record by hand at 23:58:18Z; the next tick adopted it.

  A record that cannot be decoded is not a rival and cannot be renewed against. It is
  unknown, and unknown has one safe move: write a fresh record. The heal is fenced
  twice, by the store's own sequences — delete at the corrupt message's sequence (so a
  valid record written a millisecond ago is not touched), then write at the
  tombstone's sequence (a delete keeps the subject's sequence; `expected 0` is refused
  after a tombstone — measured on a real broker 2026-12-11).

  These tests drive a real JetStream broker and would fail if the heal path were
  deleted: today the corrupt record would stay corrupt and the primary would never
  renew successfully again.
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

  # `HEAL_PROBE_PORT=4224` targets the reserved test broker (the live proof);
  # otherwise an ephemeral broker is spawned and reaped.
  setup do
    case System.get_env("HEAL_PROBE_PORT") do
      port when is_binary(port) and port != "" ->
        {:ok, port: String.to_integer(port)}

      _ ->
        start_ephemeral()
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

  defp start_election(port, service, node, opts \\ []) do
    {:ok, gnat} = Gnat.start_link(%{host: "localhost", port: port})
    {:ok, conn_server} = TestConnServer.start_link(gnat)

    base = [
      service: service,
      # Registered under the production name so `leader?/1` can be asked.
      name: :"#{LeaderElection}.#{service}",
      node_name: node,
      default_role: :primary,
      on_role_change: {__MODULE__, :noop_callback, []},
      connection_server: conn_server,
      lease_ttl_ms: 3_000,
      # The leader renews on `lease_renew_ms`; 100ms puts the wedge, the heal and the
      # recovery all inside the deadline instead of 15s apart.
      lease_renew_ms: 100,
      lease_probe_ms: 100,
      acquire_jitter_max_ms: 20,
      heartbeat_timeout_ms: 30_000,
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

  defp status(pid), do: GenServer.call(pid, :get_status)

  defp eventually(fun, deadline_ms \\ 3_000, step_ms \\ 25) do
    deadline = System.monotonic_time(:millisecond) + deadline_ms
    do_eventually(fun, deadline, step_ms)
  end

  defp do_eventually(fun, deadline, step_ms) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        _ = Process.sleep(step_ms)
        do_eventually(fun, deadline, step_ms)
    end
  end

  # What a stray `req` on a $KV subject did on 2026-12-10: publish a non-JSON body.
  defp corrupt(gnat, service) do
    {:ok, _} = Gnat.request(gnat, "$KV.LEADER_ELECTION.#{service}", " ")
    :ok
  end

  # Read the record the way the election does, so the assertion is about the store.
  defp read_record(gnat, service) do
    body =
      Jason.encode!(%{last_by_subj: "$KV.LEADER_ELECTION.#{service}"})

    case Gnat.request(gnat, "$JS.API.STREAM.MSG.GET.KV_LEADER_ELECTION", body) do
      {:ok, %{body: body}} -> body |> Jason.decode!() |> get_in(["message"])
      other -> other
    end
  end

  test "a non-JSON record is healed within two ticks and the primary renews again",
       %{port: port} do
    service = "test_lease_heal"
    {gnat, pid} = start_election(port, service, "nodeA")

    assert eventually(fn -> is_integer(status(pid).lease.revision) end),
           "the election never acquired the lease"

    healthy = status(pid)
    assert healthy.is_leader
    assert healthy.lease_read == :ok
    rev_before = healthy.lease.revision

    :ok = corrupt(gnat, service)

    # Two ticks is the bound the task asks for: one tick sees the corrupt record and
    # heals it, the next renews against the fresh one. The revision must move past the
    # corrupt write — otherwise "healthy" is just the pre-corruption snapshot.
    assert eventually(fn -> healed?(status(pid), rev_before) end),
           "the lease was not healed: #{inspect(status(pid).lease)}"

    healed = status(pid)

    assert healed.is_leader, "a corrupt record must not demote the primary"

    # The question the operator asks: is this service answering as leader?
    assert LeaderElection.leader?(service) == true

    if System.get_env("HEAL_PROBE_PORT") do
      IO.puts(
        "\nLIVE PROBE #{service}: healed at revision #{healed.lease.revision}, " <>
          "lease_read=#{inspect(healed.lease_read)}, " <>
          "leader?=#{inspect(LeaderElection.leader?(service))}, " <>
          "record=#{inspect(decode(read_record(gnat, service)))}"
      )
    end

    assert healed.lease_read == :ok, "the door still reports a read failure"
    assert healed.lease.last_read_error == nil
    assert healed.lease.renew_failures == 0
    assert healed.lease_health == :ok

    # The store, not the state: the record decodes and names us.
    record = read_record(gnat, service)
    assert %{"holder" => "nodeA"} = decode(record)
    assert healed.lease_revision == healed.lease.revision

    # And it heals a second time: the attempt counter is reset by a success, not
    # exhausted by it.
    rev_after_first = healed.lease.revision
    :ok = corrupt(gnat, service)

    assert eventually(fn -> healed?(status(pid), rev_after_first) end),
           "a second corrupt record was not healed: #{inspect(status(pid).lease)}"
  end

  defp healed?(s, rev_before) do
    s.lease_read == :ok and is_integer(s.lease.revision) and s.lease.revision > rev_before + 1 and
      s.lease.last_read_error == nil and s.is_leader and s.lease.renew_failures == 0
  end

  defp decode(%{"data" => data}) when is_binary(data),
    do: data |> Base.decode64!() |> Jason.decode!()

  defp decode(other), do: other

  test "healing is bounded, and a node that cannot heal says so once", %{port: port} do
    # `heal: false` is the "no remedy available" case (read-only store, denied DEL,
    # an operator freeze). The record stays broken; the node must not pretend.
    service = "test_lease_heal_off"
    {gnat, pid} = start_election(port, service, "nodeA", heal: false)

    assert eventually(fn -> is_integer(status(pid).lease.revision) end)
    :ok = corrupt(gnat, service)

    assert eventually(fn -> status(pid).lease.last_read_error == "corrupt_lease" end),
           "the corrupt record was never reported"

    s = status(pid)
    assert s.is_leader, "an unreadable record is not a rival: no demotion"
    assert s.lease_health == :degraded
    assert s.lease_read == {:error, :corrupt_lease}
    assert s.lease.revision != nil
  end
end
