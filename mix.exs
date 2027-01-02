defmodule Engram.MixProject do
  use Mix.Project

  def project do
    [
      app: :engram,
      # x-release-please-start-version
      version: "0.142.0",
      # x-release-please-end-version
      # 1.16+: Engram.Text uses String.replace_invalid/1.
      elixir: "~> 1.16",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps(),
      package: package(),
      listeners: [Phoenix.CodeReloader],
      releases: releases(),
      dialyzer: [
        ignore_warnings: ".dialyzer_ignore.exs",
        plt_file: {:no_warn, "priv/plts/dialyzer.plt"},
        plt_add_apps: [:mix, :ex_unit],
        flags: [
          :unmatched_returns,
          :error_handling,
          :underspecs,
          :missing_return,
          :extra_return
        ]
      ]
    ]
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {Engram.Application, []},
      # opentelemetry_exporter + opentelemetry listed (in dep order) so OTP
      # loads/starts them deterministically in EVERY env — not just the prod
      # release via releases/0. Without this, `mix test`/dev boot the SDK as a
      # normal start-dep and a transient code-load hiccup in the SDK's start/2
      # (installing text_map_propagators) aborts the whole suite. Tracing stays
      # off in test/dev via `traces_exporter: :none`, so no behavior change.
      extra_applications: [:logger, :runtime_tools, :opentelemetry_exporter, :opentelemetry]
    ]
  end

  def cli do
    [
      preferred_envs: [precommit: :test]
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Release app-boot-order overrides. `opentelemetry_exporter` must boot
  # before `opentelemetry` (its dependency), and `opentelemetry` is marked
  # `:temporary` so an SDK crash cannot take down the whole release.
  defp releases do
    [
      engram: [
        applications: [opentelemetry_exporter: :permanent, opentelemetry: :temporary]
      ]
    ]
  end

  defp package do
    [
      name: "engram",
      licenses: ["PolyForm-Small-Business-1.0.0"],
      links: %{"Source" => "https://github.com/engram-app/Engram"}
    ]
  end

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      # Phoenix
      {:phoenix, "~> 1.8.5"},
      {:phoenix_html, "~> 4.1"},
      {:phoenix_live_view, "~> 1.1"},
      {:phoenix_ecto, "~> 4.5"},
      {:ecto_sql, "~> 3.13"},
      {:postgrex, "~> 0.20"},
      {:uuidv7, "~> 1.0"},
      {:bandit, "~> 1.5"},
      {:dns_cluster, "~> 0.3.0"},

      # OpenAPI 3.0 spec generated from controller annotations; served at
      # GET /api/openapi and dumped to openapi.json (drift-gated in CI).
      {:open_api_spex, "~> 3.21"},

      # Auth
      {:joken, "~> 2.6"},
      {:joken_jwks, "~> 1.7"},
      {:bcrypt_elixir, "~> 4.0"},

      # Job queue
      {:oban, "~> 2.18"},

      # YAML parsing and generation for frontmatter codec
      {:yaml_elixir, "~> 2.11"},
      # yaml_elixir's parser, called directly by Notes.Frontmatter: its nodes
      # still have the key order that a YamlElixir map has lost.
      {:yamerl, "~> 0.10"},
      # Test-only: the oracle the canonical Rust emit is diffed against
      # (frontmatter_canonical_test.exs). Prod renders in Rust (#3036).
      {:ymlr, "~> 5.1", only: :test},

      # Yjs CRDT engine (Rust `yrs` via Rustler NIF). Stock Hex release with
      # precompiled binaries — NO fork, NO DirtyCpu (Gate 0 spike proved
      # bounded docs stay under the 1ms NIF budget). v1 wire format only.
      {:y_ex, "~> 0.15.0"},

      # Email template rendering (MJML → responsive HTML, via mrml Rust NIF)
      {:mjml, "~> 6.0"},

      # HTTP client (Qdrant, Voyage AI) AND, via `config :ex_aws, :http_client,
      # Engram.Aws.ReqClient` (config.exs), every S3/KMS call.
      #
      # On 0.7.x rather than 0.6.x as of #1252/#1256. The 0.6 ceiling that used
      # to live here was justified by a WRONG diagnosis (it blamed req 0.7's
      # removal of the `run_finch` / `put_plug` step API — `ExAws.Request.Req`
      # never touched those; it is twenty lines of high-level `Req.request/1`).
      #
      # The real break: req 0.7 upgrades an explicit `method: :get` to POST
      # whenever a non-nil `:body` is present, and `ExAws.Request.Req` always
      # passes "" rather than nil. So every S3 GetObject left as a POST —
      # uploads kept returning 200 while every download failed. That asymmetry
      # is why it read as a flake. `Engram.Aws.ReqClient` normalises "" to nil
      # for :get/:head and delegates; see that module and its test.
      #
      # THREE-component "~> 0.7.1" is deliberate: it means ">= 0.7.1 and
      # < 0.8.0". A two-component "~> 0.7" would mean "< 1.0.0" and admit 0.8.x
      # unreviewed. Nothing upstream protects us here — ex_aws 2.7.0 declares
      # `{:req, "~> 0.5.10 or ~> 0.6 or ~> 1.0"}`, which permits almost
      # anything, so the bound has to be ours.
      {:req, "~> 0.7.1"},

      # Finch: the HTTP/2-capable client (Mint-based) that Req rides on. Used
      # directly by Engram.Observability.SentryFinchClient and by ex_aws via
      # ExAws.Request.Req. This is the backend's single HTTP stack: no hackney.
      {:finch, "~> 0.23"},

      # Rate limiting
      {:hammer, "~> 7.3"},

      # Telemetry & logging
      {:logger_json, "~> 7.0"},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.0"},
      {:prom_ex, "~> 1.11"},
      {:gettext, "~> 1.0"},
      {:jason, "~> 1.2"},

      # OpenTelemetry (traces). Boot order is enforced by the release
      # app-order override in `releases/0` (exporter :permanent so it boots
      # first, opentelemetry :temporary so an SDK crash cannot take the node
      # down). Listed exporter-first here only to match, for readability.
      {:opentelemetry_exporter, "~> 1.10"},
      {:opentelemetry, "~> 1.7"},
      {:opentelemetry_api, "~> 1.5"},
      {:opentelemetry_phoenix, "~> 2.0"},
      {:opentelemetry_bandit, "~> 0.3"},
      {:opentelemetry_ecto, "~> 1.2"},

      # Error reporting (no-op when SENTRY_DSN is unset, i.e. in dev/test
      # and self-host)
      {:sentry, "~> 14.0"},

      # S3 storage (MinIO local, Tigris prod)
      {:ex_aws, "~> 2.5"},
      {:ex_aws_s3, "~> 2.5"},
      {:ex_aws_kms, "~> 2.4"},
      {:sweet_xml, "~> 0.7"},

      # Streaming zip writer — used by Engram.Accounts.Export.Streamer to
      # build account-export archives on the fly without buffering vault
      # contents in memory.
      {:zstream, "~> 0.6"},

      # Loader for the precompiled NIFs of mjml and y_ex. mjml pins ~> 0.9.0;
      # the override keeps 0.10.x, which mjml loads with fine.
      {:rustler_precompiled, "~> 0.10.0", override: true},

      # In-house NIFs (native/engram_native): CPU hot paths ported to Rust.
      # Compiled from source, so the release builder needs a Rust toolchain.
      # Matches the crate's rustler version (Cargo.toml).
      {:rustler, "~> 0.38", runtime: false},

      # Test
      {:ex_machina, "~> 2.8", only: :test},
      {:mox, "~> 1.1", only: :test},
      {:bypass, "~> 2.1", only: :test},
      # Validates the MCP server card against the upstream JSON Schema (2020-12).
      {:jsv, "~> 0.28.1", only: :test},
      {:stream_data, "~> 1.1", only: [:test, :dev]},

      # Quality tooling (dev/test only — never loaded in prod release)
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:sobelow, "~> 0.20.0", only: [:dev, :test], runtime: false},

      # Tidewave MCP — runtime introspection of the running dev app
      # (project_eval, DB queries, logs). Dev-only: it is RCE by design
      # and is mounted in the endpoint behind a code_reloading? guard.
      {:tidewave, "~> 0.9.0", only: :dev}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to install project dependencies and perform other setup tasks, run:
  #
  #     $ mix setup
  #
  # See the documentation for `Mix` for more info on aliases.
  defp aliases do
    [
      # The one place for these flags (CI, pre-push and skip regeneration all
      # go through `mix sobelow`; `.sobelow-conf` cannot set the engine).
      # 0.20's default `next` engine exits 0 when a rule crashes and refuses
      # `--mark-skip-all` on this repo's partial scan.
      sobelow: "sobelow --engine legacy --private",
      setup: ["deps.get", "ecto.setup"],
      # `engram.prepare_database` mirrors the prod `entrypoint.sh`:
      # cluster-level role/grant bootstrap runs BEFORE migrations so
      # the baseline dump's GRANT statements to engram_app resolve.
      "ecto.setup": [
        "ecto.create",
        "engram.prepare_database",
        # The migrations, then the owner-run boot drops (Engram.Release.migrate/0).
        "engram.migrate",
        "run priv/repo/seeds.exs"
      ],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: [
        "ecto.create --quiet",
        "engram.prepare_database",
        "engram.migrate",
        # Test env only (test/support): the contracts and prod's ACL on
        # `public`, so the suite runs on the shape prod runs on.
        "engram.prod_shape",
        "test"
      ],
      precommit: ["compile --warnings-as-errors", "deps.unlock --unused", "format", "test"],
      "assets.deploy": ["phx.digest"]
    ]
  end
end
