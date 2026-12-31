defmodule MingaEditor.Extension.Notification do
  @moduledoc """
  Publishes and dismisses source-owned notifications for extensions.

  Notification ids are automatically scoped to the calling extension source (`"ext:<name>:<id>"`) and tagged with `owner_source` so source unload removes only that extension's notifications. Actions may attach `{:job, proposal}` dispatches validated via `MingaEditor.Extension.AsyncJob.owned_proposal/1`.

  See the [notifications guide](https://github.com/getminga/minga/blob/main/docs/EXTENSION_API.md#notifications) for publishing a notification and adding actions.
  """

  alias Minga.Extension.ContributionCleanup
  alias Minga.Extension.InvocationContext
  alias MingaEditor.Extension.AsyncJob
  alias MingaEditor.Extension.EditorAPI
  alias MingaEditor.Handlers.Notifications
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Feedback
  alias MingaEditor.UI.Notification, as: UINotification
  alias MingaEditor.UI.Notification.Action

  @type state :: EditorAPI.state()
  @type level :: :info | :success | :warning | :error
  @type source :: ContributionCleanup.contribution_source()

  @type action_spec ::
          %{
            required(:id) => String.t() | atom(),
            required(:label) => String.t(),
            optional(:key) => String.t(),
            optional(:letter) => String.t() | nil,
            optional(:dispatch) =>
              {:job, AsyncJob.t()}
              | {:command, atom() | {atom(), term()}}
              | {:event, atom(), term()}
              | nil
          }
          | keyword()

  @type publish_opt ::
          {:id, String.t() | atom()}
          | {:level, level()}
          | {:body, String.t() | nil}
          | {:source_label, String.t() | nil}
          | {:auto_dismiss_ms, non_neg_integer() | nil}
          | {:actions, [action_spec()]}
          | {:notice?, boolean()}

  @allowed_levels [:info, :success, :warning, :error]

  @doc "Publishes or replaces a notification owned by the calling extension source."
  @spec publish(state(), String.t(), [publish_opt()]) :: state()
  def publish(%EditorState{} = state, title, opts \\ [])
      when is_binary(title) and is_list(opts) do
    {:extension, ext_name} = source = require_extension_source!()
    level = validate_level!(Keyword.get(opts, :level, :info))
    auto_dismiss_ms = validate_auto_dismiss_ms!(Keyword.get(opts, :auto_dismiss_ms))

    local_id =
      opts
      |> Keyword.get_lazy(:id, fn -> Integer.to_string(System.unique_integer([:positive])) end)
      |> to_string()

    scoped_id = scope_id(ext_name, local_id)
    actions = normalize_actions(Keyword.get(opts, :actions, []), source)

    notification =
      UINotification.new(
        id: scoped_id,
        level: level,
        title: title,
        body: Keyword.get(opts, :body),
        source: Keyword.get(opts, :source_label, Atom.to_string(ext_name)),
        auto_dismiss_ms: auto_dismiss_ms,
        actions: actions,
        owner_source: source
      )

    state =
      if Keyword.get(opts, :notice?, false) do
        EditorAPI.notice(state, title)
      else
        state
      end

    Notifications.publish(state, notification)
  end

  @doc "Dismisses a notification owned by the calling extension source."
  @spec dismiss(state(), String.t() | atom()) :: state()
  def dismiss(%EditorState{} = state, id) when is_binary(id) or is_atom(id) do
    {:extension, ext_name} = require_extension_source!()
    scoped_id = scope_id(ext_name, to_string(id))
    %{state | feedback: Feedback.dismiss_notification(state.feedback, scoped_id)}
  end

  @doc "Removes all notifications owned by `source` during extension unload cleanup."
  @spec remove_source(state(), source()) :: state()
  def remove_source(%EditorState{} = state, source) do
    %{state | feedback: Feedback.remove_notification_source(state.feedback, source)}
  end

  @spec require_extension_source!() :: {:extension, atom()}
  defp require_extension_source! do
    case InvocationContext.current_source() do
      {:ok, {:extension, _name} = source} ->
        source

      _other ->
        raise ArgumentError, "extension notifications must be called from an extension source"
    end
  end

  @spec scope_id(atom(), String.t()) :: String.t()
  defp scope_id(ext_name, local_id), do: "ext:#{ext_name}:#{local_id}"

  @spec validate_level!(term()) :: level()
  defp validate_level!(level) when level in @allowed_levels, do: level

  defp validate_level!(level) do
    raise ArgumentError, "invalid extension notification level: #{inspect(level)}"
  end

  @spec validate_auto_dismiss_ms!(term()) :: non_neg_integer() | nil
  defp validate_auto_dismiss_ms!(nil), do: nil

  defp validate_auto_dismiss_ms!(ms) when is_integer(ms) and ms >= 0, do: ms

  defp validate_auto_dismiss_ms!(invalid) do
    raise ArgumentError,
          "invalid extension notification auto_dismiss_ms: #{inspect(invalid)}"
  end

  @spec normalize_actions([action_spec()], {:extension, atom()}) :: [Action.t()]
  defp normalize_actions(actions, source) when is_list(actions) do
    Enum.map(actions, &normalize_action(&1, source))
  end

  @spec normalize_action(action_spec(), {:extension, atom()}) :: Action.t()
  defp normalize_action(attrs, source) when is_list(attrs),
    do: attrs |> Map.new() |> normalize_action(source)

  defp normalize_action(%{} = attrs, source) do
    dispatch = normalize_dispatch(Map.get(attrs, :dispatch), source)
    attrs |> Map.put(:dispatch, dispatch) |> Action.new()
  end

  @spec normalize_dispatch(term(), {:extension, atom()}) :: Action.dispatch()
  defp normalize_dispatch({:job, proposal}, source) do
    case AsyncJob.owned_proposal(proposal) do
      {:ok, {^source, job}} ->
        {:job, {source, job}}

      {:error, :not_owned} ->
        raise ArgumentError, "notification job action must belong to the current extension source"

      {:error, reason} ->
        raise ArgumentError, "invalid notification job action: #{inspect(reason)}"
    end
  end

  defp normalize_dispatch(other, _source), do: other
end
