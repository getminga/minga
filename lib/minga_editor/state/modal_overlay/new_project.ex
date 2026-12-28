defmodule MingaEditor.State.ModalOverlay.NewProject do
  @moduledoc """
  Modal-overlay payload for the window-level New project dialog (#6093).

  Delegates path validation (`Trust.broad?/1`, empty, `~`, `/`, volume roots, relative paths, non-directory paths) and error formatting directly to `MingaAgent.WorkingFolder.validate_move_target/1` and `MingaEditor.Agent.ProjectMove.format_error/1`.
  """

  alias Minga.UserPaths
  alias MingaAgent.WorkingFolder
  alias MingaEditor.Agent.ProjectMove

  @type owner :: :global | Minga.Extension.CallbackInvoker.source()

  @type t :: %__MODULE__{
          path_text: String.t(),
          resolved_path: String.t(),
          error: String.t(),
          status_text: String.t(),
          create_hint: String.t(),
          is_existing_git?: boolean(),
          submitting?: boolean(),
          can_submit?: boolean(),
          owner: owner(),
          opened_at: integer(),
          attempt: reference() | nil,
          generation: non_neg_integer(),
          acknowledged_edit_seq: non_neg_integer()
        }

  defstruct path_text: "",
            resolved_path: "",
            error: "",
            status_text: "",
            create_hint: "",
            is_existing_git?: false,
            submitting?: false,
            can_submit?: false,
            owner: :global,
            opened_at: 0,
            attempt: nil,
            generation: 0,
            acknowledged_edit_seq: 0

  @doc "Creates a new New project modal payload, validating `initial_path` when non-empty."
  @spec new(keyword()) :: t()
  def new(opts \\ []) do
    initial_path = Keyword.get(opts, :path_text, "")

    %__MODULE__{
      owner: Keyword.get(opts, :owner, :global),
      opened_at: Keyword.get(opts, :opened_at, 0),
      generation: initial_generation()
    }
    |> update_path(initial_path)
  end

  @doc "Replaces `path_text` and refreshes derived resolution, existing-git detection, and validation error. Keeps `generation` unchanged and records `edit_seq` when positive. Ignored while submitting."
  @spec update_path(t(), String.t(), non_neg_integer()) :: t()
  def update_path(payload, text, edit_seq \\ 0)
  def update_path(%__MODULE__{submitting?: true} = payload, _text, _edit_seq), do: payload

  def update_path(%__MODULE__{} = payload, text, edit_seq)
      when is_binary(text) and is_integer(edit_seq) and edit_seq in 0..0xFFFF_FFFF do
    trimmed = String.trim(text)
    ack = if(edit_seq > 0, do: edit_seq, else: payload.acknowledged_edit_seq)

    if trimmed == "" do
      %{
        payload
        | path_text: text,
          resolved_path: "",
          error: "",
          status_text: "",
          create_hint: "",
          is_existing_git?: false,
          submitting?: false,
          can_submit?: false,
          attempt: nil,
          acknowledged_edit_seq: ack
      }
    else
      validate_non_empty(
        %{
          payload
          | path_text: text,
            submitting?: false,
            attempt: nil,
            acknowledged_edit_seq: ack
        },
        trimmed
      )
    end
  end

  @doc "Marks the modal as currently creating/opening the project and bumps `generation`."
  @spec submitting(t()) :: t()
  def submitting(%__MODULE__{} = payload) do
    %{
      payload
      | submitting?: true,
        can_submit?: false,
        error: "",
        attempt: make_ref(),
        generation: next_generation(payload.generation),
        acknowledged_edit_seq: 0
    }
  end

  @doc "Records a creation error returned asynchronously by `ProjectMove` and bumps `generation`."
  @spec fail(t(), String.t()) :: t()
  def fail(%__MODULE__{} = payload, message) when is_binary(message) do
    %{
      payload
      | submitting?: false,
        can_submit?: false,
        error: message,
        attempt: nil,
        generation: next_generation(payload.generation),
        acknowledged_edit_seq: 0
    }
  end

  @spec initial_generation() :: pos_integer()
  defp initial_generation do
    Integer.mod(System.unique_integer([:positive, :monotonic]), 0xFFFF_FFFF) + 1
  end

  @spec next_generation(non_neg_integer()) :: pos_integer()
  defp next_generation(current) when current >= 0xFFFF_FFFF, do: 1
  defp next_generation(current), do: current + 1

  @spec validate_non_empty(t(), String.t()) :: t()
  defp validate_non_empty(payload, trimmed) do
    case WorkingFolder.validate_move_target(trimmed) do
      {:ok, {:create, canonical}} ->
        display = UserPaths.collapse_home(canonical)

        %{
          payload
          | resolved_path: display,
            error: "",
            status_text: "Creates #{display}",
            create_hint: "",
            is_existing_git?: false,
            can_submit?: true
        }

      {:ok, {:existing, canonical}} ->
        display = UserPaths.collapse_home(canonical)
        git? = existing_git_repo?(canonical)

        {status, hint} =
          if git? do
            {"Existing git repository at #{display}", "git init will be skipped."}
          else
            {"Existing folder at #{display}", "Adds this folder as a project."}
          end

        %{
          payload
          | resolved_path: display,
            error: "",
            status_text: status,
            create_hint: hint,
            is_existing_git?: git?,
            can_submit?: true
        }

      {:error, reason} ->
        %{
          payload
          | resolved_path: "",
            error: ProjectMove.format_error(reason),
            status_text: "",
            create_hint: "",
            is_existing_git?: false,
            can_submit?: false
        }
    end
  end

  @spec existing_git_repo?(String.t()) :: boolean()
  defp existing_git_repo?(canonical) do
    File.exists?(Path.join(canonical, ".git"))
  end
end
