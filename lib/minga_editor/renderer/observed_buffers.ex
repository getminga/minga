defmodule MingaEditor.Renderer.ObservedBuffers do
  @moduledoc """
  Renderer-local buffer monitor owner.

  Only a `:DOWN` with both the PID and its current monitor reference retires a buffer.
  """

  alias Minga.Buffer.RendererConsume
  alias MingaEditor.Renderer.SourceAuthorship

  @type t :: %__MODULE__{
          monitors: %{optional(pid()) => reference()},
          authorship: %{optional(pid()) => SourceAuthorship.t()}
        }

  defstruct monitors: %{}, authorship: %{}

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @spec reconcile(t(), MapSet.t(pid())) :: t()
  def reconcile(%__MODULE__{} = observed, %MapSet{} = buffers) do
    Enum.each(observed.monitors, fn {buffer, ref} ->
      if not MapSet.member?(buffers, buffer), do: Process.demonitor(ref, [:flush])
    end)

    monitors =
      Map.new(buffers, fn buffer ->
        {buffer, Map.get_lazy(observed.monitors, buffer, fn -> Process.monitor(buffer) end)}
      end)

    %{
      observed
      | monitors: monitors,
        authorship: Map.take(observed.authorship, Map.keys(monitors))
    }
  end

  @spec drop_down(t(), reference(), pid()) :: {t(), boolean()}
  def drop_down(%__MODULE__{} = observed, ref, buffer)
      when is_reference(ref) and is_pid(buffer) do
    case Map.get(observed.monitors, buffer) do
      ^ref ->
        {%{
           observed
           | monitors: Map.delete(observed.monitors, buffer),
             authorship: Map.delete(observed.authorship, buffer)
         }, true}

      _other ->
        {observed, false}
    end
  end

  @spec review_source(t(), pid()) :: SourceAuthorship.t() | nil
  def review_source(%__MODULE__{authorship: sources}, buffer), do: Map.get(sources, buffer)

  @spec install_review(t(), pid(), RendererConsume.t()) :: t()
  def install_review(%__MODULE__{} = observed, buffer, consumed) do
    case SourceAuthorship.install(review_source(observed, buffer), consumed) do
      nil -> %{observed | authorship: Map.delete(observed.authorship, buffer)}
      source -> %{observed | authorship: Map.put(observed.authorship, buffer, source)}
    end
  end

  @spec reset_review(t()) :: t()
  def reset_review(%__MODULE__{} = observed), do: %{observed | authorship: %{}}

  @spec monitored_versions(t(), %{optional(pid()) => non_neg_integer()}) :: %{
          optional(pid()) => non_neg_integer()
        }
  def monitored_versions(%__MODULE__{} = observed, versions) when is_map(versions),
    do: Map.take(versions, Map.keys(observed.monitors))
end
