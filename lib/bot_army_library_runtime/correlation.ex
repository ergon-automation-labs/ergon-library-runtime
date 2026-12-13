defmodule BotArmyLibraryRuntime.Correlation do
  @moduledoc """
  Correlation ID propagation for distributed request tracing.

  Manages correlation IDs across the bot fleet by storing them in Logger.metadata.
  Each incoming request (from a surface, API, or user action) gets a correlation_id
  that flows through all subsequent NATS messages and appears in all logs.

  ## Usage

  **Entry point (generate on user request):**
      BotArmyLibraryRuntime.Correlation.put(BotArmyLibraryRuntime.Correlation.generate())

  **Consumer (extract from incoming message):**
      BotArmyLibraryRuntime.Correlation.extract_from_headers(msg.headers)
      |> case do
        nil -> BotArmyLibraryRuntime.Correlation.put(BotArmyLibraryRuntime.Correlation.generate())
        id -> BotArmyLibraryRuntime.Correlation.put(id)
      end

  **Publisher (auto-injected):**
      headers = BotArmyLibraryRuntime.Correlation.inject_into_headers([])
      Gnat.pub(conn, subject, payload, headers: headers)

  **Logging (auto-included once set):**
      Logger calls automatically include correlation_id in metadata when present.
  """

  @doc """
  Generates a new UUID4 correlation ID.
  """
  def generate do
    UUID.uuid4()
  end

  @doc """
  Returns the current correlation_id from Logger metadata, or nil if not set.
  """
  def current do
    Logger.metadata()
    |> Keyword.get(:correlation_id)
  end

  @doc """
  Sets the correlation_id in Logger metadata for the current process.
  """
  def put(correlation_id) when is_binary(correlation_id) do
    Logger.metadata(correlation_id: correlation_id)
  end

  @doc """
  Extracts correlation_id from NATS message headers.

  Returns the correlation_id string if found, nil otherwise.
  Headers are a list of {key, value} tuples (from Gnat).
  """
  def extract_from_headers(headers) when is_list(headers) do
    headers
    |> Enum.find(fn {key, _value} -> key == "x-correlation-id" end)
    |> case do
      {_key, value} -> value
      nil -> nil
    end
  end

  def extract_from_headers(_), do: nil

  @doc """
  Injects current correlation_id into NATS message headers.

  If a correlation_id is currently set in Logger.metadata, adds it as
  an "x-correlation-id" header. If none is set, generates a new one and
  adds it. This ensures every message carries a correlation_id.

  Returns the headers list with correlation_id prepended.
  """
  def inject_into_headers(headers) when is_list(headers) do
    current_or_new = current() || generate()
    [{"x-correlation-id", current_or_new} | source_headers() ++ headers]
  end

  def inject_into_headers(headers), do: headers

  @doc """
  Who is sending: `x-source-bot` (the bot's `BOT_NAME`) and `x-source-node` (its BEAM node).

  NATS carries no sender identity, so without these a receiver can say what arrived but not
  who sent it. A header that cannot be resolved is left out rather than guessed, and this
  never raises: a publish must not fail because a label could not be read.
  """
  @spec source_headers() :: [{String.t(), String.t()}]
  def source_headers do
    bot = BotArmyLibraryRuntime.ConfigLoader.get("BOT_NAME")
    node = Atom.to_string(node())

    [{"x-source-bot", bot}, {"x-source-node", node}]
    |> Enum.filter(fn {_name, value} ->
      is_binary(value) and value not in ["", "nonode@nohost"]
    end)
  rescue
    _ -> []
  catch
    _kind, _reason -> []
  end

  @doc """
  Remember the sender of the message this process is handling, so any reply it builds can say
  who asked — and so a refusal names the caller instead of only the field.

  Set on **every** message, including one with no headers: `%{bot: nil, node: nil}` overwrites
  the previous sender rather than letting a long-lived consumer process attribute the last
  message's origin to the next one. A consumer that forgets to call this shows no origin at
  all, which is honest, and is why the tracing wrapper calls it for every bot.
  """
  @spec remember(term()) :: %{bot: String.t() | nil, node: String.t() | nil}
  def remember(headers) do
    source = source_from_headers(headers)
    Logger.metadata(source_bot: source.bot, source_node: source.node)
    source
  end

  @doc "The sender of the message this process is handling, as far as it declared one."
  @spec source() :: %{bot: String.t() | nil, node: String.t() | nil}
  def source do
    metadata = Logger.metadata()
    %{bot: Keyword.get(metadata, :source_bot), node: Keyword.get(metadata, :source_node)}
  end

  @doc "Whether anything was declared: a message with no source headers has no origin."
  @spec source_declared?(%{bot: term(), node: term()}) :: boolean()
  def source_declared?(%{bot: bot, node: node}), do: not is_nil(bot) or not is_nil(node)

  @doc "The sender named in a message's headers: `%{bot:, node:}`, with nil for what is absent."
  @spec source_from_headers(term()) :: %{bot: String.t() | nil, node: String.t() | nil}
  def source_from_headers(headers) do
    pairs = if is_list(headers), do: headers, else: []

    find = fn name ->
      Enum.find_value(pairs, fn
        {key, value} when is_binary(value) -> if key == name, do: value
        _ -> nil
      end)
    end

    %{bot: find.("x-source-bot"), node: find.("x-source-node")}
  end
end
