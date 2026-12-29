defmodule MingaEditor.Extension.Sidebar do
  @moduledoc """
  Compile-time SDK stub for source-owned sidebar contributions.

  At runtime, Minga provides the real registry. Extensions use this module to register sidebar metadata, publish cached snapshots, and route semantic sidebar actions through the editor action pipeline.
  """

  @type source :: :builtin | :config | {:extension, atom()}
  @type row :: map()
  @type snapshot :: map()
  @type state_info :: %{
          visible?: boolean(),
          focused?: boolean(),
          badge_count: non_neg_integer() | nil
        }
  @typedoc """
  Registration attributes for `register/2`.

  Action handlers return `state` or `{:schedule, state, async_job}` to run work
  off the editor process via `MingaEditor.Extension.AsyncJob`. A replacement can
  return `:unhandled` to let the stock implementation handle a logical action.

  Optional `:notify_on_close?` (boolean, default `false`) opts an entry with an
  `:action_handler` into receiving `"close"` with `%{row_id: 0}` after the host
  closes the sidebar via `close_by_offer`.
  """
  @type register_attrs :: map() | keyword()

  @spec register(source(), register_attrs()) :: :ok | {:error, term()}
  def register(_source, _attrs), do: raise("minga_sdk is compile-time only")

  @spec unregister(source(), String.t()) :: :ok | {:error, term()}
  def unregister(_source, _id), do: raise("minga_sdk is compile-time only")

  @spec publish_snapshot(source(), String.t(), snapshot()) :: :ok | {:error, term()}
  def publish_snapshot(_source, _id, _snapshot), do: raise("minga_sdk is compile-time only")

  @spec set_visible(source(), String.t(), boolean()) :: :ok | {:error, term()}
  def set_visible(_source, _id, _visible?), do: raise("minga_sdk is compile-time only")

  @spec set_focused(source(), String.t(), boolean()) :: :ok | {:error, term()}
  def set_focused(_source, _id, _focused?), do: raise("minga_sdk is compile-time only")

  @spec state(source(), String.t()) :: {:ok, state_info()} | :error
  def state(_source, _id), do: raise("minga_sdk is compile-time only")

  @doc """
  Makes an owned left-rail sidebar visible and focused while clearing focus on other left-rail entries.

  Updates the sidebar registry only; it does not clear `state.workspace.file_tree.focused?` or `keymap_scope`, so callers holding `EditorState` should update those if needed.
  """
  @spec focus(source(), String.t()) :: :ok | {:error, term()}
  def focus(_source, _id), do: raise("minga_sdk is compile-time only")

  @spec set_badge_count(source(), String.t(), non_neg_integer() | nil) :: :ok | {:error, term()}
  def set_badge_count(_source, _id, _badge_count), do: raise("minga_sdk is compile-time only")
end
