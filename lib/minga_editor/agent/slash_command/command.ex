defmodule MingaEditor.Agent.SlashCommand.Command do
  @moduledoc """
  One slash command.

  `description` is the one line the completion list shows beside the name, with no usage syntax. `usage` is the argument syntax `/help` adds after it, `nil` for a command that takes none. `group` is the purpose the completion list files the command under, such as "Conversation"; `nil` for an extension's command, which the list files under "Extensions".
  """
  @enforce_keys [:name, :description]
  defstruct [:name, :description, :execute, :usage, :group]

  @type t :: %__MODULE__{
          name: String.t(),
          description: String.t(),
          execute: String.t() | nil,
          usage: String.t() | nil,
          group: String.t() | nil
        }
end
