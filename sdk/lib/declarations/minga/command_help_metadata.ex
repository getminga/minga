defmodule Minga.CommandHelpMetadata do
  @moduledoc false

  @name ~r/\A[a-z][a-z0-9_]{0,63}\z/
  @description ~r/\A[\p{L}\p{N}][\p{L}\p{M}\p{N} .,?!'():-]*\z/u

  @doc "Approves only literal public command labels in an explicit opt-in declaration."
  @spec declaration!(Macro.t(), Macro.t(), Macro.t()) :: boolean()
  def declaration!(name, description, opts) when is_list(opts) do
    case Keyword.get_values(opts, :agent_help) do
      [] -> false
      [false] -> false
      [true] -> validate_literals!(name, description)
      _ -> raise ArgumentError, "agent_help must be the literal true or false"
    end
  end

  def declaration!(_name, _description, _opts), do: false

  @doc "Rejects attempts to opt in outside the literal declaration."
  @spec check_options!(keyword(), boolean()) :: keyword()
  def check_options!(opts, approved?) do
    if Keyword.get(opts, :agent_help, false) != approved? do
      raise ArgumentError,
            "agent_help: true must appear in the declaration with a literal name and description"
    end

    opts
  end

  @doc "Checks that the public name and description fit the supported field rules."
  @spec public_labels?(term(), term()) :: boolean()
  def public_labels?(name, description) when is_atom(name) and is_binary(description) do
    byte_size(description) <= 160 and String.valid?(description) and
      Regex.match?(@name, Atom.to_string(name)) and Regex.match?(@description, description)
  end

  def public_labels?(_name, _description), do: false

  @spec validate_literals!(Macro.t(), Macro.t()) :: true
  defp validate_literals!(name, description) do
    if public_labels?(name, description) do
      true
    else
      raise ArgumentError,
            "agent_help: true requires a literal command name (lowercase letters, digits, or underscores) and a literal public description (up to 160 bytes of plain text)"
    end
  end
end
