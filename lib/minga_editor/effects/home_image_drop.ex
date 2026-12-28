defmodule MingaEditor.Effects.HomeImageDrop do
  @moduledoc "Captures the files dropped on an exact Home draft without blocking the Editor."
  @behaviour MingaEditor.Effect

  alias MingaAgent.ImageInput
  alias MingaEditor.Commands.Launchpad
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.State

  @derive {Inspect, except: [:paths]}
  @enforce_keys [:offer, :drop_id, :paths]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          offer: non_neg_integer(),
          drop_id: non_neg_integer(),
          paths: [String.t(), ...]
        }
  @type result :: {:ok, [ImageInput.image(), ...]} | {:error, String.t()}

  @doc "Builds a read request for the admitted offer and drop."
  @spec request(non_neg_integer(), non_neg_integer(), [String.t(), ...]) :: Request.t()
  def request(offer, drop_id, paths) do
    Request.new(
      %__MODULE__{offer: offer, drop_id: drop_id, paths: paths},
      :home_image_drop,
      Policy.fifo(0),
      timeout_ms: 15_000
    )
  end

  @impl true
  @spec run(t()) :: result()
  def run(%__MODULE__{paths: [_ | _] = paths}) do
    paths
    |> Enum.reduce_while({:ok, []}, fn path, {:ok, images} ->
      case ImageInput.capture_snapshot(path) do
        {:ok, image} ->
          {:cont, {:ok, [image | images]}}

        {:error, reason} ->
          {:halt, {:error, ImageInput.refusal_message("the dropped file", reason)}}
      end
    end)
    |> case do
      {:ok, images} -> {:ok, Enum.reverse(images)}
      {:error, _} = error -> error
    end
  end

  @impl true
  @spec apply(State.t(), Outcome.t()) :: {State.t(), Outcome.t()}
  def apply(
        state,
        %Outcome{request: %Request{effect: %__MODULE__{} = effect}, value: value} = outcome
      ) do
    case value do
      {:completed, images} ->
        {Launchpad.composer_images_read(state, effect.offer, effect.drop_id, {:ok, images}),
         outcome}

      {:failed, reason} when is_binary(reason) ->
        {Launchpad.composer_images_read(state, effect.offer, effect.drop_id, {:error, reason}),
         outcome}

      {status, _} when status in [:failed, :canceled] ->
        result = {:error, "The dropped images could not be read."}
        {Launchpad.composer_images_read(state, effect.offer, effect.drop_id, result), outcome}

      _lifecycle ->
        {state, outcome}
    end
  end

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(outcome), do: Outcome.terminal?(outcome)
end
