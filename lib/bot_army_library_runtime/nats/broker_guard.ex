defmodule BotArmyLibraryRuntime.NATS.BrokerGuard do
  @moduledoc """
  The fleet's broker is not a test fixture's peer.

    `:4222` is production: every bot, every door, every outcome. A test run that
  connects there does not fail loudly — it publishes, the recorder stores it, and
  the census counts a fixture as a day of work. That happened on 2026-12-15: 46
  fabricated outcomes (`workout_log_invalid` 22, `chore_create_invalid` 6, terrain
  session failures 4+4, fitness persistence failures 2+2) from a `make test-all`
  run in a shell that exported `NATS_PORT=4222`.

  This module holds the one rule that keeps it from happening again, so that the
  two places which open connections — `Connection` for a bot's own link and
  `RemoteCluster` for a cross-node one — ask the same question instead of each
  keeping its own answer.

  * **Ask the runtime, not the build.** `test_run?/0` is
    `Code.ensure_loaded?(Mix) and Mix.env() == :test`, evaluated when the
    connection starts. A release has no Mix and cannot answer `:test`; a suite
    always can. A compile-time attribute was silently `:prod` in a dependency
    built under `MIX_ENV=test`, so the guard compiled in and never fired.
  * **The escape hatch is explicit and named.**
    `config :bot_army_library_runtime, allow_fleet_broker_in_test: true`.
  """

  require Logger

  @fleet_port 4222
  @test_servers [{"localhost", 4223}]
  @allow_key :allow_fleet_broker_in_test

  @doc "The port that means production. Never a test's broker."
  def fleet_port, do: @fleet_port

  @doc "What a connection uses when it refuses the fleet broker: the idle dev broker."
  def test_servers, do: @test_servers

  @doc "True when this process was started by `mix test`."
  def test_run? do
    Code.ensure_loaded?(Mix) and Mix.env() == :test
  end

  @doc "True when the explicit escape hatch is set."
  def allowed? do
    Application.get_env(:bot_army_library_runtime, @allow_key, false) == true
  end

  @doc "True when `servers` names the fleet broker on any host."
  def names_fleet_broker?(servers) when is_list(servers) do
    Enum.any?(servers, fn
      {_host, port} -> port == @fleet_port
      %{port: port} -> port == @fleet_port
      _other -> false
    end)
  end

  @doc "The sentence that names the way out, so every refusal ends with the same offer."
  def escape_hatch_hint do
    "Pin the :test broker in config/test.exs, or set " <>
      "`config :bot_army_library_runtime, #{@allow_key}: true` to keep it."
  end

  @doc "True when this run may not use `servers` as given."
  def refuses?(servers) do
    test_run?() and names_fleet_broker?(servers) and not allowed?()
  end

  @doc """
  Send a connection that names the fleet broker to `test_servers/0` in a test run.

  `detail` is the sentence that explains the call site; it is logged with the
  rule so the operator can tell a bot's own link from a cross-node one.
  """
  def refuse(servers, detail) when is_list(servers) do
    if refuses?(servers) do
      Logger.warning(
        "[NATS] #{detail} at :#{@fleet_port} — using #{inspect(@test_servers)} instead. " <>
          "An exported NATS_PORT reached this test run; a test that publishes writes " <>
          "fabricated outcomes. " <> escape_hatch_hint()
      )

      @test_servers
    else
      servers
    end
  end
end
