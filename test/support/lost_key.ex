defmodule Engram.LostKey do
  @moduledoc """
  Loses one load of a user's key at a time. The key is wrapped by a fake KMS
  and never cached, so every use of it asks the fake, and a test can fail
  load 0, then load 1, and so on until the call under test makes fewer loads.

  Swaps global config: for `async: false` tests. The stub is a plain Mox stub,
  so a test that runs work in another process allows it or sets Mox global.
  """
  import ExUnit.CaptureLog, only: [with_log: 1]

  alias Engram.Accounts.User
  alias Engram.Crypto.{DekCache, DekUnavailableError}

  @typedoc "Lose load `n` alone, or it and every later one."
  @type mode :: :once | :from

  @doc "Wraps keys with the fake KMS until the test ends."
  @spec use_kms() :: :ok
  def use_kms, do: put_env(:key_provider, Engram.Crypto.KeyProvider.AwsKms)

  @doc "Every use of a key loads it, until the test ends."
  @spec no_key_cache() :: :ok
  def no_key_cache, do: put_env(:dek_cache_ttl_ms, 0)

  @doc "Every key wraps and loads."
  @spec kms_works() :: :ok
  def kms_works do
    Mox.stub(Engram.AwsKmsMock, :encrypt, fn dek, _context -> {:ok, "wrapped" <> dek} end)
    key_loads()
  end

  @doc "Every key loads. The wrap stub stays as the test set it."
  @spec key_loads() :: :ok
  def key_loads do
    Mox.stub(Engram.AwsKmsMock, :decrypt, fn "wrapped" <> dek, _context -> {:ok, dek} end)
    :ok
  end

  @doc "Fails key load `n` from now (0-based). Returns the counter of the loads made."
  @spec lose_key_load(User.t(), mode(), non_neg_integer()) :: :counters.counters_ref()
  def lose_key_load(user, mode, n) do
    DekCache.invalidate(user.id)
    calls = :counters.new(1, [])

    Mox.stub(Engram.AwsKmsMock, :decrypt, fn "wrapped" <> dek, _context ->
      :counters.add(calls, 1, 1)
      call = :counters.get(calls, 1) - 1
      lost? = if mode == :once, do: call == n, else: call >= n
      if lost?, do: {:error, :network_error}, else: {:ok, dek}
    end)

    calls
  end

  @doc """
  `run` again and again, each time losing one key load later, until it makes
  fewer loads than that. `prepare.(n)` runs with a working key and gives `run`
  its input; `check.(n, input, reply)` sees each reply, with a working key
  again. The last reply is untouched by a key failure. A raised key error is
  `{:raised, reason}`. `user` may be a function of the input.
  """
  @spec each_lost_key_load(
          User.t() | (input -> User.t()),
          mode(),
          (non_neg_integer() -> input),
          (input -> reply),
          (non_neg_integer(), input, reply | {:raised, term()} -> term())
        ) :: [reply | {:raised, term()}]
        when input: term(), reply: term()
  def each_lost_key_load(user, mode, prepare, run, check) do
    no_key_cache()
    each_lost_key_load(user, mode, prepare, run, check, 0, [])
  end

  defp each_lost_key_load(user, mode, prepare, run, check, n, replies) do
    key_loads()
    input = prepare.(n)
    owner = if is_function(user), do: user.(input), else: user
    calls = lose_key_load(owner, mode, n)

    {reply, _log} =
      with_log(fn ->
        try do
          run.(input)
        rescue
          e in DekUnavailableError -> {:raised, e.reason}
        end
      end)

    lost? = :counters.get(calls, 1) > n
    key_loads()
    check.(n, input, reply)
    replies = [reply | replies]

    if lost?,
      do: each_lost_key_load(user, mode, prepare, run, check, n + 1, replies),
      else: Enum.reverse(replies)
  end

  @doc """
  The replies of a read that are neither its full answer nor a key error
  (`key_error?`, or a raised one), each with the load that was lost.
  """
  @spec wrong_answers(User.t(), (-> term()), (term() -> boolean())) :: [
          {non_neg_integer(), term()}
        ]
  def wrong_answers(user, read, key_error? \\ fn _ -> false end) do
    key_loads()
    full = read.()

    user
    |> each_lost_key_load(:once, & &1, fn _ -> read.() end, fn _, _, _ -> :ok end)
    |> Enum.with_index(fn reply, n -> {n, reply} end)
    |> Enum.reject(fn {_n, reply} ->
      reply == full or match?({:raised, _}, reply) or key_error?.(reply)
    end)
  end

  # The value from before the test comes back, however often the test sets it.
  defp put_env(key, value) do
    if Process.put({__MODULE__, key}, true) == nil do
      before = Application.fetch_env(:engram, key)

      ExUnit.Callbacks.on_exit(fn ->
        case before do
          {:ok, old} -> Application.put_env(:engram, key, old)
          :error -> Application.delete_env(:engram, key)
        end
      end)
    end

    Application.put_env(:engram, key, value)
  end
end
