defmodule StoryboardBuildHealth do
  @moduledoc "A build and release tool used by the extension panel Storyboard and native replay."

  use Minga.Extension.Agent

  alias Minga.Extension.Panel
  alias Minga.RenderModel.UI.ExtensionPanel.Content.{KeyValue, Progress, Text}
  alias MingaEditor.Extension.EditorAPI

  @name :build_health_storyboard
  @ordinary_title "Build health"
  @semantic_title "Release checklist"
  @build_input {:payload, 9, 14, ""}
  @release_input {:payload, 11, 16, "e\u0301\0"}

  agent_ui(
    id: "status",
    surface: :panel,
    payload: %Minga.RenderModel.UI.ExtensionPanel.Panel{
      extension: "Build Health",
      panel_id: "status",
      title: @semantic_title,
      visible?: true,
      position: :right,
      size: {:percent, 28},
      content: [
        %Text{text: "Release candidate"},
        %KeyValue{pairs: [{"Review", "Complete"}, {"Artifacts", "Ready"}]},
        %Progress{label: "Readiness", percent: 80}
      ]
    },
    actions: [
      %{
        id: "refresh",
        label: "Check release",
        kind: :primary,
        native_input: @release_input,
        payload: %{source: :release}
      },
      %{id: "deploy", label: "Deploy", enabled?: false}
    ],
    action_handler: {__MODULE__, :check_release}
  )

  @impl true
  def name, do: @name

  @impl true
  def description, do: "Shows build and release health"

  @impl true
  def version, do: "1.0.0"

  @impl true
  def init(_config) do
    with :ok <- publish_build("Ready"), do: {:ok, %{}}
  end

  @spec refresh_build(EditorAPI.state(), String.t(), map()) :: EditorAPI.state()
  def refresh_build(state, "refresh", %{
        contribution_id: "status",
        native_input: @build_input,
        payload: %{source: :build},
        row_id: 9
      }) do
    with :ok <- Panel.hide(@name, "status"),
         :ok <- publish_build("Refreshed"),
         :ok <- Panel.show(@name, "status") do
      EditorAPI.notice(state, "Build health refreshed")
    else
      {:error, _} -> state
    end
  end

  @spec check_release(EditorAPI.state(), String.t(), map()) :: EditorAPI.state()
  def check_release(state, "refresh", %{
        contribution_id: "status",
        native_input: @release_input,
        payload: %{source: :release},
        row_id: 11
      }) do
    EditorAPI.notice(state, "Release checklist checked")
  end

  @spec publish_build(String.t()) :: :ok | {:error, term()}
  defp publish_build(status) do
    Panel.set(@name, "status", %{
      title: @ordinary_title,
      position: :bottom,
      size: {:lines, 13},
      visible: status == "Ready",
      content: [
        {:text, "Workspace checks"},
        {:table,
         %{columns: ["Check", "Status"], rows: [["Unit tests", "Passing"], ["Package", status]]}}
      ],
      actions: [
        %{
          id: "refresh",
          label: "Refresh build",
          kind: :primary,
          native_input: @build_input,
          payload: %{source: :build}
        },
        %{id: "rerun", label: "Run tests", enabled?: false}
      ],
      action_handler: {__MODULE__, :refresh_build}
    })
  end
end
