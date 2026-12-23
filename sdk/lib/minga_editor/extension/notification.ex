defmodule MingaEditor.Extension.Notification do
  @moduledoc """
  Compile-time declaration for publishing and dismissing source-owned extension notifications.
  """

  alias MingaEditor.Extension.AsyncJob
  alias MingaEditor.Extension.EditorAPI

  @type state :: EditorAPI.state()
  @type level :: :info | :success | :warning | :error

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

  @doc """
  Publishes or replaces a notification owned by the calling extension source.

  Raises `ArgumentError` when called outside an extension callback or given an invalid `:level`, invalid options, or a foreign or invalid `{:job, proposal}` action dispatch.
  """
  @spec publish(state(), String.t(), [publish_opt()]) :: state()
  def publish(_state, _title, _opts \\ []), do: raise("minga_sdk is compile-time only")

  @doc """
  Dismisses a notification owned by the calling extension source.

  Raises `ArgumentError` when called outside an extension callback.
  """
  @spec dismiss(state(), String.t() | atom()) :: state()
  def dismiss(_state, _id), do: raise("minga_sdk is compile-time only")
end
