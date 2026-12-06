defmodule BotArmyLibraryRuntime.RegistryPresenceDeclarationTest do
  @moduledoc """
  The registry's declaration side is one-sided by construction: bot @subjects
  list the doors a bot answers, not the doors it sends on. The presence
  heartbeat is a publish, and it is made by this library, so it is declared
  here — once, for every bot that registers — instead of in every bot's
  consumer.

  Measured 2026-12-06: 662 request_reply + 146 subscribe declarations against
  18 publish + 2 request. `bot_army.registry.presence` is the loudest door on
  the bus (~2,900 messages in ten minutes) and was declared by nobody.
  """

  use ExUnit.Case, async: true

  alias BotArmyLibraryRuntime.Registry

  @presence "bot_army.registry.presence"

  defp declarations(payload, subject) do
    Enum.filter(payload["subjects"], &(&1["subject"] == subject))
  end

  test "the presence payload declares the publish the library is doing" do
    payload =
      Registry.presence_payload(
        "gtd",
        [%{subject: "gtd.task.list", type: :request_reply, description: "task list"}],
        "1.2.3",
        1_766_000_000_000
      )

    assert payload["bot_name"] == "gtd"
    assert payload["version"] == "1.2.3"
    assert payload["heartbeat_at"] == 1_766_000_000_000

    assert [declaration] = declarations(payload, @presence)
    assert declaration["type"] == "publish"
    assert declaration["description"] =~ "heartbeat"
  end

  test "the bot's own declarations are carried through untouched" do
    payload =
      Registry.presence_payload(
        "gtd",
        [
          %{subject: "gtd.task.list", type: :request_reply, description: "task list"},
          %{subject: "gtd.task.created", type: :publish, description: "a task was made"}
        ],
        "1.2.3",
        0
      )

    assert declarations(payload, "gtd.task.created") == [
             %{
               "subject" => "gtd.task.created",
               "type" => "publish",
               "description" => "a task was made",
               "timeout_ms" => 5000
             }
           ]

    assert declarations(payload, "gtd.task.list") |> length() == 1
  end

  test "a bot that already declares the presence door keeps its own wording, once" do
    payload =
      Registry.presence_payload(
        "chatty",
        [%{subject: @presence, type: :publish, description: "I ping, loudly"}],
        "0.1.0",
        0
      )

    assert [declaration] = declarations(payload, @presence)
    assert declaration["description"] == "I ping, loudly"
    assert length(payload["subjects"]) == 1
  end

  test "a bot with no declared subjects still declares that it sends presence" do
    payload = Registry.presence_payload("quiet", [], "0.1.0", 0)
    assert [%{"type" => "publish"}] = declarations(payload, @presence)
  end
end
