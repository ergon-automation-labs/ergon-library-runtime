defmodule BotArmyLibraryRuntime.Ecto.CircuitBreakerRepo do
  @moduledoc """
  Ecto repo wrapper that routes every query through the database circuit breaker
  and returns tuples instead of raising.

  Queries pass through `BotArmyLibraryRuntime.Ecto.CircuitBreaker`, which:
  - blocks queries once the database has failed `failure_threshold` times in a row
  - probes again after `half_open_timeout_ms` to detect recovery
  - resumes normally when a probe succeeds

  ## Usage

  In a bot's repo module, replace `use Ecto.Repo`:

      defmodule MyBot.Repo do
        use BotArmyLibraryRuntime.Ecto.CircuitBreakerRepo,
          otp_app: :my_bot,
          adapter: Ecto.Adapters.Postgres
      end

  `all/2`, `one/2`, `insert/2`, `update/2`, `delete/2` and `transaction/2` are
  wrapped. Other repo functions — including `get/3` — are untouched and still
  return their usual values or raise on failure.

  ## Result format

  The mutating callbacks — `insert/2`, `update/2`, `delete/2`, `transaction/2` —
  return tuples:

  - `{:ok, result}` — mutation succeeded
  - `{:error, changeset}` — validation failure
  - `{:error, {:circuit_open, retry_after_ms}}` — breaker is open, not attempted
  - `{:error, :database_connection_failed}` — `Postgrex.Error`. Wider than its name: this
    bucket also catches errors the *server answered* (a unique violation, an undefined column),
    which are the query's fault and not the connection's. `CircuitBreaker` no longer counts
    those toward opening the circuit, but this wrapper still reports both under this atom and
    a caller cannot tell them apart
  - `{:error, :database_error}` — any other exception, including our own bugs
  - `{:error, :circuit_breaker_unavailable}` — breaker process not reachable

  The read callbacks — `all/2` and `one/2` — are deliberately RAW to stay
  compatible with standard Ecto callers: `Repo.all(query)` returns the bare
  list and `Repo.one(query)` the struct-or-nil. When the breaker is open they
  RAISE ("Database unavailable (circuit breaker: ...)") instead of returning a
  tuple — the same crash-on-failure behaviour as unwrapped Ecto repos. Never
  match `{:ok, _}` on a `Repo.all`/`Repo.one` result.
  """

  alias BotArmyLibraryRuntime.Ecto.CircuitBreaker

  @doc """
  Runs `fun` through the circuit breaker and normalises the result.

  Exposed so wrapped repos share one error contract rather than repeating a
  rescue block per function.
  """
  def guard(fun) when is_function(fun, 0) do
    fun |> CircuitBreaker.call() |> normalize()
  end

  @doc """
  Runs `fun` through the circuit breaker and returns raw results (not tuples).

  Used for `all/2` and `one/2` which should return lists/values or raise,
  not tuples. This allows Ecto's migration system and other callers expecting
  raw results to work correctly.
  """
  def guard_raw(fun) when is_function(fun, 0) do
    fun |> CircuitBreaker.call() |> normalize_raw()
  end

  # The breaker returns {:ok, whatever fun returned}, so unwrap the inner tuple
  # for callbacks that already answer with {:ok, _} / {:error, _}.
  defp normalize({:ok, {:ok, result}}), do: {:ok, result}
  defp normalize({:ok, {:error, reason}}), do: {:error, reason}
  defp normalize({:ok, result}), do: {:ok, result}

  defp normalize({:error, {:circuit_open, retry_after}}),
    do: {:error, {:circuit_open, retry_after}}

  defp normalize({:error, :circuit_breaker_unavailable}),
    do: {:error, :circuit_breaker_unavailable}

  defp normalize({:error, %Ecto.MultipleResultsError{}}), do: {:error, :multiple_results}
  defp normalize({:error, %Postgrex.Error{}}), do: {:error, :database_connection_failed}

  defp normalize({:error, {:exit, {:shutdown, _}}}),
    do: {:error, :database_connection_pool_shutdown}

  defp normalize({:error, {:exit, reason}}), do: {:error, {:exit, reason}}
  defp normalize({:error, _other}), do: {:error, :database_error}

  # normalize_raw: return raw values instead of tuples (for all/one compatibility)
  # Unwrap the breaker's {:ok, result} and extract the actual value
  defp normalize_raw({:ok, result}), do: result
  # If circuit breaker is unavailable, raise with the error so callers get
  # an exception like they would from a normal Ecto repo
  defp normalize_raw({:error, reason}) do
    raise "Database unavailable (circuit breaker: #{inspect(reason)})"
  end

  defmacro __using__(opts) do
    quote do
      use Ecto.Repo, unquote(opts)

      alias BotArmyLibraryRuntime.Ecto.CircuitBreakerRepo

      @doc """
      Merges runtime DATABASE_URL config over the compiled config.
      """
      def init(_type, opts) do
        {:ok, Keyword.merge(opts, CircuitBreakerRepo.runtime_config())}
      end

      # Deliberately does not wrap get/3: bots already call Repo.get and expect
      # a struct or nil, so wrapping it would change every call site.
      defoverridable all: 2, one: 2, insert: 2, update: 2, delete: 2, transaction: 2

      def all(queryable, opts) do
        CircuitBreakerRepo.guard_raw(fn -> super(queryable, opts) end)
      end

      def one(queryable, opts) do
        CircuitBreakerRepo.guard_raw(fn -> super(queryable, opts) end)
      end

      def insert(changeset, opts) do
        CircuitBreakerRepo.guard(fn -> super(changeset, opts) end)
      end

      def update(changeset, opts) do
        CircuitBreakerRepo.guard(fn -> super(changeset, opts) end)
      end

      def delete(struct, opts) do
        CircuitBreakerRepo.guard(fn -> super(struct, opts) end)
      end

      def transaction(fun, opts) do
        CircuitBreakerRepo.guard(fn -> super(fun, opts) end)
      end
    end
  end

  @doc """
  Config parsed from `DATABASE_URL`, or `[]` when it is unset.
  """
  def runtime_config do
    # parse_url/1 returns a keyword list and raises Ecto.InvalidURLError on bad
    # input — it has no {:ok, _} / :error form.
    case System.get_env("DATABASE_URL") do
      nil -> []
      url -> Ecto.Repo.Supervisor.parse_url(url)
    end
  end
end
