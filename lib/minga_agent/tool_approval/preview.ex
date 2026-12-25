defmodule MingaAgent.ToolApproval.Preview do
  @moduledoc """
  Structured, editor-safe preview shown on an inline tool approval card.

  A `:diff` preview also carries editor-side facts about the change it samples: `numbers`, the file line number of each of `lines` (0 for a line that is not a file line, such as `file: path` or a note), and `added` and `removed`, the exact counts of added and removed lines in the whole change, which a bounded sample cannot show by itself.
  """

  @typedoc "Structured preview kind for an approval card."
  @type kind :: :diff | :command | :target | :args

  @typedoc "Structured destination status for a `move_to_project` target preview."
  @type move_status :: :existing | :create | :refused

  @typedoc "A public approval preview rendered by editor frontends."
  @type t :: %__MODULE__{
          kind: kind(),
          summary: String.t(),
          lines: [String.t()],
          creates_file?: boolean(),
          move_status: move_status() | nil,
          numbers: [non_neg_integer()],
          added: non_neg_integer(),
          removed: non_neg_integer()
        }

  # The JSON presentation contract stays kind, summary and lines; the rest are editor-side facts.
  @derive {JSON.Encoder, only: [:kind, :summary, :lines]}
  @enforce_keys [:kind, :summary, :lines]
  defstruct [
    :kind,
    :summary,
    :lines,
    creates_file?: false,
    move_status: nil,
    numbers: [],
    added: 0,
    removed: 0
  ]

  @doc """
  Creates an approval preview.

  Options, for a `:diff` preview only:

    * `creates_file?: true` says the target did not exist when the request was presented, so the request creates it rather than replacing it.
    * `numbers:` the file line number of each line, one per line (0 when a line has none). Without it, no line is numbered.
    * `added:` and `removed:` the exact counts of added and removed lines in the whole change.

  Options, for a `:target` preview:

    * `move_status:` carries `:existing`, `:create`, or `:refused` from `move_to_project` binding resolution so UI surfaces never infer creation status from preview text.
  """
  @spec new(kind(), String.t(), [String.t()], keyword()) :: t()
  def new(kind, summary, lines, opts \\ [])
      when kind in [:diff, :command, :target, :args] and is_binary(summary) and is_list(lines) do
    diff? = kind == :diff

    %__MODULE__{
      kind: kind,
      summary: summary,
      lines: lines,
      creates_file?: diff? and Keyword.get(opts, :creates_file?, false) == true,
      move_status:
        if(kind == :target, do: normalize_move_status(Keyword.get(opts, :move_status))),
      numbers: if(diff?, do: numbers(Keyword.get(opts, :numbers, []), lines), else: []),
      added: if(diff?, do: count(Keyword.get(opts, :added, 0)), else: 0),
      removed: if(diff?, do: count(Keyword.get(opts, :removed, 0)), else: 0)
    }
  end

  @spec normalize_move_status(term()) :: move_status() | nil
  defp normalize_move_status(status) when status in [:existing, :create, :refused], do: status
  defp normalize_move_status(_other), do: nil

  @doc "The file line number of each preview line, 0 where a line has none."
  @spec line_numbers(t()) :: [non_neg_integer()]
  def line_numbers(%__MODULE__{numbers: [], lines: lines}), do: Enum.map(lines, fn _ -> 0 end)
  def line_numbers(%__MODULE__{numbers: numbers}), do: numbers

  @spec numbers([non_neg_integer()], [String.t()]) :: [non_neg_integer()]
  defp numbers(numbers, lines) when is_list(numbers) do
    if length(numbers) == length(lines) and Enum.all?(numbers, &(is_integer(&1) and &1 >= 0)),
      do: numbers,
      else: []
  end

  @spec count(term()) :: non_neg_integer()
  defp count(value) when is_integer(value) and value >= 0, do: value
  defp count(_value), do: 0
end
