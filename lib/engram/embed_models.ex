defmodule Engram.EmbedModels do
  @moduledoc """
  Which Voyage model embeds a note's documents and a user's queries, by plan
  (chunker v5 rebuild, "model per plan").

  SaaS (`:billing_enabled`): Free embeds documents with `voyage-4-lite`,
  Starter and Pro with `voyage-4-large`; every plan embeds QUERIES with
  `voyage-4-large` (search-storage roadmap D15: +4.6% pooled quality over lite
  queries, ~36 ms p50). The voyage-4 family shares one embedding space, so
  lite and large points coexist in one collection and either query model
  searches both, with no re-embed (workspace report
  `reports/2026-10-19-rechunk-once/multilingual-model-quality.md`).

    * The DOC model follows the note OWNER's plan at embed time (ordinary
      embeds and the rebuild) and is stamped on `notes.embed_model`. Every
      reuse path (the vector cache, the chunk fingerprints and so the
      rebuild's copied and mean-pooled vectors, the dry-run estimate) takes a
      vector made by that model or a higher tier of the family
      (`reuse_models/2`), never a lower one. A kept vector's fingerprint
      still names the model that made it.
    * The QUERY model follows the SEARCHING user's plan
      (`Engram.Search.SearchProfile`), large on every plan by default; a
      `search_query_model` override wins.

  ## Plan changes re-embed nothing by themselves

    * Upgrade: the note's next edit embeds with the new model. A note left
      unedited is found by the reconcile sweep's model term and queued as a
      `RebuildStaleNote` at the lowest priority (`upgrade: true`), paced by
      the rebuild's gate (maintenance token bucket and Qdrant health) even
      when the pass is not `on`, and its Voyage tokens debit that bucket
      (`Rebuild.paced/1`).
    * Downgrade: the large vectors stay (`acceptable/1` takes any plan model
      priced at least as high as the one the plan needs). A later pass,
      including the rebuild, keeps every stored large vector
      (`reuse_models/2`) and embeds only new or changed chunks at lite.

  Self-host (billing off) and any build that cannot name its model (the test
  mock): one configured model for every note and query
  (`Engram.Indexing.embed_model/0`, `:query_embed_model`).

  ## Prices

  `price/1` is micro-USD per million tokens, from Voyage's public pricing
  page (https://docs.voyageai.com/docs/pricing, read 2026-10-21):
  voyage-4-large $0.12/M, voyage-4-lite $0.02/M. `:voyage_prices`
  overrides them. voyage-4-nano (staging, self-hosted in Ollama) is free. The rebuild ledger counts cost in voyage-4-large tokens
  (`large_tokens/2`): a lite token debits 1/6 of one.
  """

  alias Engram.Billing
  alias Engram.Indexing

  @large "voyage-4-large"
  @plan_defaults %{
    plan_doc_embed_models: %{
      free: "voyage-4-lite",
      personal: @large,
      starter: @large,
      pro: @large
    },
    plan_query_embed_models: %{free: @large, personal: @large, starter: @large, pro: @large}
  }
  @prices %{"voyage-4-large" => 120_000, "voyage-4-lite" => 20_000}

  @type tier :: Engram.Billing.LimitKeys.tier()

  @doc "The per-plan defaults by config key; an unset env var reads these (runtime.exs)."
  def plan_defaults, do: @plan_defaults

  @doc "True when models follow the plan: billing on and a nameable model."
  @spec per_plan?() :: boolean()
  def per_plan?,
    do:
      Application.get_env(:engram, :billing_enabled, false) == true and
        Indexing.embed_model() != nil

  @doc "The model a pass embeds `user`'s documents with."
  @spec doc_model(Engram.Accounts.User.t()) :: String.t() | nil
  def doc_model(user) do
    if per_plan?(),
      do: plan_model(:plan_doc_embed_models, Billing.tier(user)),
      else: Indexing.embed_model()
  end

  @doc "The query model for `user`'s plan; nil off per-plan (the global one applies)."
  @spec query_model(Engram.Accounts.User.t()) :: String.t() | nil
  def query_model(user) do
    if per_plan?(), do: plan_model(:plan_query_embed_models, Billing.tier(user))
  end

  @doc """
  Doc models a note of a `:free` or `:paid` owner may keep without a
  re-embed: its plan's, or any plan or priced API model at least as dear (a
  downgrade keeps large vectors, and so does moving a plan to a cheaper
  model: large vectors stay acceptable after every plan embeds with lite). A
  paid owner needs the cheapest of the paid plans' models, so no paid
  plan loops. On voyage-4-nano (price 0) only the plan models count, so an
  install that moves to nano still re-embeds.
  """
  @spec acceptable(:free | :paid) :: [String.t()]
  def acceptable(class) do
    models = Map.values(plan_models(:plan_doc_embed_models))

    floor =
      case class do
        :free ->
          price(plan_model(:plan_doc_embed_models, :free))

        :paid ->
          Billing.LimitKeys.paid_tiers()
          |> Enum.map(&price(plan_model(:plan_doc_embed_models, &1)))
          |> Enum.min()
      end

    family = if floor > 0, do: Map.keys(prices()), else: []

    (models ++ family) |> Enum.filter(&(price(&1) >= floor)) |> Enum.uniq()
  end

  @doc """
  Models other than `model` whose STORED vectors `user`'s notes may keep: the
  higher tiers of the family (`acceptable/1` for the owner's plan), most
  expensive first. A Free pass keeps a large vector and embeds only new or
  changed chunks with lite; a paid pass keeps nothing made by lite. [] off
  per-plan.
  """
  @spec reuse_models(Engram.Accounts.User.t(), String.t() | nil) :: [String.t()]
  def reuse_models(user, model) do
    if per_plan?() do
      class = if Billing.paid?(user), do: :paid, else: :free

      class
      |> acceptable()
      |> Enum.reject(&(&1 == model))
      |> Enum.sort_by(&price/1, :desc)
    else
      []
    end
  end

  @doc """
  True for voyage-4-nano, the open-weights member of the family, by any Ollama
  tag (`hf.co/MongoDB/voyage-4-nano-GGUF:Q8_0`, `:F16`). Only the official
  MongoDB GGUF files are in the voyage-4 space; community conversions are not.
  """
  @spec nano?(String.t() | nil) :: boolean()
  def nano?(model), do: is_binary(model) and String.contains?(model, "voyage-4-nano")

  @doc """
  Micro-USD per million tokens; an unknown model prices as voyage-4-large.
  voyage-4-nano runs on our own hardware (`Engram.Embedders.Ollama`): 0.
  """
  @spec price(String.t() | nil) :: non_neg_integer()
  def price(model) do
    if nano?(model), do: 0, else: api_price(model)
  end

  defp api_price(model) do
    prices = prices()
    Map.get(prices, model) || Map.get(prices, @large) || Map.fetch!(@prices, @large)
  end

  defp prices, do: Application.get_env(:engram, :voyage_prices, @prices)

  @doc "`tokens` of `model` as voyage-4-large tokens of equal cost, rounded up."
  @spec large_tokens(non_neg_integer(), String.t() | nil) :: non_neg_integer()
  def large_tokens(tokens, model) do
    large = price(@large)
    div(tokens * price(model) + large - 1, large)
  end

  defp plan_models(key),
    do: Map.merge(Map.fetch!(@plan_defaults, key), Application.get_env(:engram, key, %{}))

  defp plan_model(key, tier), do: Map.fetch!(plan_models(key), tier)
end
