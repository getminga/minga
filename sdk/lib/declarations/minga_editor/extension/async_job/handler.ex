defmodule MingaEditor.Extension.AsyncJob.Handler do
  @moduledoc """
  Runs extension work in a supervised background worker and delivers accepted results to the editor.

  `run/1` receives only the immutable data arguments captured when the job was proposed, never editor state. `on_start/2` and `on_result/3` run only while the originating source activation and configured scope still match. When the scope or scheduler state makes a completed result stale, `on_stale/3` runs if exported and the source activation is still live.
  """

  alias MingaEditor.Extension.EditorAPI

  @type result :: {:ok, term()} | {:error, term()}
  @type outcome :: {:completed, term()} | {:failed, term()} | {:canceled, term()}

  @doc "Executes background work with immutable data arguments."
  @callback run(args :: term()) :: result()

  @doc "Updates editor state when the admitted job begins executing."
  @callback on_start(EditorAPI.state(), args :: term()) :: EditorAPI.state()

  @doc "Applies a terminal outcome while the source activation and scope still match."
  @callback on_result(EditorAPI.state(), outcome(), args :: term()) :: EditorAPI.state()

  @doc "Optionally reacts when a completed result is discarded because its scope changed."
  @callback on_stale(EditorAPI.state(), reason :: atom(), args :: term()) :: EditorAPI.state()

  @optional_callbacks on_start: 2, on_stale: 3
end
