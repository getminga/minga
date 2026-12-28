defmodule MingaAgent.Tools.MoveToProject do
  @moduledoc """
  Approval-gated builtin tool that proposes moving the current conversation to a new or existing project directory.

  The tool always requires explicit user approval before running. Its preview resolves the canonical destination path (including symlinks along the deepest existing ancestor) and states whether the directory already exists or will be created with `git init`. Once approved, it validates the destination through `MingaAgent.WorkingFolder.validate_move_target/1` and asks the Session to broadcast a move request to the editor, which runs the same `MingaEditor.Agent.ProjectMove` confirmation and move workflow as `SPC m p`.
  """

  alias Minga.UserPaths
  alias MingaAgent.Tool.Context
  alias MingaAgent.Tool.Spec
  alias MingaAgent.ToolApproval.Offer
  alias MingaAgent.ToolApproval.Preview
  alias MingaAgent.WorkingFolder

  @doc "Declares the `move_to_project` builtin tool."
  @spec spec() :: Spec.t()
  def spec do
    Spec.new!(
      name: "move_to_project",
      description:
        "Propose moving this conversation into a new or existing project directory (absolute path or ~/…). " <>
          "Always requires explicit user approval showing the resolved canonical path and whether it will be created. " <>
          "After approval, Minga runs the same validation, scratch-file confirmation, directory creation, git init, and project activation flow as SPC m p.",
      parameter_schema: %{
        "type" => "object",
        "properties" => %{
          "path" => %{
            "type" => "string",
            "minLength" => 1,
            "description" => "Target project directory path (absolute path or ~/…)"
          }
        },
        "required" => ["path"],
        "additionalProperties" => false
      },
      source: :builtin,
      category: :agent,
      approval_level: :ask,
      capabilities: [:mutate_project],
      context_requirements: [:tool_context],
      build: fn context ->
        fn args -> execute(context, Map.get(args, "path")) end
      end
    )
  end

  @doc "Builds the approval card preview showing the resolved canonical destination path and whether it will be created."
  @spec preview(String.t() | term()) :: Preview.t()
  def preview(path) when is_binary(path) do
    case WorkingFolder.validate_move_target(path) do
      {:ok, target} -> preview_for_target(target)
      {:error, reason} -> preview_for_error(path, reason)
    end
  end

  def preview(path) do
    shown = inspect(path)

    Preview.new(
      :target,
      shown,
      [
        "target: #{shown}",
        "refused: enter an absolute path or ~/…"
      ],
      move_status: :refused
    )
  end

  @doc "Builds the approval card preview for an already validated move target."
  @spec preview_for_target(WorkingFolder.move_target()) :: Preview.t()
  def preview_for_target({:existing, canonical}) do
    Preview.new(
      :target,
      canonical,
      [
        "target: #{canonical}",
        "status: existing directory"
      ],
      move_status: :existing
    )
  end

  def preview_for_target({:create, canonical}) do
    Preview.new(
      :target,
      canonical,
      [
        "target: #{canonical}",
        "status: will be created and initialized with git init"
      ],
      move_status: :create
    )
  end

  @doc "Builds the refusal preview for an invalid or unresolvable move target."
  @spec preview_for_error(String.t(), WorkingFolder.move_target_error() | :move_target_changed) ::
          Preview.t()
  def preview_for_error(path, {:too_broad, canonical}) do
    Preview.new(
      :target,
      path,
      [
        "target: #{canonical}",
        "refused: #{UserPaths.collapse_home(canonical)} is too broad"
      ],
      move_status: :refused
    )
  end

  def preview_for_error(path, {:not_a_directory, canonical}) do
    Preview.new(
      :target,
      path,
      [
        "target: #{canonical}",
        "refused: target exists and is not a directory"
      ],
      move_status: :refused
    )
  end

  def preview_for_error(path, :invalid_path) do
    Preview.new(
      :target,
      path,
      [
        "target: #{path}",
        "refused: enter an absolute path or ~/…"
      ],
      move_status: :refused
    )
  end

  def preview_for_error(path, :move_target_changed) do
    Preview.new(
      :target,
      path,
      [
        "target: #{path}",
        "refused: destination changed while preparing approval"
      ],
      move_status: :refused
    )
  end

  @doc "Builds the single-request approval offer showing the canonical destination and creation status."
  @spec offer_for_target(WorkingFolder.move_target()) :: Offer.t()
  def offer_for_target({:existing, canonical}) do
    Offer.single_request(["Destination: #{canonical}", "Existing directory"])
  end

  def offer_for_target({:create, canonical}) do
    Offer.single_request([
      "Destination: #{canonical}",
      "Will create and initialize with git init"
    ])
  end

  @doc "Builds the single-request approval offer for a refused move destination."
  @spec offer_for_error(String.t() | term(), term()) :: Offer.t()
  def offer_for_error(path, reason) when is_binary(path) do
    Offer.single_request(["Destination: #{path}", "Refused: #{format_error(reason)}"])
  end

  def offer_for_error(path, _reason) do
    Offer.single_request(["Destination: #{inspect(path)}", "Refused: invalid destination"])
  end

  @doc "Formats a target validation error as a clear user- and model-facing sentence."
  @spec format_error(WorkingFolder.move_target_error() | term()) :: String.t()
  def format_error(:invalid_path),
    do: "Enter an absolute path or a path starting with ~/…"

  def format_error({:too_broad, canonical}),
    do: "#{UserPaths.collapse_home(canonical)} is too broad. Choose a project folder inside it."

  def format_error({:not_a_directory, canonical}),
    do: "#{UserPaths.collapse_home(canonical)} exists and is not a directory."

  def format_error(:read_only),
    do: "This conversation is read-only and cannot be moved."

  def format_error(:session_busy),
    do: "Stop the current turn before moving this chat."

  def format_error(:move_target_changed),
    do:
      "The destination or its creation status changed after approval. Call move_to_project again to ask for approval of the current destination."

  def format_error(other),
    do: "Could not move chat: #{inspect(other)}"

  @spec execute(Context.t(), String.t() | term()) :: {:ok, String.t()} | {:error, String.t()}
  defp execute(%Context{session_invocation: {session, invocation}}, path) when is_binary(path) do
    case GenServer.call(session, {:move_to_project_invocation, invocation, path}, 30_000) do
      {:ok, {:requested, canonical, create?}} ->
        {:ok,
         JSON.encode!(%{
           status: "move_requested",
           target: canonical,
           will_create: create?,
           message:
             if(create?,
               do: "Move to new project #{canonical} queued for when this turn finishes.",
               else: "Move to #{canonical} queued for when this turn finishes."
             )
         })}

      {:error, reason} ->
        {:error, format_error(reason)}
    end
  end

  defp execute(%Context{session_invocation: {_session, _invocation}}, _invalid_path),
    do: {:error, format_error(:invalid_path)}

  defp execute(_context, _path), do: {:error, "Moving projects requires an active session."}
end
