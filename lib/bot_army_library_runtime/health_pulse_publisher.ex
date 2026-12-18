defmodule BotArmyLibraryRuntime.HealthPulsePublisher do
  @moduledoc """
  Periodic `system.health` heartbeat for bots without a bespoke pulse child.

  One shared child spec instead of a per-bot copy (the bridge_lite /
  sre PulsePublisher pattern, generalized):

      children = [
        ...,
        {BotArmyLibraryRuntime.HealthPulsePublisher,
         [app_name: :bot_army_graphify_cache, service: "graphify_cache"]}
      ]

  Options: `:app_name` (required), `:service`, `:interval_ms`, `:source` (envelope source;
  defaults to the app name, so pass it when the registry knows the bot by another name), and
  `:health_signal` — `"nominal"` (default), `"degraded"`, `"critical"`, or a zero-arity function
  or `{module, function, args}` evaluated on every pulse. A signal that raises reports
  `"degraded"`: a check that cannot run is not a nominal bot.

  Emits a `system.health` envelope (via `SynapseHealth.publish/1`) every
  interval so Synapse's ~90s staleness window is never crossed. Under
  :test the child should simply not be started (see the bots' `maybe_add`
  guard) — or started with a long interval, since publishes degrade
  gracefully to {:error, reason} without a NATS connection.
  """

  use GenServer
  require Logger

  alias BotArmyLibraryRuntime.SynapseHealth

  @default_interval_ms 30_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(opts) do
    app_name = Keyword.fetch!(opts, :app_name)
    service = Keyword.get(opts, :service, default_service(app_name))
    interval = Keyword.get(opts, :interval_ms, @default_interval_ms)
    schedule_pulse(interval)

    {:ok,
     %{
       app_name: app_name,
       service: service,
       source: Keyword.get(opts, :source, to_string(app_name)),
       health_signal: Keyword.get(opts, :health_signal, "nominal"),
       interval: interval,
       started_at: System.monotonic_time(:second)
     }}
  end

  @doc false
  def publish_opts(state) do
    [
      source: state.source,
      service: state.service,
      health_signal: resolve_signal(state.health_signal),
      version: app_version(state.app_name),
      uptime_seconds: System.monotonic_time(:second) - state.started_at
    ]
  end

  @doc false
  def resolve_signal(fun) when is_function(fun, 0), do: safely(fun)

  def resolve_signal({m, f, a}) when is_atom(m) and is_atom(f) and is_list(a),
    do: safely(fn -> apply(m, f, a) end)

  def resolve_signal(signal) when is_atom(signal) and not is_nil(signal),
    do: Atom.to_string(signal)

  def resolve_signal(signal) when is_binary(signal), do: signal
  def resolve_signal(_other), do: "degraded"

  defp safely(fun) do
    case fun.() do
      signal when is_binary(signal) or (is_atom(signal) and not is_nil(signal)) ->
        resolve_signal(signal)

      _other ->
        "degraded"
    end
  rescue
    _ -> "degraded"
  catch
    _, _ -> "degraded"
  end

  @impl true
  def handle_info(:pulse, state) do
    # SynapseHealth.publish/1 takes a KEYWORD LIST (is_list guard) — maps
    # raise FunctionClauseError (bridge_lite's PulsePublisher passed a map
    # and crash-looped on every pulse until 2026-09-09).
    SynapseHealth.publish(publish_opts(state))

    schedule_pulse(state.interval)
    {:noreply, state}
  rescue
    error ->
      Logger.warning("[HealthPulsePublisher] pulse failed: #{Exception.message(error)}")
      schedule_pulse(state.interval)
      {:noreply, state}
  end

  defp default_service(app_name) do
    app_name
    |> to_string()
    |> String.trim_leading("bot_army_")
    |> String.replace_trailing("_bot", "")
  end

  defp app_version(app_name) do
    case Application.spec(app_name, :vsn) do
      nil -> "unknown"
      vsn when is_list(vsn) -> List.to_string(vsn)
      vsn -> to_string(vsn)
    end
  end

  defp schedule_pulse(interval) do
    Process.send_after(self(), :pulse, interval)
  end
end
