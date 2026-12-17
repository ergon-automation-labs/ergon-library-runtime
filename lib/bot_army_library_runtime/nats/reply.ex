defmodule BotArmyLibraryRuntime.NATS.Reply do
  @moduledoc """
  Standardized response format for NATS request/reply handlers.

  All request/reply handlers should return responses using these helpers
  to ensure consistent format across the fleet, and send them through
  `Connection.reply/3`, which refuses a frame the broker would reject:

  ```
  Connection.reply(conn, reply_to, Reply.ok(data))
  Connection.reply(conn, reply_to, Reply.error("invalid input", :validation_error))
  ```

  A reply over the transport's budget cannot be sent at all: the broker closes
  the whole connection on it (`-ERR 'Maximum Payload Violation'`), which kills
  every other caller on that link. `Connection.reply/3` sends `too_large/3`
  instead, so the requester learns what it asked for and how much it may have.
  Paginate the door; do not let a door promise a reply bigger than a frame.

  Response format:
  ```json
  {
    "ok": true,
    "data": {...},
    "schema_version": "1.0",
    "timestamp": "2026-04-25T..."
  }
  ```

  or on error:
  ```json
  {
    "ok": false,
    "error": "human readable message",
    "code": "error_code_atom",
    "schema_version": "1.0",
    "timestamp": "2026-04-25T..."
  }
  ```

  ## Doors that do something have three answers, not two

  A read door answers `ok/1`. A door that **performs** a write answers with the row it
  read back, or it does not answer `ok` at all:

  * `applied/2` — `{applied: true, artifact: {id, …}}`, where the artifact came from the
    store after the write. It refuses an artifact that names no row, so "I did it, trust
    me" cannot be spelled with this function.
  * `not_applied/2` — `{applied: false, needs: "confirm" | "read_back" | …}`. A door
    that declined, or that cannot evidence the write, says so without `ok: true`.
  * `unverified/2` — `{applied: false, asserted: …}` for the case that started this: a
    model asserted `{"status": "success", "deleted_task_id": …}` and nothing had asked
    it for a verdict. Prose is not evidence, so it cannot wear `ok: true`.

  Measured 2026-12-10 (bot_army_gtd 0.9.22): `gtd.task.command.delete` answered nothing
  at all until it replied with the row read back, and `bridge.task.update` answered
  `ok: true` for a **confirmation request** — an action it had not taken. Both are why
  these three exist here rather than in each bot.
  """

  @schema_version "1.0"

  @doc """
  Build a success response.

  Returns JSON-encoded binary ready to send via Gnat.pub/3.
  Automatically includes correlation_id if one is set in Logger.metadata.
  """
  def ok(data) do
    response = %{
      "ok" => true,
      "data" => data,
      "schema_version" => @schema_version,
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601()
    }

    response =
      case BotArmyLibraryRuntime.Correlation.current() do
        nil -> response
        correlation_id -> Map.put(response, "correlation_id", correlation_id)
      end

    Jason.encode!(response)
  end

  @doc """
  Build an error response.

  code is optional and should be an atom (e.g., :validation_error, :not_found).
  Automatically includes correlation_id if one is set in Logger.metadata.
  """
  def error(message, code \\ nil) when is_binary(message) do
    error_map(message, code) |> Jason.encode!()
  end

  @doc """
  The standard refusal for a request that left out fields its door needs.

  One code (`missing_fields`), one sentence shape, one machine-readable list, and the origin of
  the sender — the same on every bot, so a caller can fix its request without reading a
  different bot's source:

  ```json
  {"ok": false, "code": "missing_fields",
   "error": "spots.image.request needs scope, prompt; missing: prompt",
   "missing": ["prompt"], "origin": {"bot": "terrain", "node": "terrain@air"}}
  ```

  `missing` is the half a caller retries on: it never has to parse prose.
  """
  def missing_fields(subject, required, missing) do
    message =
      "#{subject} needs #{Enum.join(required, ", ")}; missing: #{Enum.join(missing, ", ")}"

    message
    |> error_map(:missing_fields)
    |> Map.put("missing", missing)
    |> Jason.encode!()
  end

  defp error_map(message, code) do
    response = %{
      "ok" => false,
      "error" => message,
      "schema_version" => @schema_version,
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601()
    }

    response =
      if code do
        Map.put(response, "code", Atom.to_string(code))
      else
        response
      end

    response =
      case BotArmyLibraryRuntime.Correlation.current() do
        nil -> response
        correlation_id -> Map.put(response, "correlation_id", correlation_id)
      end

    # Who asked. Present on every refusal, so a caller can tell its own bad request from another
    # caller's, and a fleet-wide read of failures can name a sender. `null` means the request
    # carried no `x-source-bot`/`x-source-node` — an unnamed caller, never a guess.
    Map.put(response, "origin", origin())
  end

  defp origin do
    source = BotArmyLibraryRuntime.Correlation.source()

    if BotArmyLibraryRuntime.Correlation.source_declared?(source) do
      %{"bot" => source.bot, "node" => source.node}
    else
      %{"bot" => nil, "node" => nil}
    end
  end

  @doc """
  Build the response for a write the store accepted, from the artifact read back
  **after** the write.

  The artifact must be a non-empty map naming the row (`"id"` or `:id`). That check is a
  raise, not a quiet `ok`: a door that cannot name the row it wrote is a bug in the door,
  and it should fail where a test can see it rather than teach a caller to trust prose.

  ## Examples

      Reply.applied(%{"id" => "task-1", "field" => "status", "value" => "done"})
      Reply.applied(artifact, data: %{"already" => true})
  """
  def applied(artifact, opts \\ []) do
    ensure_artifact!(artifact)
    extra = Keyword.get(opts, :data, %{})
    ok(Map.merge(%{"applied" => true, "artifact" => artifact}, extra))
  end

  @doc """
  Build the response for a door that did **not** apply the action, naming what it needs.

  Never `ok: true`: a confirmation request is a refusal, and a caller that reads only
  `ok` must not be told the write happened.

  Options:

    * `:reason` — the human sentence (goes in `error`). Defaults to a sentence built from
      `needs`.
    * `:code` — the error code atom, default `:not_applied`.
    * `:data` — extra fields the caller needs to continue (a `confirm_token`, the row id).

  ## Examples

      Reply.not_applied("confirm",
        reason: "Delete task abc — this action is irreversible.",
        code: :confirm_required,
        data: %{"confirm_token" => token}
      )
  """
  def not_applied(needs, opts \\ []) do
    reason =
      Keyword.get(opts, :reason) || "not applied: needs #{describe_needs(needs)}"

    body = %{"applied" => false, "needs" => needs}
    body = Map.merge(body, Keyword.get(opts, :data, %{}))

    error_with_data(reason, Keyword.get(opts, :code, :not_applied), body)
  end

  @doc """
  Build the response for an assertion no store can back.

  This is the shape for "a model said it worked": it carries the assertion so a human can
  read what was claimed, and it carries no `ok`. Prefer `applied/2` whenever the store can
  be asked.
  """
  def unverified(asserted, opts \\ []) do
    reason =
      Keyword.get(opts, :reason) ||
        "unverified: nothing was read back from a store to support this"

    body = %{"applied" => false, "asserted" => asserted}
    body = Map.merge(body, Keyword.get(opts, :data, %{}))

    error_with_data(reason, Keyword.get(opts, :code, :unverified), body)
  end

  # The error shape, plus the fields a caller needs to decide what to do next. Kept
  # separate from `error/2` because `error/2` is the whole fleet's failure shape and a
  # door that declined is not the same event as a door that broke.
  defp error_with_data(message, code, data) do
    %{
      "ok" => false,
      "error" => message,
      "code" => Atom.to_string(code),
      "data" => data,
      "schema_version" => @schema_version,
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601()
    }
    |> maybe_put_correlation()
    |> Jason.encode!()
  end

  defp maybe_put_correlation(response) do
    case BotArmyLibraryRuntime.Correlation.current() do
      nil -> response
      correlation_id -> Map.put(response, "correlation_id", correlation_id)
    end
  end

  defp ensure_artifact!(artifact) do
    cond do
      not is_map(artifact) ->
        raise ArgumentError,
              "Reply.applied/2 needs a map read back from the store, got: #{inspect(artifact)}"

      map_size(artifact) == 0 ->
        raise ArgumentError,
              "Reply.applied/2 refuses an empty artifact: an empty map is the `ok: true` " <>
                "with no evidence this function exists to prevent"

      not (Map.has_key?(artifact, "id") or Map.has_key?(artifact, :id)) ->
        raise ArgumentError,
              "Reply.applied/2 needs an artifact that names the row it read back (\"id\"), " <>
                "got keys: #{inspect(Map.keys(artifact))}"

      true ->
        :ok
    end
  end

  defp describe_needs(needs) when is_binary(needs), do: needs
  defp describe_needs(needs) when is_list(needs), do: Enum.join(needs, ", ")
  defp describe_needs(needs), do: inspect(needs)

  @doc """
  The answer a door gives when the reply it built does not fit in a frame.

  Nothing was sent: the frame was refused. The caller gets the size it asked
  for, the budget it may have, and the next move — narrow the request or page
  it — in one machine-readable code (`payload_too_large`) so it never has to
  parse prose. Measured 2026-12-17: a multi-megabyte reply to a whole-corpus
  read had the broker close bot_army_gtd's connection every 30 minutes.
  """
  def too_large(size, budget, subject) do
    error_map(
      "the answer to #{subject} is a #{size} byte frame, over the #{budget} byte budget; " <>
        "it was refused instead of closing the connection. Page the door, or ask for less.",
      :payload_too_large
    )
    |> Map.put("data", %{"bytes" => size, "budget" => budget, "subject" => subject})
    |> Jason.encode!()
  end

  @doc """
  Build a success response with conversation metadata.

  Includes conversation_id, turn_number, and conversation_complete flag
  so the ConversationManager can track multi-turn state.
  """
  def ok_conversation(data, conversation_id, turn_number, opts \\ []) do
    complete = Keyword.get(opts, :conversation_complete, true)

    response = %{
      "ok" => true,
      "data" => data,
      "schema_version" => @schema_version,
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "conversation_id" => conversation_id,
      "turn_number" => turn_number,
      "conversation_complete" => complete
    }

    response =
      case BotArmyLibraryRuntime.Correlation.current() do
        nil -> response
        correlation_id -> Map.put(response, "correlation_id", correlation_id)
      end

    Jason.encode!(response)
  end

  @doc """
  Build an error response with conversation metadata.

  The responding bot signals the conversation is complete (errored).
  """
  def error_conversation(message, conversation_id, turn_number, opts \\ []) do
    code = Keyword.get(opts, :code)

    response = %{
      "ok" => false,
      "error" => message,
      "schema_version" => @schema_version,
      "timestamp" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "conversation_id" => conversation_id,
      "turn_number" => turn_number,
      "conversation_complete" => true
    }

    response =
      if code do
        Map.put(response, "code", Atom.to_string(code))
      else
        response
      end

    response =
      case BotArmyLibraryRuntime.Correlation.current() do
        nil -> response
        correlation_id -> Map.put(response, "correlation_id", correlation_id)
      end

    Jason.encode!(response)
  end
end
