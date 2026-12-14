defmodule BotArmyLibraryRuntime.RegistryRequiredFieldsTest do
  @moduledoc """
  The `required:` contract a door advertises, on the wire.

  Every bot adopting `@requires` puts the fields on the subject record it registers. The
  registry's storage boundary rebuilt each record from four keys (`subject`, `type`,
  `description`, `timeout_ms`) and its output formatters did the same, so a bot could
  declare `required: ["start"]` and the only thing a caller could ever read was `None` or
  nothing at all. Terrain's and dispatcher's `required:` looked unproven because the
  registry had no key for it — not because the bots failed to send it.

  This test registers a bot the way a bot does and reads the answer the way a caller does.
  """
  use ExUnit.Case, async: false

  @moduletag :core

  alias BotArmyLibraryRuntime.Registry

  @bot "required-fields-probe"

  setup do
    Registry.deregister(@bot)
    on_exit(fn -> Registry.deregister(@bot) end)
    :ok
  end

  defp register(subjects) do
    Registry.register(@bot, subjects, "9.9.9", "deployed")
    # `register/4` is a cast; the registry applies it on the next message, so the probe
    # waits for the value rather than sleeping a guessed interval.
    wait_until(fn -> match?({:ok, _}, Registry.get_bot(@bot)) end)
  end

  defp wait_until(fun, tries \\ 50) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("the registry never applied the registration")
      true -> Process.sleep(10) && wait_until(fun, tries - 1)
    end
  end

  describe "a door that declares the fields it needs" do
    test "the declaration survives storage and is readable by bot name" do
      register([
        %{subject: "probe.door", type: :request_reply, description: "d", required: ["a", "b"]},
        %{subject: "probe.other", type: :request_reply, description: "d", required: []}
      ])

      {:ok, bot} = Registry.get_bot(@bot)

      by_subject = Map.new(bot["subjects"], &{&1["subject"], &1})

      assert by_subject["probe.door"]["required"] == ["a", "b"]
      # `[]` is an answer ("this door needs nothing"), so it must be present.
      assert by_subject["probe.other"]["required"] == []
    end

    test "a door that declares nothing has no key at all" do
      register([%{subject: "probe.silent", type: :pub_sub, description: "d"}])

      {:ok, bot} = Registry.get_bot(@bot)
      record = Enum.find(bot["subjects"], &(&1["subject"] == "probe.silent"))

      # Absent and empty are different answers: a caller deciding whether to ask needs to
      # know whether the bot declined to say, or said "nothing".
      refute Map.has_key?(record, "required")
    end

    test "the subject index carries it too" do
      register([
        %{subject: "probe.indexed", type: :request_reply, description: "d", required: ["c"]}
      ])

      {:ok, %{"providers" => providers}} = Registry.get_subject_providers("probe.indexed")
      mine = Enum.filter(providers, &(&1["bot_name"] == @bot))

      assert [%{"required" => ["c"]}] = mine
    end

    test "a string-keyed declaration is stored the same way" do
      # Presence payloads arrive decoded from JSON, and some callers hand over string keys.
      register([%{"subject" => "probe.json", "type" => "request_reply", "required" => ["z"]}])

      {:ok, %{"providers" => providers}} = Registry.get_subject_providers("probe.json")
      assert [%{"required" => ["z"]}] = Enum.filter(providers, &(&1["bot_name"] == @bot))
    end

    test "a value that is not a list of fields is not a declaration" do
      register([%{subject: "probe.junk", type: :request_reply, required: "start"}])

      {:ok, %{"providers" => providers}} = Registry.get_subject_providers("probe.junk")
      [mine] = Enum.filter(providers, &(&1["bot_name"] == @bot))

      refute Map.has_key?(mine, "required")
    end
  end
end
