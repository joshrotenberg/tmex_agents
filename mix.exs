defmodule TmexAgents.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/joshrotenberg/tmex_agents"

  def project do
    [
      app: :tmex_agents,
      version: @version,
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      deps: deps(),
      description: "Drive agent TUIs (Claude Code first) through tmux from Elixir.",
      package: package(),
      source_url: @source_url,
      docs: [main: "readme", extras: ["README.md", "docs/design.md"]]
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto],
      mod: {TmexAgents.Application, []}
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib priv mix.exs README.md LICENSE docs)
    ]
  end

  defp deps do
    [
      # tmex 0.1.0 is not on hex.pm yet (release PR open); switch to {:tmex, "~> 0.1"} once published.
      {:tmex, github: "joshrotenberg/tmex", branch: "main"}
    ]
  end
end
