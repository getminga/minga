defmodule MingaAgent.ToolApproval.Preview do
  @moduledoc """
  Structured, editor-safe preview shown on an inline tool approval card.
  """

  @typedoc "Structured preview kind for an approval card."
  @type kind :: :diff | :command | :target | :args

  @typedoc "A public approval preview rendered by editor frontends."
  @type t :: %__MODULE__{
          kind: kind(),
          summary: String.t(),
          lines: [String.t()],
          creates_file?: boolean()
        }

  # The JSON presentation contract stays kind, summary and lines; creates_file? is an editor-side fact.
  @derive {JSON.Encoder, only: [:kind, :summary, :lines]}
  @enforce_keys [:kind, :summary, :lines]
  defstruct [:kind, :summary, :lines, creates_file?: false]

  @doc """
  Creates an approval preview.

  `creates_file?: true` says a `:diff` preview's target did not exist when the request was presented, so the request creates it rather than replacing it.
  """
  @spec new(kind(), String.t(), [String.t()], keyword()) :: t()
  def new(kind, summary, lines, opts \\ [])
      when kind in [:diff, :command, :target, :args] and is_binary(summary) and is_list(lines) do
    %__MODULE__{
      kind: kind,
      summary: summary,
      lines: lines,
      creates_file?: kind == :diff and Keyword.get(opts, :creates_file?, false) == true
    }
  end
end
