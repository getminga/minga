defmodule MingaEditor.Extension.AsyncJob do
  @moduledoc """
  Compile-time declaration for proposing supervised background work from an extension command or event callback.
  """

  alias MingaEditor.Extension.EditorAPI

  @typedoc "An opaque proposal; the editor validates it before starting work."
  @type t :: term()
  @type scope :: :none | :workspace | :active_buffer | :active_path_or_workspace
  @type policy :: :single_flight | {:fifo, 0..64} | :latest_wins | {:coalescing, 1..64}
  @type propose_opt ::
          {:key, term()}
          | {:policy, policy()}
          | {:scope, scope()}
          | {:timeout_ms, pos_integer()}
          | {:busy_message, String.t()}
          | {:activity, atom()}
  @type result ::
          {:ok, t()} | {:error, :source_unavailable | :invalid_arguments | :invalid_options}

  @doc "Proposes background work with immutable data arguments and explicit scope and policy."
  @spec propose(EditorAPI.state(), module(), term(), [propose_opt()]) :: result()
  def propose(_state, _handler, _args, _opts \\ []), do: raise("minga_sdk is compile-time only")

  @doc "Cancels queued or running jobs matching `{source, key}` owned by the calling extension."
  @spec cancel(EditorAPI.state(), term()) ::
          :ok | {:error, :source_unavailable | :scheduler_unavailable}
  def cancel(_state, _key), do: raise("minga_sdk is compile-time only")
end
