defmodule BotArmyLibraryRuntime.Ecto.CircuitBreakerTest do
  use ExUnit.Case
  @moduletag :ecto

  alias BotArmyLibraryRuntime.Ecto.CircuitBreaker

  setup do
    # Override config for testing with shorter timeouts
    Application.put_env(:bot_army_library_runtime, :db_circuit_breaker,
      enabled: true,
      failure_threshold: 3,
      half_open_timeout_ms: 500
    )

    CircuitBreaker.reset()
    Process.sleep(100)

    on_exit(fn ->
      Application.put_env(:bot_army_library_runtime, :db_circuit_breaker,
        enabled: true,
        failure_threshold: 5,
        half_open_timeout_ms: 30_000
      )
    end)

    :ok
  end

  test "runs the query unprotected when the breaker process is not registered" do
    # Release `eval` tasks (migrations) run without the supervision tree, so the
    # breaker is absent. That must not read as "database unavailable".
    pid = Process.whereis(CircuitBreaker)
    Process.unregister(CircuitBreaker)

    try do
      assert CircuitBreaker.call(fn -> :ran end) == {:ok, :ran}
    after
      Process.register(pid, CircuitBreaker)
    end
  end

  test "circuit starts in closed state" do
    state = CircuitBreaker.get_state()
    assert state.state == :closed
    assert state.failures == 0
  end

  test "allows successful queries when closed" do
    result = CircuitBreaker.call(fn -> {:ok, "success"} end)
    assert result == {:ok, {:ok, "success"}}

    state = CircuitBreaker.get_state()
    assert state.state == :closed
    assert state.failures == 0
  end

  test "opens circuit after failure threshold" do
    # Trigger 3 failures (threshold for tests)
    for _ <- 1..3 do
      CircuitBreaker.call(fn -> raise Postgrex.Error, message: "connection refused" end)
    end

    state = CircuitBreaker.get_state()
    assert state.state == :open
    assert state.failures == 3
  end

  test "rejects queries when circuit is open" do
    # Trigger failures to open circuit
    for _ <- 1..3 do
      CircuitBreaker.call(fn -> raise Postgrex.Error, message: "connection refused" end)
    end

    # Next query should be rejected
    result = CircuitBreaker.call(fn -> {:ok, "success"} end)
    assert {:error, {:circuit_open, _retry_after}} = result

    state = CircuitBreaker.get_state()
    assert state.state == :open
  end

  test "transitions to half-open after timeout" do
    # Trigger failures to open circuit
    for _ <- 1..3 do
      CircuitBreaker.call(fn -> raise Postgrex.Error, message: "connection refused" end)
    end

    # Immediately should be open
    result = CircuitBreaker.call(fn -> {:ok, "success"} end)
    assert {:error, {:circuit_open, _}} = result

    # Wait for half-open timeout (500ms for tests)
    Process.sleep(600)

    # Next call should be allowed as a probe
    result = CircuitBreaker.call(fn -> {:ok, "success"} end)
    assert {:ok, {:ok, "success"}} = result

    # Should have transitioned to half-open and then closed on success
    state = CircuitBreaker.get_state()
    assert state.state == :closed
    assert state.failures == 0
  end

  test "reopens circuit if probe fails" do
    # Open the circuit
    for _ <- 1..3 do
      CircuitBreaker.call(fn -> raise Postgrex.Error, message: "connection refused" end)
    end

    # Wait for half-open (500ms for tests)
    Process.sleep(600)

    # Probe fails
    CircuitBreaker.call(fn -> raise Postgrex.Error, message: "still broken" end)

    # Should be open again
    result = CircuitBreaker.call(fn -> {:ok, "success"} end)
    assert {:error, {:circuit_open, _}} = result
  end

  describe "only a database failure counts against the database" do
    # On 2026-12-17 five bot_army_gtd consumer crashes — every one of them a poisoned
    # GenServer state, not a database — counted here as database failures, opened the
    # circuit over a responsive Postgres, and produced an outage that never happened.
    # These pin the taxonomy that let it happen.

    test "an application exception opens nothing and comes back to the caller" do
      for _ <- 1..5 do
        assert {:error, %KeyError{key: :conn}} =
                 CircuitBreaker.call(fn -> raise KeyError, key: :conn, term: %{} end)
      end

      state = CircuitBreaker.get_state()
      assert state.state == :closed
      assert state.failures == 0
    end

    test "a FunctionClauseError from our own code opens nothing" do
      for _ <- 1..5 do
        CircuitBreaker.call(fn -> raise FunctionClauseError, module: __MODULE__ end)
      end

      assert %{state: :closed, failures: 0} = CircuitBreaker.get_state()
    end

    test "a Postgrex error the server answered opens nothing" do
      # A unique violation means the server replied, so the connection was fine.
      for _ <- 1..5 do
        CircuitBreaker.call(fn ->
          raise %Postgrex.Error{postgres: %{code: :unique_violation, message: "duplicate key"}}
        end)
      end

      assert %{state: :closed, failures: 0} = CircuitBreaker.get_state()
    end

    test "a connection-level failure still opens it" do
      for _ <- 1..3 do
        CircuitBreaker.call(fn ->
          raise DBConnection.ConnectionError, "connection not available"
        end)
      end

      assert %{state: :open, failures: 3} = CircuitBreaker.get_state()
    end

    test "an application exception neither advances nor clears the database count" do
      # Two real failures, our bug, one more real failure: the bug must not stand in
      # for a health signal in either direction, so the third failure is the threshold.
      for _ <- 1..2 do
        CircuitBreaker.call(fn -> raise Postgrex.Error, message: "connection refused" end)
      end

      CircuitBreaker.call(fn -> raise KeyError, key: :conn, term: %{} end)

      CircuitBreaker.call(fn -> raise Postgrex.Error, message: "connection refused" end)

      assert %{state: :open, failures: 3} = CircuitBreaker.get_state()
    end

    test "a half-open probe that raises our own bug leaves the circuit half-open" do
      for _ <- 1..3 do
        CircuitBreaker.call(fn -> raise Postgrex.Error, message: "connection refused" end)
      end

      Process.sleep(600)

      assert {:error, %ArgumentError{}} =
               CircuitBreaker.call(fn -> raise ArgumentError, "not about the database" end)

      # It measured nothing about the database, so it must neither reopen nor close.
      assert %{state: :half_open} = CircuitBreaker.get_state()

      # The next probe that does answer closes it, so a bug cannot wedge the breaker open.
      assert {:ok, :fine} = CircuitBreaker.call(fn -> :fine end)
      assert %{state: :closed, failures: 0} = CircuitBreaker.get_state()
    end
  end

  test "probe times out instead of hanging forever" do
    Application.put_env(:bot_army_library_runtime, :db_circuit_breaker,
      enabled: true,
      failure_threshold: 3,
      half_open_timeout_ms: 500,
      probe_timeout_ms: 100
    )

    CircuitBreaker.reset()
    Process.sleep(100)

    # Open the circuit
    for _ <- 1..3 do
      CircuitBreaker.call(fn -> raise Postgrex.Error, message: "connection refused" end)
    end

    # Wait for half-open
    Process.sleep(600)

    start = System.monotonic_time(:millisecond)
    result = CircuitBreaker.call(fn -> Process.sleep(1000) end)
    elapsed = System.monotonic_time(:millisecond) - start

    assert {:error, {:probe_timeout, 100}} = result
    assert elapsed < 1000

    # The failed probe should have reopened the circuit
    result = CircuitBreaker.call(fn -> {:ok, "success"} end)
    assert {:error, {:circuit_open, _}} = result
  end
end
