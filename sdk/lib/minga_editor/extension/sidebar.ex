defmodule MingaEditor.Extension.Sidebar do
  @moduledoc """
  Compile-time SDK stub for source-owned sidebar contributions.

  Use this module to register sidebar metadata, publish snapshots and request focus in the editor that activated your extension.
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

  Supply a unique string `id` and `display_name`. Use `:config` in trusted `config.exs`
  or `{:extension, name}` in an admitted extension callback. Only `placement: :left`
  (default) and `placement: :right` are valid. Other values return `{:error, {:invalid, :placement}}`.

  Use `focus/2` to switch an occupied edge. If a narrow window fits only one sidebar,
  the keyboard target takes priority, then the left. Deferred lists return when space allows.

  Action handlers receive the editor state, an action string and a context map. Return the updated state or `{:schedule, state, async_job}`. A replacement can return `:unhandled` so the built-in implementation handles the logical action.

  Set `:notify_on_close?` to receive `"close"` with `%{row_id: 0}` once after the editor hides and unfocuses the sidebar. Work proposed while an earlier offer was visible cannot reopen that sidebar after it closes.
  """
  @type register_attrs :: map() | keyword()

  @doc """
  Register a sidebar with `placement: :left` (default) or `placement: :right`. See `t:register_attrs/0`.
  """
  @spec register(source(), register_attrs()) :: :ok | {:error, term()}
  def register(_source, _attrs), do: raise("minga_sdk is compile-time only")

  @spec unregister(source(), String.t()) :: :ok | {:error, term()}
  def unregister(_source, _id), do: raise("minga_sdk is compile-time only")

  @doc """
  Publishes cached rows for this sidebar activation. Rejected input leaves the last valid snapshot in place.

  Pass `%{rows: [%{id: "section-1", text: "Section 1"}]}` with stable, unique string IDs. When an action targets a rendered row, use `context.item_id` to resolve it back to your own data. Use `selected_id` or a row's `selected?: true` flag to publish selection.
  """
  @spec publish_snapshot(source(), String.t(), snapshot()) :: :ok | {:error, term()}
  def publish_snapshot(_source, _id, _snapshot), do: raise("minga_sdk is compile-time only")

  @doc "Shows or hides an owned sidebar. Hiding also releases keyboard focus."
  @spec set_visible(source(), String.t(), boolean()) :: :ok | {:error, term()}
  def set_visible(_source, _id, _visible?), do: raise("minga_sdk is compile-time only")

  @doc "Requests focus on an already visible sidebar or releases its keyboard focus."
  @spec set_focused(source(), String.t(), boolean()) :: :ok | {:error, term()}
  def set_focused(_source, _id, _focused?), do: raise("minga_sdk is compile-time only")

  @spec state(source(), String.t()) :: {:ok, state_info()} | :error
  def state(_source, _id), do: raise("minga_sdk is compile-time only")

  @doc """
  Shows the sidebar and requests keyboard focus from its Editor. Minga updates the rail, File Tree focus and keymap scope together. When a modal is open, it still owns keyboard input until it closes.
  """
  @spec focus(source(), String.t()) :: :ok | {:error, term()}
  def focus(_source, _id), do: raise("minga_sdk is compile-time only")

  @doc "Configures a sidebar replacement from trusted config. Pass nil to restore the built-in sidebar."
  @spec replace(String.t(), String.t() | nil) :: :ok | {:error, term()}
  def replace(_slot, _provider), do: raise("minga_sdk is compile-time only")

  @spec set_badge_count(source(), String.t(), non_neg_integer() | nil) :: :ok | {:error, term()}
  def set_badge_count(_source, _id, _badge_count), do: raise("minga_sdk is compile-time only")
end
