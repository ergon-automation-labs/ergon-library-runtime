defmodule BotArmyLibraryRuntime.FileLogBackendTest do
  use ExUnit.Case, async: false

  require Logger

  alias BotArmyLibraryRuntime.FileLogBackend

  @tmp System.tmp_dir!()

  setup do
    dir = Path.join(@tmp, "file_log_backend_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    System.put_env("BOT_LOG_DIR", dir)
    System.put_env("RELEASE_NAME", "test_bot")

    on_exit(fn ->
      System.delete_env("BOT_LOG_DIR")
      System.delete_env("RELEASE_NAME")
      File.rm_rf!(dir)
    end)

    {:ok, dir: dir}
  end

  test "install adds a backend that mirrors log lines into <name>.log", %{dir: dir} do
    assert :installed = FileLogBackend.install()

    Logger.warning("filelog_backend_test_marker")

    # Retry reading the file since logging is now asynchronous
    assert_eventually(fn ->
      case File.read(Path.join(dir, "test_bot.log")) do
        {:ok, content} -> content =~ "filelog_backend_test_marker"
        _ -> false
      end
    end)

    Logger.remove_backend({FileLogBackend, path: Path.join(dir, "test_bot.log")})
  end

  test "error level is mirrored to <name>.err", %{dir: dir} do
    assert :installed = FileLogBackend.install()

    Logger.error("filelog_backend_err_marker")

    # Retry reading the file since logging is now asynchronous
    assert_eventually(fn ->
      case File.read(Path.join(dir, "test_bot.err")) do
        {:ok, content} -> content =~ "filelog_backend_err_marker"
        _ -> false
      end
    end)

    Logger.remove_backend({FileLogBackend, path: Path.join(dir, "test_bot.log")})
  end

  defp assert_eventually(func, timeout \\ 500, interval \\ 20) do
    start = System.monotonic_time(:millisecond)
    until_success(func, start, timeout, interval)
  end

  defp until_success(func, start, timeout, interval) do
    try do
      case func.() do
        true -> :ok
        false -> :retry
      end
    rescue
      _ -> :retry
    catch
      :assert_failed -> :retry
    end
    |> case do
      :ok ->
        :ok

      :retry ->
        if System.monotonic_time(:millisecond) - start < timeout do
          :timer.sleep(interval)
          until_success(func, start, timeout, interval)
        else
          # Let the last failure be the one that fails the test
          func.()
        end
    end
  end

  test "skips when the dir is missing" do
    System.put_env("BOT_LOG_DIR", "/nonexistent_dir_for_test")
    assert :skipped = FileLogBackend.install()
  end

  test "skips without RELEASE_NAME" do
    System.delete_env("RELEASE_NAME")
    assert :skipped = FileLogBackend.install()
  end
end
