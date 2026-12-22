defmodule Mojentic.MixProject do
  use Mix.Project

  @version "4.0.1"
  @source_url "https://github.com/svetzal/mojentic-ex"

  def project do
    [
      app: :mojentic,
      version: @version,
      elixir: "~> 1.15",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      dialyzer: [
        plt_local_path: "priv/plts",
        plt_core_path: "priv/plts",
        plt_add_apps: if(Mix.env() == :test, do: [:ex_unit], else: [])
      ],
      description: "An LLM integration framework for Elixir",
      package: package(),
      name: "Mojentic",
      source_url: @source_url,
      docs: docs(),
      test_coverage: [
        summary: [threshold: 80],
        ignore_modules: [
          # Example modules don't need test coverage
          Mojentic.Examples.React.DecisioningAgent,
          Mojentic.Examples.React.SummarizationAgent,
          Mojentic.Examples.React.ThinkingAgent,
          Mojentic.Examples.React.ToolCallAgent,
          Mojentic.Examples.React.OutputAgent,
          Mojentic.Examples.React.Events,
          Mojentic.Examples.React.Events.FailureOccurred,
          Mojentic.Examples.React.Events.FinishAndSummarize,
          Mojentic.Examples.React.Events.InvokeDecisioning,
          Mojentic.Examples.React.Events.InvokeThinking,
          Mojentic.Examples.React.Events.InvokeToolCall,
          Mojentic.Examples.React.Models,
          Mojentic.Examples.React.Models.CurrentContext,
          Mojentic.Examples.React.Models.NextAction,
          Mojentic.Examples.React.Models.Plan,
          Mojentic.Examples.React.Models.ThoughtActionObservation,
          # WebSocket infrastructure — requires live network to exercise
          Mojentic.Realtime.MintTransport,
          Mojentic.Realtime.OpenAIGateway
        ]
      ]
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      # HTTP client
      {:req, "~> 0.7"},

      # JSON
      {:jason, "~> 1.4"},

      # WebSocket transport for the realtime voice broker
      {:mint, "~> 1.9"},
      {:mint_web_socket, "~> 1.0"},
      {:castore, "~> 1.0"},

      # UUID generation
      {:elixir_uuid, "~> 1.2"},

      # Tokenization (Hugging Face tokenizers via Rustler NIF)
      {:tokenizers, "~> 0.5"},
      {:tiktoken, "~> 0.4.2"},

      # Development and testing
      {:mox, "~> 1.0", only: :test},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:sobelow, "~> 0.20", only: [:dev, :test], runtime: false},

      # AI Assistant
      {:igniter, "~> 0.9", only: [:dev]},
      {:usage_rules, "~> 1.2", only: [:dev]}
    ]
  end

  defp package do
    [
      maintainers: ["Stacey Vetzal"],
      licenses: ["MIT"],
      links: %{
        "GitHub" => @source_url
      },
      files: ~w(lib .formatter.exs mix.exs README.md LICENSE.md)
    ]
  end

  defp docs do
    [
      main: "introduction",
      source_ref: "v#{@version}",
      source_url: @source_url,
      extras: [
        "README.md": [title: "Overview"],
        "guides/introduction.md": [title: "Introduction"],
        "guides/getting_started.md": [title: "Getting Started"],
        "guides/broker.md": [title: "Broker Guide"],
        "guides/tool_usage.md": [title: "Tool Usage"],
        "guides/parallel_tools.md": [title: "Parallel Tools"],
        "guides/realtime.md": [title: "Realtime Voice"],
        "guides/file_tools.md": [title: "Example: File Tools"],
        "guides/task_management.md": [title: "Example: Task Management"],
        "guides/web_search.md": [title: "Example: Web Search"],
        "guides/structured_output.md": [title: "Structured Output"],
        "guides/chat_sessions.md": [title: "Chat Sessions"],
        "guides/streaming.md": [title: "Streaming"],
        "guides/embeddings.md": [title: "Embeddings"],
        "guides/openai.md": [title: "OpenAI Gateways"],
        "guides/openai_model_registry.md": [title: "OpenAI Model Registry"],
        "guides/omlx.md": [title: "oMLX Gateway"],
        "AGENTS.md": [title: "AI Assistant Guidelines"]
      ],
      groups_for_extras: [
        "Use Cases": [
          "guides/chat_sessions.md",
          "guides/structured_output.md",
          "guides/simple_recursive_agent.md"
        ],
        Examples: [
          "guides/file_tools.md",
          "guides/task_management.md",
          "guides/web_search.md"
        ],
        Guides: ~r/guides\//,
        "Project Info": ["README.md", "AGENTS.md"]
      ],
      groups_for_modules: [
        Core: [
          Mojentic,
          Mojentic.Error
        ],
        "LLM Integration": [
          Mojentic.LLM.Broker,
          Mojentic.LLM.Gateway,
          Mojentic.LLM.GatewayResponse,
          Mojentic.LLM.Message,
          Mojentic.LLM.ToolCall,
          Mojentic.LLM.CompletionConfig
        ],
        Gateways: [
          Mojentic.LLM.Gateways.Ollama,
          Mojentic.LLM.Gateways.OMLX,
          Mojentic.LLM.Gateways.OpenAI,
          Mojentic.LLM.Gateways.OpenAIChatCompletions,
          Mojentic.LLM.Gateways.TokenizerGateway
        ],
        Tools: [
          Mojentic.LLM.Tools.Tool,
          Mojentic.LLM.Tools.DateResolver,
          Mojentic.LLM.Tools.CurrentDateTime,
          Mojentic.LLM.Tools.WebSearchTool
        ],
        "Tool Runners": [
          Mojentic.LLM.Tools.Runner,
          Mojentic.LLM.Tools.SerialToolRunner,
          Mojentic.LLM.Tools.ParallelToolRunner,
          Mojentic.LLM.Tools.RunContext
        ],
        "Realtime Voice": [
          Mojentic.Realtime.Broker,
          Mojentic.Realtime.Session,
          Mojentic.Realtime.Gateway,
          Mojentic.Realtime.OpenAIGateway,
          Mojentic.Realtime.Config,
          Mojentic.Realtime.Event,
          Mojentic.Realtime.Transport,
          Mojentic.Realtime.MintTransport,
          Mojentic.Realtime.Codec,
          Mojentic.Realtime.Schemas,
          Mojentic.Realtime.ServerVadConfig,
          Mojentic.Realtime.SemanticVadConfig
        ]
      ],
      before_closing_body_tag: &before_closing_body_tag/1
    ]
  end

  defp before_closing_body_tag(:html) do
    """
    <script src="https://cdn.jsdelivr.net/npm/mermaid@10.2.0/dist/mermaid.min.js"></script>
    <script>
      document.addEventListener("DOMContentLoaded", function () {
        mermaid.initialize({ startOnLoad: false });
        let id = 0;
        for (const codeEl of document.querySelectorAll("pre code.mermaid")) {
          const preEl = codeEl.parentElement;
          const graphDefinition = codeEl.textContent;
          const graphEl = document.createElement("div");
          const graphId = "mermaid-graph-" + id++;
          mermaid.render(graphId, graphDefinition).then(({svg, bindFunctions}) => {
            graphEl.innerHTML = svg;
            bindFunctions?.(graphEl);
            preEl.insertAdjacentElement("afterend", graphEl);
            preEl.remove();
          });
        }
      });
    </script>
    """
  end

  defp before_closing_body_tag(_), do: ""
end
