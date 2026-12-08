defmodule Minga.RenderModel.AgentLabel do
  @moduledoc """
  Computes the BEAM-owned display label for agent authorship chrome.

  Single-agent buffers stay quiet (`"Minga"`). When two or more agents are active or have pending edits, each agent is named by its short goal label, truncated cleanly at a grapheme boundary without frontend formatting logic.
  """

  @max_graphemes 24
  @placeholder_titles MapSet.new([
                        "new task",
                        "minga task",
                        "untitled task",
                        "new agent",
                        "new background agent",
                        "untitled agent"
                      ])

  @doc "Returns the display label for an agent cursor chip or twist menu."
  @spec display_label(String.t() | nil, boolean()) :: String.t()
  def display_label(_title, false), do: "Minga"
  def display_label(title, true), do: short(title)

  @doc "Formats a task goal into a single-line short label, falling back to `\"Minga\"` for blank or placeholder titles."
  @spec short(String.t() | nil) :: String.t()
  def short(nil), do: "Minga"

  def short(title) when is_binary(title) do
    normalized =
      title
      |> String.replace(~r/\s+/, " ")
      |> String.trim()

    cond do
      normalized == "" ->
        "Minga"

      MapSet.member?(@placeholder_titles, String.downcase(normalized)) ->
        "Minga"

      String.length(normalized) <= @max_graphemes ->
        normalized

      true ->
        prefix =
          normalized
          |> String.slice(0, @max_graphemes - 1)
          |> String.trim_trailing()

        prefix <> "…"
    end
  end
end
