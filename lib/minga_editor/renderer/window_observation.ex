defmodule MingaEditor.Renderer.WindowObservation do
  @moduledoc "Bounded renderer-to-editor viewport and buffer revision observation."

  alias Minga.Buffer.ChangeLog
  alias Minga.Buffer.RenderRevision
  alias Minga.Buffer.RenderSnapshot
  alias MingaEditor.Renderer.RenderWindow
  alias MingaEditor.Renderer.WindowCache
  alias MingaEditor.Viewport

  @enforce_keys [:buffer, :buffer_version, :buffer_sequence, :revision_handle, :viewport]
  defstruct @enforce_keys ++ [authoritative_scroll_seq: 0, cursor_follow_reanchored?: false]

  @type t :: %__MODULE__{
          buffer: pid(),
          buffer_version: non_neg_integer(),
          buffer_sequence: ChangeLog.sequence(),
          revision_handle: RenderRevision.t(),
          viewport: Viewport.t(),
          authoritative_scroll_seq: non_neg_integer(),
          cursor_follow_reanchored?: boolean()
        }

  @type revision_read :: {RenderRevision.t(), ChangeLog.sequence()} | :unavailable
  @type revision_reads :: %{optional(pid()) => revision_read()}

  @doc "Captures the editor-owned fields observed while rendering one buffer window."
  @spec from_window(RenderWindow.t()) :: t() | nil
  def from_window(%RenderWindow{
        content: {:buffer, buffer},
        render_cache: %WindowCache{
          identity_buffer: buffer,
          viewport_revision: {handle, sequence, version, _display_inputs},
          scroll_reanchor_auth_seq: reanchor_auth_seq
        },
        viewport: %Viewport{} = viewport
      })
      when is_pid(buffer) do
    %__MODULE__{
      buffer: buffer,
      buffer_version: version,
      buffer_sequence: sequence,
      revision_handle: handle,
      viewport: viewport,
      authoritative_scroll_seq: reanchor_auth_seq || 0,
      cursor_follow_reanchored?: is_integer(reanchor_auth_seq)
    }
  end

  def from_window(%RenderWindow{}), do: nil

  @type display_source ::
          {pid(), RenderRevision.t(), ChangeLog.sequence(), RenderSnapshot.display_inputs()}

  @doc "Returns the buffer inputs observed by the rendered window, without any row data."
  @spec display_source(RenderWindow.t()) :: display_source() | nil
  def display_source(%RenderWindow{
        content: {:buffer, buffer},
        render_cache: %WindowCache{
          identity_buffer: buffer,
          viewport_revision: {handle, sequence, _, inputs}
        }
      }),
      do: {buffer, handle, sequence, inputs}

  def display_source(%RenderWindow{}), do: nil

  @doc "Reads each observed buffer once, retaining the exact handle used for the read."
  @spec read_revisions(%{optional(RenderWindow.id()) => t()}) :: revision_reads()
  def read_revisions(observations) do
    Enum.reduce(observations, %{}, fn {_id, %__MODULE__{buffer: buffer, revision_handle: handle}},
                                      revisions ->
      case revisions do
        %{^buffer => _} ->
          revisions

        %{} ->
          Map.put(revisions, buffer, read_revision(handle, buffer))
      end
    end)
  end

  @spec read_revision(RenderRevision.t(), pid()) :: revision_read()
  defp read_revision(handle, buffer) do
    case RenderRevision.read(handle, buffer) do
      {:ok, sequence} -> {handle, sequence}
      :unavailable -> :unavailable
    end
  end
end
