defmodule BotArmyLibraryRuntime.SynapseHealth do
  @moduledoc """
  Publishes Synapse hydration `system.health` heartbeats.

  Synapse treats `system.health` as stale after about 90 seconds; bots should emit
  a heartbeat about every 30 seconds even when `bot.<service>.pulse` (or domain
  pulses) are much slower. See `docs/SYNAPSE_CONTEXT_HYDRATION_CONTRACT.md`.

  Each publish also upserts the latest row in the bot's `heartbeats` table when
  an Ecto repo is available (see `BotArmyLibraryRuntime.Heartbeat` and `BotArmyLibraryRuntime.Personality.Repo`).
  """

  alias BotArmyLibraryRuntime.NATS.Publisher
  alias BotArmyLibraryRuntime.Progress
  alias BotArmyLibraryRuntime.Tenant

  require Logger

  @doc """
  Wall-clock uptime in seconds for the running BEAM node (same semantics as `:erlang.statistics/1`).
  """
  def uptime_seconds do
    {ms, _} = :erlang.statistics(:wall_clock)
    div(ms, 1000)
  end

  @doc """
  Map legacy pulse `health_signal` strings to `system.health` payload `status`.
  """
  def signal_to_status(s) when is_atom(s), do: s |> Atom.to_string() |> signal_to_status()

  def signal_to_status("nominal"), do: "healthy"
  def signal_to_status("degraded"), do: "degraded"
  def signal_to_status("critical"), do: "unhealthy"
  def signal_to_status("healthy"), do: "healthy"
  def signal_to_status("unhealthy"), do: "unhealthy"
  def signal_to_status(_), do: "unknown"

  @doc """
  Publish one `system.health` envelope on subject `system.health`.

  ## Required (one of):

    * `:source` — envelope `source` (e.g. `\"bot_army_gtd\"`)
    * `:triggered_by` — envelope `triggered_by` (when using `source_node`)
    * `:service` — payload `service` (e.g. `\"gtd\"`)

  ## Optional

    * `:source_node` — Node name (default: node() atom as string)
    * `:tenant_id` — default `Tenant.default_tenant_id/0`
    * `:status` — overrides `:health_signal` when set
    * `:health_signal` — `\"nominal\"` | `\"degraded\"` | `\"critical\"` (default `\"nominal\"`)
    * `:uptime_seconds` — default from `uptime_seconds/0`
    * `:last_event_age_ms` — default `0`
    * `:sequence`, `:dedupe_key`, `:schema_version`
    * `:version` — `payload.version` (the running release, when the caller knows it)
    * `:progress` — `payload.progress` map; defaults to `Progress.snapshot/0`, which is `nil`
      (no key) until a worker has called `Progress.touch/2`
  """
  def publish(opts) when is_list(opts) do
    envelope = build_envelope(opts)
    source = envelope["source"]
    source_node = envelope["source_node"]
    triggered_by = envelope["triggered_by"]

    _ = BotArmyLibraryRuntime.Heartbeat.record(envelope, repo: Keyword.get(opts, :repo))

    envelope_json = Jason.encode!(envelope)

    Logger.info(
      "[SynapseHealth] Publishing envelope: source=#{source} source_node=#{source_node} triggered_by=#{triggered_by}"
    )

    Logger.debug("[SynapseHealth] Envelope JSON: #{String.slice(envelope_json, 0, 500)}")

    Publisher.publish("system.health", envelope)
  end

  @doc false
  def build_envelope(opts) when is_list(opts) do
    source = Keyword.get(opts, :source) || Keyword.fetch!(opts, :triggered_by)
    source_node = Keyword.get(opts, :source_node, Atom.to_string(node()))
    triggered_by = Keyword.get(opts, :triggered_by, source)
    service = Keyword.fetch!(opts, :service)
    tenant_id = Keyword.get(opts, :tenant_id, Tenant.default_tenant_id())

    status =
      case Keyword.get(opts, :status) do
        nil -> signal_to_status(Keyword.get(opts, :health_signal, "nominal"))
        s when is_binary(s) -> s
      end

    uptime = Keyword.get(opts, :uptime_seconds, uptime_seconds())
    last_age = Keyword.get(opts, :last_event_age_ms, 0)

    payload =
      %{
        "service" => service,
        "status" => status,
        "uptime_seconds" => uptime,
        "last_event_age_ms" => last_age
      }
      |> maybe_put("version", Keyword.get(opts, :version))
      |> maybe_put("dedupe_key", Keyword.get(opts, :dedupe_key))
      |> maybe_put("sequence", Keyword.get(opts, :sequence))
      |> maybe_put("progress", Keyword.get_lazy(opts, :progress, &Progress.snapshot/0))

    %{
      "event_id" => Ecto.UUID.generate(),
      "event" => "system.health",
      "schema_version" => Keyword.get(opts, :schema_version, "1.0"),
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "source" => source,
      "source_node" => source_node,
      "triggered_by" => triggered_by,
      "tenant_id" => tenant_id,
      "payload" => payload
    }
  end

  defp maybe_put(map, _k, nil), do: map
  defp maybe_put(map, k, v), do: Map.put(map, k, v)
end
