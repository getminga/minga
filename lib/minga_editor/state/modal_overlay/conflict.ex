defmodule MingaEditor.State.ModalOverlay.Conflict do
  @moduledoc """
  The confirmation for a buffer whose file has changed on disk. Its owner identifies the buffer, and its generation identifies the offered choices when the frontend sends a click.
  """

  @type reason :: :external | :file_changed | :deleted
  @type request :: :reload | :acknowledge_disk_change | :force_save
  @type choice :: {request(), String.t(), String.t()}

  @reload {:reload, "Reload", "r"}
  @keep {:acknowledge_disk_change, "Keep edits", "k"}
  @force_save {:force_save, "Force save", "f"}
  @max_prompt_bytes 255

  @type t :: %__MODULE__{
          buffer: pid(),
          path: String.t(),
          owner: pid(),
          opened_at: integer(),
          reason: reason(),
          generation: non_neg_integer(),
          notice: String.t() | nil
        }

  @enforce_keys [:buffer, :path, :owner]
  defstruct [:buffer, :path, :owner, opened_at: 0, reason: :external, generation: 0, notice: nil]

  @doc "Builds a conflict payload for the affected buffer and file."
  @spec new(pid(), String.t(), keyword()) :: t()
  def new(buffer, path, opts \\ []) when is_pid(buffer) and is_binary(path) do
    %__MODULE__{
      buffer: buffer,
      path: path,
      owner: Keyword.get(opts, :owner, buffer),
      opened_at: Keyword.get(opts, :opened_at, 0),
      reason: Keyword.get(opts, :reason, :external),
      generation: Keyword.get(opts, :generation, 0),
      notice: Keyword.get(opts, :notice)
    }
  end

  @doc "Names the changed file within the minibuffer's wire limit."
  @spec question(t()) :: String.t()
  def question(%__MODULE__{path: path, reason: reason}) do
    prefix =
      case reason do
        :external -> "Changed on disk: "
        :file_changed -> "Changed on disk during auto-save: "
        :deleted -> "Deleted on disk during auto-save: "
      end

    name = path |> Path.basename() |> String.replace_invalid()
    limit = @max_prompt_bytes - byte_size(prefix)

    label =
      if byte_size(name) <= limit,
        do: name,
        else: String.byte_slice(name, 0, limit - byte_size("…")) <> "…"

    prefix <> label
  end

  @doc "Returns the offered requests with their labels and shortcut keys."
  @spec choices(t()) :: [choice()]
  def choices(%__MODULE__{reason: :external}), do: [@reload, @keep]
  def choices(%__MODULE__{reason: :file_changed}), do: [@force_save, @reload]
  def choices(%__MODULE__{reason: :deleted}), do: [@force_save, @keep]

  @doc "Looks up an offered request by its displayed label."
  @spec request_for_label(t(), binary()) :: {:ok, request()} | {:error, :not_found}
  def request_for_label(%__MODULE__{} = conflict, label) do
    case List.keyfind(choices(conflict), label, 1) do
      {request, _label, _key} -> {:ok, request}
      nil -> {:error, :not_found}
    end
  end

  @doc "Looks up an offered request by its displayed shortcut."
  @spec key_request(t(), non_neg_integer()) :: request() | nil
  def key_request(%__MODULE__{} = conflict, cp) do
    Enum.find_value(choices(conflict), fn
      {request, _label, <<^cp::utf8>>} -> request
      _choice -> nil
    end)
  end

  @doc "Updates the error notice for this admitted conflict without replacing its choices."
  @spec with_notice(t(), String.t()) :: t()
  def with_notice(%__MODULE__{} = conflict, notice) when is_binary(notice) do
    %{conflict | notice: notice}
  end
end
