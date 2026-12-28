defmodule Minga.Config.CommandFindings do
  @moduledoc false

  alias Minga.Buffer.Cursor
  alias Minga.Config.CommandInput

  @enforce_keys [:input_id, :title, :rows]
  defstruct [:input_id, :title, :rows]

  @type row :: %{
          line: non_neg_integer(),
          column: non_neg_integer(),
          message: String.t()
        }
  @opaque t :: %__MODULE__{input_id: reference(), title: String.t(), rows: [row()]}
  @type outcome :: :no_result | {:ok, String.t(), [row()]} | {:error, term()}

  @doc "Builds a return value for the command runner without publishing or visiting its rows."
  @spec new(CommandInput.t(), String.t(), [row()]) :: t() | {:error, :wrong_input}
  def new(input, title, rows) do
    case CommandInput.fetch_id(input) do
      {:ok, input_id} -> %__MODULE__{input_id: input_id, title: title, rows: rows}
      :error -> {:error, :wrong_input}
    end
  end

  @doc "Checks the callback result against the same immutable input the callback received."
  @spec validate(CommandInput.t(), term()) :: outcome()
  def validate(input, %__MODULE__{input_id: id, title: title, rows: rows}) do
    with :ok <- validate_input(input, id),
         :ok <- validate_title(title),
         {:ok, text} <- CommandInput.content(input),
         {:ok, rows} <- validate_rows(rows, text) do
      {:ok, :binary.copy(title), rows}
    end
  end

  def validate(_input, {:error, _reason} = error), do: error
  def validate(_input, _other), do: :no_result

  @spec validate_input(CommandInput.t(), reference()) :: :ok | {:error, :wrong_input}
  defp validate_input(input, id) do
    if CommandInput.fetch_id(input) == {:ok, id}, do: :ok, else: {:error, :wrong_input}
  end

  @spec validate_title(term()) :: :ok | {:error, :invalid_title}
  defp validate_title(title) do
    if label?(title), do: :ok, else: {:error, :invalid_title}
  end

  @spec validate_rows(term(), String.t()) :: {:ok, [row()]} | {:error, term()}
  defp validate_rows([], _text), do: {:ok, []}

  defp validate_rows(rows, text) when is_list(rows) do
    lines = text |> :binary.split("\n", [:global]) |> List.to_tuple()

    rows
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {row, number}, {:ok, validated} ->
      case validate_row(row, lines) do
        {:ok, row} -> {:cont, {:ok, [row | validated]}}
        {:error, reason} -> {:halt, {:error, {:invalid_row, number, reason}}}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      {:error, _reason} = error -> error
    end
  end

  defp validate_rows(_rows, _text), do: {:error, :invalid_rows}

  @spec validate_row(term(), tuple()) :: {:ok, row()} | {:error, :shape | :position | :message}
  defp validate_row(%{line: line, column: column, message: message} = row, lines)
       when map_size(row) == 3 and is_integer(line) and line >= 0 and is_integer(column) and
              column >= 0 do
    cond do
      line >= tuple_size(lines) or not Cursor.caret_boundary?(elem(lines, line), column) ->
        {:error, :position}

      not label?(message) ->
        {:error, :message}

      true ->
        # A substring supplied by the callback can share storage with the entire snapshot.
        {:ok, %{row | message: :binary.copy(message)}}
    end
  end

  defp validate_row(_row, _lines), do: {:error, :shape}

  @spec label?(term()) :: boolean()
  defp label?(label) do
    is_binary(label) and String.valid?(label) and String.trim(label) != "" and
      not Regex.match?(~r/[\p{Cc}\p{Zl}\p{Zp}]/u, label)
  end
end
