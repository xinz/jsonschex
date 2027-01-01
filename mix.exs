defmodule JSONSchex.MixProject do
  use Mix.Project

  @source_url "https://github.com/xinz/jsonschex"
  @version "0.12.0"
  @description "An implementation of the JSON Schema specification for Elixir"

  def project do
    [
      app: :jsonschex,
      version: @version,
      elixir: "~> 1.14",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      elixirc_paths: elixirc_paths(Mix.env()),
      docs: docs(),
      description: @description,
      package: package(),
      source_url: @source_url
    ]
  end

  def elixirc_paths(:test), do: ["lib", "test/support"]
  def elixirc_paths(_), do: ["lib"]

  defp docs do
    [
      main: "readme",
      extras: [
        "README.md",
        "CHANGELOG.md",
        "guide/validation.md",
        "guide/defvalidator.md",
        "guide/fragments.md",
        "guide/loader.md",
        "guide/dialect_and_vocabulary.md",
        "guide/content_and_format.md",
        "guide/regex_validation.md",
        "guide/performance.md",
        "guide/feature_matrix.md",
        "guide/test_suite.md"
      ],
      groups_for_extras: [
        "Getting Started": [
          "guide/validation.md",
          "guide/defvalidator.md"
        ],
        "Schemas and References": [
          "guide/fragments.md",
          "guide/loader.md",
          "guide/dialect_and_vocabulary.md"
        ],
        "Validation Behavior": [
          "guide/content_and_format.md",
          "guide/regex_validation.md"
        ],
        "Performance and Compatibility": [
          "guide/performance.md",
          "guide/feature_matrix.md",
          "guide/test_suite.md"
        ]
      ],
      groups_for_modules: [
        "Public API": [
          JSONSchex,
          JSONSchex.Ref,
          JSONSchex.Schema,
          JSONSchex.Sigil
        ],
        Types: [
          JSONSchex.Types,
          JSONSchex.Types.Schema,
          JSONSchex.Types.Rule,
          JSONSchex.Types.Error,
          JSONSchex.Types.ErrorContext,
          JSONSchex.Types.ValidationContext,
          JSONSchex.ErrorFormatter
        ],
        Compiler: [
          JSONSchex.Compiler,
          JSONSchex.StaticCompiler,
          JSONSchex.Compiler.ECMARegex,
          JSONSchex.Compiler.Predicates,
          JSONSchex.Compiler.Predicates.MultipleOf
        ],
        Validator: [
          JSONSchex.Validator,
          JSONSchex.Validator.Rules,
          JSONSchex.Validator.Keywords,
          JSONSchex.Validator.Reference
        ],
        Formats: [
          JSONSchex.Formats,
          JSONSchex.Formats.DateTime,
          JSONSchex.Formats.Email,
          JSONSchex.Formats.Hostname,
          JSONSchex.Formats.IP,
          JSONSchex.Formats.Regex,
          JSONSchex.Formats.URITemplate
        ],
        Internal: [
          JSONSchex.Guards,
          JSONSchex.PredefinedPattern,
          JSONSchex.ScopeScanner,
          JSONSchex.URIUtil
        ],
        Draft202012: [
          JSONSchex.Draft202012.Vocabulary,
          JSONSchex.Draft202012.Schemas,
          JSONSchex.Draft202012.Dialect,
        ],
        Draft7: [
          JSONSchex.Draft7.Dialect,
          JSONSchex.Draft7.Schemas
        ]
      ],
      nest_modules_by_prefix: [
        JSONSchex.Types,
        JSONSchex.Compiler,
        JSONSchex.Validator,
        JSONSchex.Formats,
        JSONSchex.Draft202012,
        JSONSchex.Draft7
      ]
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{
        "GitHub" => @source_url,
        "Changelog" => "#{@source_url}/blob/main/CHANGELOG.md"
      },
      files: ~w(lib .formatter.exs mix.exs README.md LICENSE.md)
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger]
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:ex_json_pointer, "~> 0.11.1"},
      {:jason, "~> 1.4", optional: true},
      {:decimal, "~> 3.2", optional: true},
      {:idna, "~> 8.0", optional: true},
      {:ex_doc, ">= 0.0.0", only: :dev, runtime: false}
    ]
  end

  defp aliases do
    [
      "hex.build": [&with_hex_readme("hex.build", &1)],
      "hex.publish": [&with_hex_readme("hex.publish", &1)]
    ]
  end

  defp with_hex_readme(task, args) do
    original = File.read!("README.md")

    rewritten =
      Regex.replace(
        ~r/\]\(guide\/([a-z0-9_-]+)\.md(#[^)]*)?\)/,
        original,
        "](https://jsonschex.hexdocs.pm/\\1.html\\2)"
      )

    try do
      File.write!("README.md", rewritten)
      Mix.Task.run(task, args)
    after
      File.write!("README.md", original)
    end
  end
end
