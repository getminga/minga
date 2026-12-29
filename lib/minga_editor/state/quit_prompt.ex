defmodule MingaEditor.State.QuitPrompt do
  @moduledoc """
  The one question Minga asks before it quits with something at stake.

  It is shown only when you have unsaved files or Minga is working on a task. It says what is at stake and offers three answers: `s` saves every unsaved file and quits, `d` drops your unsaved edits and quits, and `esc` cancels. Neither answer discards Minga's unreviewed changes: they wait for review the next time the project opens. The one exception is a prompt `:q!` asked, because `:q!` always gives those changes up.

  `origin` says who asked. `:editor` is a quit command typed in Minga (`SPC q q`, `:q`, `:qa`). `:restart` is a restart command (`SPC q r`, `:restart`, or the `Restart Minga` menu item). `{:force_quit, buffer}` is `:q!` on the last window, which gives up `buffer`'s unsaved edits, so the prompt neither counts nor saves it. `{:application, request_id}` is the native application Quit (⌘Q, the window close button), whose correlated request waits for the answer.
  """

  @typedoc "Who asked to quit."
  @type origin ::
          :editor
          | :restart
          | {:force_quit, pid() | {:conversation, String.t()} | nil}
          | {:application, non_neg_integer()}

  @typedoc "An answer to the prompt."
  @type choice :: :save | :discard | :cancel

  @type t :: %__MODULE__{
          origin: origin(),
          unsaved: non_neg_integer(),
          working: [String.t()],
          generation: pos_integer(),
          saving: reference() | nil,
          unsaved_drafts: non_neg_integer()
        }

  @enforce_keys [:origin, :unsaved, :working, :generation]
  defstruct [:origin, :unsaved, :working, :generation, :saving, unsaved_drafts: 0]

  @choices [
    {:save, "Save all and quit", "s"},
    {:discard, "Discard and quit", "d"},
    {:cancel, "Cancel", "esc"}
  ]

  @restart_choices [
    {:save, "Save all and restart", "s"},
    {:discard, "Discard and restart", "d"},
    {:cancel, "Cancel", "esc"}
  ]

  @doc """
  Builds the prompt when something is at stake, or returns nil when nothing is.

  `unsaved` counts your unsaved files, `working` names the tasks Minga is working on, and `unsaved_drafts` counts your unsaved agent composer drafts.
  """
  @spec at_stake(origin(), non_neg_integer(), [String.t()], non_neg_integer()) :: t() | nil
  def at_stake(origin, unsaved, working, unsaved_drafts \\ 0)

  def at_stake(_origin, 0, [], 0), do: nil

  def at_stake(origin, unsaved, working, unsaved_drafts)
      when is_integer(unsaved) and unsaved >= 0 and is_list(working) and
             is_integer(unsaved_drafts) and unsaved_drafts >= 0 do
    %__MODULE__{
      origin: origin,
      unsaved: unsaved,
      working: working,
      unsaved_drafts: unsaved_drafts,
      generation: Integer.mod(System.unique_integer([:positive, :monotonic]), 0xFFFFFFFE) + 1
    }
  end

  @doc """
  The question with what is at stake, for example "Quit Minga? 2 unsaved files · Minga is working on Fix the parser."
  """
  @spec question(t()) :: String.t()
  def question(%__MODULE__{saving: ref}) when is_reference(ref), do: "Saving remote changes…"

  def question(%__MODULE__{
        origin: origin,
        unsaved: unsaved,
        working: working,
        unsaved_drafts: unsaved_drafts
      }) do
    stakes =
      Enum.reject(
        [unsaved_text(unsaved), unsaved_drafts_text(unsaved_drafts), working_text(working)],
        &is_nil/1
      )

    verb = if origin == :restart, do: "Restart Minga? ", else: "Quit Minga? "
    base = verb <> Enum.join(stakes, " · ")

    case working do
      [] -> base
      [_ | _] -> base <> ". " <> stops_text(working)
    end
  end

  @doc "The answers in the order they are offered: `{choice, label, key}`."
  @spec choices() :: [{choice(), String.t(), String.t()}]
  def choices, do: @choices

  @doc "The answers for the given prompt in the order they are offered: `{choice, label, key}`."
  @spec choices(t()) :: [{choice(), String.t(), String.t()}]
  def choices(%__MODULE__{saving: ref}) when is_reference(ref),
    do: [{:cancel, "Cancel quit", "esc"}]

  def choices(%__MODULE__{origin: :restart}), do: @restart_choices
  def choices(%__MODULE__{}), do: @choices

  @doc "Resolves a clicked answer only for the exact prompt that offered it."
  @spec resolve_activation(t(), non_neg_integer(), binary()) ::
          {:ok, choice()} | {:error, :not_found | :stale_generation}
  def resolve_activation(%__MODULE__{generation: current}, generation, _item_id)
      when current != generation,
      do: {:error, :stale_generation}

  def resolve_activation(%__MODULE__{} = prompt, _generation, item_id) do
    case List.keyfind(choices(prompt), item_id, 1) do
      {choice, _label, _key} -> {:ok, choice}
      nil -> {:error, :not_found}
    end
  end

  @spec saving(origin(), reference()) :: t()
  def saving(origin, ref), do: %{at_stake(origin, 1, []) | saving: ref}

  @doc "Maps a key pressed while the prompt shows to its answer."
  @spec key_choice(non_neg_integer()) :: {:ok, choice()} | :ignore
  def key_choice(?s), do: {:ok, :save}
  def key_choice(?d), do: {:ok, :discard}
  def key_choice(27), do: {:ok, :cancel}
  def key_choice(_codepoint), do: :ignore

  @doc "The command that applies an answer."
  @spec command(choice()) :: :quit_prompt_save | :quit_prompt_discard | :quit_prompt_cancel
  def command(:save), do: :quit_prompt_save
  def command(:discard), do: :quit_prompt_discard
  def command(:cancel), do: :quit_prompt_cancel

  @spec unsaved_text(non_neg_integer()) :: String.t() | nil
  defp unsaved_text(0), do: nil
  defp unsaved_text(1), do: "1 unsaved file"
  defp unsaved_text(count), do: "#{count} unsaved files"

  @spec unsaved_drafts_text(non_neg_integer()) :: String.t() | nil
  defp unsaved_drafts_text(0), do: nil
  defp unsaved_drafts_text(1), do: "1 unsaved draft"
  defp unsaved_drafts_text(count), do: "#{count} unsaved drafts"

  @spec working_text([String.t()]) :: String.t() | nil
  defp working_text([]), do: nil
  defp working_text([label]), do: "Minga is working on #{label}"
  defp working_text(labels), do: "Minga is working on #{length(labels)} tasks"

  @spec stops_text([String.t()]) :: String.t()
  defp stops_text([_one]), do: "Minga's task stops; its changes stay for review next time."
  defp stops_text(_many), do: "Minga's tasks stop; their changes stay for review next time."
end
