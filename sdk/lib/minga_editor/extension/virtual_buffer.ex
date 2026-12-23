defmodule MingaEditor.Extension.VirtualBuffer do
  @moduledoc """
  Compile-time declaration for source-owned read-only virtual buffers.

  At runtime, the real module in Minga's BEAM VM owns creation, decoration compilation, key-based reuse, focus handling, and unload cleanup.
  """

  alias MingaEditor.Extension.EditorAPI
  alias MingaEditor.Extension.VirtualBuffer.Spec

  @type state :: EditorAPI.state()
  @type open_result :: {:ok, state(), pid()} | {:error, term()}
  @type close_result :: {:ok, state()} | {:error, term()}

  @doc """
  Opens a source-owned virtual buffer, reusing a live buffer with the same `{source, key}`.

  Because `:editor_action` and `:buffer_saved` handlers run in a short-lived worker process, open virtual buffers from registered commands or `AsyncJob.on_result/3` so buffer monitors and ownership remain attached to the editor process.
  """
  @spec open(state(), Spec.t()) :: open_result()
  def open(_state, _spec), do: raise("minga_sdk is compile-time only")

  @doc """
  Updates a source-owned virtual buffer identified by pid or key without stealing focus.

  When passed a keyword list or map that omits `:decorations`, existing decorations are preserved. Passing `decorations: [...]` or a `%Spec{}` replaces them.
  """
  @spec update(state(), pid() | term(), Spec.t() | keyword() | map()) :: open_result()
  def update(_state, _pid_or_key, _spec_or_opts), do: raise("minga_sdk is compile-time only")

  @doc "Closes and retires a source-owned virtual buffer identified by pid or key."
  @spec close(state(), pid() | term()) :: close_result()
  def close(_state, _pid_or_key), do: raise("minga_sdk is compile-time only")

  @doc "Finds a live virtual buffer owned by the calling extension source by key, or returns `nil`."
  @spec find(state(), term()) :: pid() | nil
  def find(_state, _key), do: raise("minga_sdk is compile-time only")

  @doc "Returns the metadata attached to a virtual buffer when owned by the calling extension source."
  @spec get_meta(state(), pid()) :: {:ok, term()} | :error
  def get_meta(_state, _pid), do: raise("minga_sdk is compile-time only")

  @doc "Lists `{pid, meta}` pairs for all virtual buffers owned by the calling extension source."
  @spec list(state()) :: [{pid(), term()}]
  def list(_state), do: raise("minga_sdk is compile-time only")
end
