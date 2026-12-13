defmodule BotArmyLibraryRuntime.NATS.Requirements do
  @moduledoc """
  What a request/reply door needs, checked the same way on every bot.

  A door that cannot answer without a field should say which field, in one shape the whole fleet
  shares. Before this module each bot wrote its own sentence, so `spots.image.request` answered
  `"needs tenant_id and scope (see spots contract)"` — two fields it does not use — and the
  bridge answered `"query required"`, `"name required"`, `"preset parameter required"`… one
  phrasing per door, none machine-readable, none naming the caller.

  ```elixir
  @requires %{"spots.image.request" => ["scope", "prompt"]}

  def required_fields(subject), do: Requirements.required(@requires, subject)

  def handle(subject, req) do
    case Requirements.check(@requires, subject, req) do
      :ok -> do_handle(subject, req)
      {:missing, required, missing} -> Reply.missing_fields(subject, required, missing)
    end
  end
  ```

  ## Blank is missing

  Absent, `nil`, `""`, whitespace, `[]`, and `%{}` all leave a door unable to answer, so all of
  them are reported as missing rather than handed to a changeset to fail somewhere less
  specific. A caller who sends `{"prompt": ""}` asked a question it did not finish asking, and
  `{"prompt": "   "}` measured 2026-12-13 on spots 0.3.8 as a door that passed it through and
  answered `invalid_image_request / "prompt can't be blank"` instead — the same gap, named in a
  less useful place.

  ## A subject with no table is not a subject with no requirements

  `check/3` refuses a subject the table does not name: `:unknown_subject`. Silently passing a
  door's request because nobody wrote its row is how a gate rots.
  """

  alias BotArmyLibraryRuntime.NATS.Reply

  @doc "The fields `subject` needs. `[]` when the table names it with none."
  @spec required(map(), String.t()) :: [String.t()]
  def required(table, subject) when is_map(table), do: Map.get(table, subject, [])

  @doc "Whether the table names this subject at all."
  @spec known?(map(), String.t()) :: boolean()
  def known?(table, subject) when is_map(table), do: Map.has_key?(table, subject)

  @doc """
  `:ok`, or the fields this request did not supply.

  Returns the door's full requirement list as well, so the refusal can state the contract and
  the gap in one sentence.
  """
  @spec check(map(), String.t(), map()) ::
          :ok | {:missing, [String.t()], [String.t()]} | :unknown_subject
  def check(table, subject, req) when is_map(table) and is_map(req) do
    case Map.fetch(table, subject) do
      :error ->
        :unknown_subject

      {:ok, required} ->
        case missing(req, required) do
          [] -> :ok
          missing -> {:missing, required, missing}
        end
    end
  end

  @doc "The required fields this request did not supply, in the table's order."
  @spec missing(map(), [String.t()]) :: [String.t()]
  def missing(req, required) when is_map(req) and is_list(required) do
    Enum.filter(required, &blank?(Map.get(req, &1)))
  end

  @doc "The standard refusal: `code: \"missing_fields\"`, the contract, the gap, and the sender."
  @spec refuse(String.t(), [String.t()], [String.t()]) :: binary()
  def refuse(subject, required, missing), do: Reply.missing_fields(subject, required, missing)

  @doc "A request that named a subject nobody answers, with the doors that exist."
  @spec unknown_subject(map(), String.t()) :: binary()
  def unknown_subject(table, subject) do
    known = table |> Map.keys() |> Enum.sort() |> Enum.join(", ")

    Reply.error(
      "#{subject} is not a subject this bot answers; it answers #{known}",
      :invalid_request
    )
  end

  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?([]), do: true
  defp blank?(map) when is_map(map), do: map_size(map) == 0
  defp blank?(_present), do: false
end
