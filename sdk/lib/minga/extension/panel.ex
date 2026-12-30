defmodule Minga.Extension.Panel do
  @moduledoc """
  Publish extension-owned panels with structured content and declarative actions.
  Call these functions from `init/1` or a callback invoked by Minga, including an
  async job's Editor result callback. The invocation selects the Editor and the
  extension activation; a process you spawn does not inherit that context.

  Positions are `:bottom`, `:right`, and `:float`. A control has a string `:id`,
  a `:label`, an optional `:kind` and `:enabled?` flag, and optional static
  `:payload`. Set `:action_handler` to `{Module, :function}` or
  `{Module, :function, extra_arguments}`. Minga calls it with
  `(state, action_id, context)` and any extra arguments. It returns Editor
  state or the result of `MingaEditor.Extension.AsyncJob.propose/4`.
  Disabled controls are displayed but never invoke the callback.
  A request is eligible only after the frontend acknowledges the frame showing
  that action, and only while the same panel and activation remain current.
  Use the atom name of a registered command as `:editor_action` instead of a
  callback, or `{:select_register, name}` to select a register directly.
  Disabled controls cannot invoke a command either.

  Actions use plain input by default. Use `native_input: {:payload, row_id, aux_id, bytes}` to declare input for an enabled footer button. The IDs are unsigned 64-bit integers and the bytes are UTF-8, with a limit of 65,535 bytes. An empty string is a valid declaration.

  Minga checks the exact declaration from the displayed button. For a payload action the handler receives `context.native_input` and the declared `context.row_id`. The original `:payload` map remains private callback metadata and is available as `context.payload`.

  This is a compile-time stub. At runtime, the real module in Minga's
  BEAM VM provides the implementation.
  """

  @type position :: :bottom | :right | :float
  @type size :: {:percent, 1..100} | {:lines, 1..65_535}
  @type id :: atom() | integer() | String.t()
  @type result :: :ok | {:error, term()}
  @type content_block ::
          {:text, String.t()}
          | {:styled_text, [{String.t(), non_neg_integer(), keyword()}]}
          | {:table, map()}
          | {:key_value, [{String.t(), String.t()}]}
          | {:separator}
          | {:progress, map()}
          | {:tree, map()}

  @doc "Replaces one panel. Invalid data returns `{:error, reason}` and keeps its last good publication."
  @spec set(atom(), id(), map()) :: result()
  def set(_extension_name, _panel_id, _opts), do: raise("minga_sdk is compile-time only")

  @spec remove(atom(), id()) :: result()
  def remove(_extension_name, _panel_id), do: raise("minga_sdk is compile-time only")

  @spec remove_all(atom()) :: result()
  def remove_all(_extension_name), do: raise("minga_sdk is compile-time only")

  @spec hide(atom(), id()) :: result()
  def hide(_extension_name, _panel_id), do: raise("minga_sdk is compile-time only")

  @spec show(atom(), id()) :: result()
  def show(_extension_name, _panel_id), do: raise("minga_sdk is compile-time only")
end
