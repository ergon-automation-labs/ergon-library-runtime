defmodule BotArmyLibraryRuntime.LeaderElectionRoleTest do
  @moduledoc """
  `role/1` must never queue behind lease I/O, and `:unknown` must not be `:standby`.

  2026-12-10T22:41Z: gtd held the leader lease and served none of its 54 subjects for
  fourteen minutes. `leader?/1` was a 5s `GenServer.call/3` into the process that was
  blocked in a lease read; every call timed out, the timeout was folded into `false`,
  and the consumer dutifully logged "STANDBY: subscribing to no GTD subjects" while
  the lease record named it as the primary.

  The fix is structural: the applied role is cached when it changes, and read from
  the cache. A wedged election can make the role stale; it cannot make the answer a
  lie about `:standby`.
  """
  use ExUnit.Case, async: false
  @moduletag :core

  alias BotArmyLibraryRuntime.LeaderElection

  # A stand-in for an election whose lease I/O is stuck: it answers `:leader?` only
  # after ten seconds, i.e. never within the old 5s timeout.
  defmodule StalledElection do
    use GenServer
    def start_link(name), do: GenServer.start_link(__MODULE__, :ok, name: name)
    @impl true
    def init(:ok), do: {:ok, :ok}
    @impl true
    def handle_call(:leader?, _from, state) do
      Process.sleep(10_000)
      {:reply, true, state}
    end
  end

  def noop_callback(_role), do: :ok

  test "nothing to ask is :unknown, not false, and it answers immediately" do
    service = "role_nobody_home_#{System.unique_integer([:positive])}"

    {micros, leader} = :timer.tc(fn -> LeaderElection.leader?(service) end)

    assert leader == :unknown
    assert LeaderElection.role(service) == :unknown
    # The old shape spent 5_000ms to answer `false`.
    assert micros < 100_000, "role lookup took #{div(micros, 1000)}ms"
  end

  test "a wedged election answers :unknown without blocking the caller" do
    service = "role_stalled_#{System.unique_integer([:positive])}"
    {:ok, pid} = StalledElection.start_link(:"#{LeaderElection}.#{service}")
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)

    {micros, leader} = :timer.tc(fn -> LeaderElection.leader?(service) end)

    assert leader == :unknown,
           "a stalled election must not be reported as a standby"

    assert micros < 100_000, "the lookup blocked for #{div(micros, 1000)}ms"
  end

  test "a live election reports its applied role, and a dead one reports :unknown" do
    service = "role_live_#{System.unique_integer([:positive])}"

    {:ok, pid} =
      LeaderElection.start_link(
        service: service,
        node_name: "air",
        default_role: :primary,
        on_role_change: {__MODULE__, :noop_callback, []},
        heartbeat_timeout_ms: 30_000,
        check_interval_ms: 100
      )

    assert LeaderElection.role(service) == :primary
    assert LeaderElection.leader?(service) == true

    GenServer.stop(pid)
    # `terminate/2` clears the cache; the pid check covers a kill.
    assert LeaderElection.role(service) == :unknown
    assert LeaderElection.leader?(service) == :unknown
  end

  test "a standby reports :standby, which is not :unknown" do
    service = "role_standby_#{System.unique_integer([:positive])}"

    {:ok, pid} =
      LeaderElection.start_link(
        service: service,
        node_name: "air",
        default_role: :standby,
        on_role_change: {__MODULE__, :noop_callback, []},
        heartbeat_timeout_ms: 30_000,
        check_interval_ms: 100
      )

    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)

    assert LeaderElection.role(service) == :standby
    assert LeaderElection.leader?(service) == false
  end
end
