defmodule MingaEditor.Extension.EventDispatchResult do
  @moduledoc """
  Normalized extension event dispatch result consumed by event effects.
  """

  alias Minga.Extension.CallbackInvoker
  alias MingaEditor.Extension.AsyncJob
  alias MingaEditor.Extension.RepositoryJob
  alias MingaEditor.State, as: EditorState

  @type status :: :handled | :not_matched | :callback_failed
  @type job :: AsyncJob.t() | RepositoryJob.t()
  @type scheduled_job :: {CallbackInvoker.source(), job()}

  @enforce_keys [:status, :state, :failures]
  defstruct [:status, :state, :failures, jobs: []]

  @type t :: %__MODULE__{
          status: status(),
          state: EditorState.t(),
          failures: [CallbackInvoker.failure()],
          jobs: [scheduled_job()]
        }

  @spec handled(EditorState.t(), [scheduled_job()]) :: t()
  def handled(%EditorState{} = state, jobs \\ []) when is_list(jobs),
    do: %__MODULE__{status: :handled, state: state, failures: [], jobs: jobs}

  @spec schedule(EditorState.t(), CallbackInvoker.source(), job()) :: t()
  def schedule(%EditorState{} = state, source, job),
    do: %__MODULE__{status: :handled, state: state, failures: [], jobs: [{source, job}]}

  @spec not_matched(EditorState.t()) :: t()
  def not_matched(%EditorState{} = state),
    do: %__MODULE__{status: :not_matched, state: state, failures: [], jobs: []}

  @spec callback_failed(EditorState.t(), nonempty_list(CallbackInvoker.failure()), [
          scheduled_job()
        ]) :: t()
  def callback_failed(%EditorState{} = state, [_ | _] = failures, jobs \\ [])
      when is_list(failures) and is_list(jobs),
      do: %__MODULE__{status: :callback_failed, state: state, failures: failures, jobs: jobs}
end
