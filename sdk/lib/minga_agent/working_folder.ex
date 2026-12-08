defmodule MingaAgent.WorkingFolder do
  @moduledoc """
  Describes the working directory or detected project root for a provider session.

  This is a compile-time stub.
  """

  @type t :: {:project, String.t()} | {:folder, String.t()} | {:unavailable, term()}

  @doc "Detects whether `root` is a project, plain folder, or unavailable."
  @spec at(String.t() | nil) :: t()
  def at(_root), do: raise("minga_sdk is compile-time only")
end
