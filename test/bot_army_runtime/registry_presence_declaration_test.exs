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

  # The payload shape is a cost decision, so it is pinned by a test rather than by
  # a comment: a beat carries everything a caller decides on and nothing a human
  # reads. Every consumer back to 0.14.31 defaults a missing `description` to "",
  # so this stays parseable by all 50 live library versions.
  test "a beat drops the description prose and keeps every functional field" do
    subjects = [
      %{
        subject: "gtd.task.list",
        type: :request_reply,
        description: "list the open tasks",
        timeout_ms: 12_000,
        required: ["status"],
        capabilities: ["read"]
      }
    ]

    catalog = Registry.presence_payload("gtd", subjects, "1.2.3", 0, :catalog)
    beat = Registry.presence_payload("gtd", subjects, "1.2.3", 0, :beat)

    [catalog_subject] = declarations(catalog, "gtd.task.list")
    [beat_subject] = declarations(beat, "gtd.task.list")

    assert catalog_subject["description"] == "list the open tasks"
    refute Map.has_key?(beat_subject, "description")

    for key <- ["subject", "type", "timeout_ms", "required", "capabilities"] do
      assert beat_subject[key] == catalog_subject[key], "#{key} must survive a beat"
    end

    assert Jason.encode!(beat) |> byte_size() < Jason.encode!(catalog) |> byte_size()
  end

  test "a beat on a described catalogue is materially smaller" do
    subjects =
      for i <- 1..40 do
        %{
          subject: "gtd.subject.#{i}",
          type: :request_reply,
          description:
            "a sentence describing what door number #{i} answers, for a human reading the registry view"
        }
      end

    catalog = Jason.encode!(Registry.presence_payload("gtd", subjects, "1.2.3", 0, :catalog))
    beat = Jason.encode!(Registry.presence_payload("gtd", subjects, "1.2.3", 0, :beat))

    assert byte_size(beat) * 2 < byte_size(catalog),
           "expected a >2x cut on a described catalogue, got #{byte_size(beat)} vs #{byte_size(catalog)}"
  end

  # 2026-12-17: 56 bots published 284 presence messages/min because the 5 s
  # anti-storm floor is shorter than the 20 s rebroadcast, so every tick
  # qualified. Unchanged bots now beat only on the cadence.
  test "an unchanged bot beats on the cadence, not on the anti-storm floor" do
    min = 5_000
    cadence = 20_000

    assert Registry.presence_announce_mode(true, nil, 0, min, cadence) == :catalog
    assert Registry.presence_announce_mode(false, nil, 0, min, cadence) == :beat

    # Catalogue changed 1 s after the last announce: still inside the floor.
    assert Registry.presence_announce_mode(true, 0, 1_000, min, cadence) == nil

    # Nothing changed 19 s after the last announce: the floor has passed, the
    # cadence has not. Silence is the whole saving.
    assert Registry.presence_announce_mode(false, 0, 19_000, min, cadence) == nil

    assert Registry.presence_announce_mode(false, 0, 20_000, min, cadence) == :beat
    assert Registry.presence_announce_mode(true, 0, 5_000, min, cadence) == :catalog
  end
end
