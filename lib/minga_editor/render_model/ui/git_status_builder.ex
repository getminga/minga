defmodule MingaEditor.RenderModel.UI.GitStatusBuilder do
  @moduledoc false
  # Golden parity oracle kept only until Wave 2 retires `gui_git_status` (0x85) from the protocol schema.

  alias Minga.RenderModel.UI.GitStatus

  @spec build(map() | nil, boolean(), map() | nil) :: GitStatus.t()
  def build(nil, syncing, toast) do
    %GitStatus{
      repo_state: :not_a_repo,
      syncing: syncing,
      branch: "",
      ahead: 0,
      behind: 0,
      entries: [],
      entry_base_path: "",
      last_commit_message: "",
      stash_count: 0,
      git_toast: normalize_toast(toast)
    }
  end

  def build(%{} = panel_data, syncing, toast) do
    data = panel_to_map(panel_data)

    %GitStatus{
      panel_id: Map.get(data, :id, 0),
      commit_target_id: Map.get(data, :commit_target_id, 0),
      repo_state: Map.get(data, :repo_state, :normal),
      syncing: syncing,
      branch: Map.get(data, :branch) || "",
      ahead: Map.get(data, :ahead) || 0,
      behind: Map.get(data, :behind) || 0,
      entries: wire_entries(Map.get(data, :entries) || []),
      entry_base_path: Map.get(data, :entry_base_path) || Map.get(data, :git_root) || "",
      last_commit_message: Map.get(data, :last_commit_message) || "",
      stash_count: Map.get(data, :stash_count) || 0,
      git_toast: normalize_toast(toast)
    }
  end

  @spec panel_to_map(map()) :: map()
  defp panel_to_map(%{__struct__: _module} = panel), do: Map.from_struct(panel)
  defp panel_to_map(panel), do: panel

  @spec wire_entries([map()]) :: [GitStatus.wire_entry()]
  defp wire_entries(entries) do
    Enum.map(entries, fn entry ->
      %{
        path_hash: :erlang.phash2(entry.path, 0xFFFFFFFF),
        section: entry_section(entry),
        status: entry.status,
        path: entry.path
      }
    end)
  end

  @spec entry_section(%{
          required(:status) => atom(),
          required(:staged) => boolean(),
          optional(atom()) => term()
        }) :: 0..3
  defp entry_section(%{status: :untracked}), do: 2
  defp entry_section(%{status: :conflict}), do: 3
  defp entry_section(%{staged: true}), do: 0
  defp entry_section(%{status: _, staged: false}), do: 1

  @spec normalize_toast(map() | nil) :: GitStatus.wire_toast()
  defp normalize_toast(nil), do: %{present: 0}

  defp normalize_toast(%{message: message, level: level, action: action} = toast)
       when is_binary(message) and level in [:info, :success, :warning, :error] do
    %{
      present: 1,
      id: Map.get(toast, :id, 0),
      level: level,
      action: action || :none,
      message: message
    }
  end

  defp normalize_toast(_toast), do: %{present: 0}
end
