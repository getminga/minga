defmodule MingaEditor.Effects.HomeImageDrop do
  @moduledoc "Captures files or raw image bytes dropped on an exact Home draft without blocking the Editor."
  @behaviour MingaEditor.Effect

  alias MingaAgent.ImageInput
  alias MingaEditor.Commands.Launchpad
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.State

  @derive {Inspect, except: [:source]}
  @enforce_keys [:offer, :drop_id, :source]
  defstruct @enforce_keys

  @type source :: {:paths, [String.t(), ...]} | {:data, ImageInput.drop_or_paste_payload()}
  @type provenance :: :files | {:data, display_name :: String.t(), source_label :: String.t()}
  @type t :: %__MODULE__{
          offer: non_neg_integer(),
          drop_id: non_neg_integer(),
          source: source()
        }
  @type result ::
          {:ok, [ImageInput.image(), ...]}
          | {:error, String.t() | {:refusal, ImageInput.refusal()}}

  @doc "Builds a read request for file paths dropped on the admitted offer."
  @spec request(non_neg_integer(), non_neg_integer(), [String.t(), ...]) :: Request.t()
  def request(offer, drop_id, paths) do
    Request.new(
      %__MODULE__{offer: offer, drop_id: drop_id, source: {:paths, paths}},
      :home_image_drop,
      Policy.fifo(0),
      timeout_ms: 20_000
    )
  end

  @doc "Builds a validation request for raw or prepared image bytes dropped on the admitted offer."
  @spec request_data(
          non_neg_integer(),
          non_neg_integer(),
          ImageInput.drop_or_paste_payload()
        ) :: Request.t()
  def request_data(offer, drop_id, image_data) do
    Request.new(
      %__MODULE__{offer: offer, drop_id: drop_id, source: {:data, image_data}},
      :home_image_drop,
      Policy.fifo(0),
      timeout_ms: 20_000
    )
  end

  @doc "Returns provenance metadata for `*Messages*` logging when the drop settles."
  @spec provenance(t()) :: provenance()
  def provenance(%__MODULE__{source: {:paths, _paths}}), do: :files

  def provenance(%__MODULE__{
        source: {:data, %{source_label: source_label} = image_data}
      }) do
    display_name = ImageInput.raw_display_name(image_data)
    {:data, display_name, source_label}
  end

  @impl true
  @spec run(t()) :: result()
  def run(%__MODULE__{source: {:paths, [_ | _] = paths}}) do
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

  def run(%__MODULE__{source: {:data, %{result: {:ok, image}}}}) do
    {:ok, [image]}
  end

  def run(%__MODULE__{source: {:data, %{result: {:error, reason}}}}) do
    {:error, {:refusal, reason}}
  end

  def run(%__MODULE__{
        source:
          {:data,
           %{
             media_type: media_type,
             suggested_name: suggested_name,
             data: data
           }}
      }) do
    case ImageInput.from_bytes(data, suggested_name: suggested_name, media_type: media_type) do
      {:ok, image} -> {:ok, [image]}
      {:error, reason} -> {:error, {:refusal, reason}}
    end
  end

  @impl true
  @spec apply(State.t(), Outcome.t()) :: {State.t(), Outcome.t()}
  def apply(
        state,
        %Outcome{request: %Request{effect: %__MODULE__{} = effect}, value: value} = outcome
      ) do
    prov = provenance(effect)

    case value do
      {:completed, images} ->
        {Launchpad.composer_images_read(state, effect.offer, effect.drop_id, {:ok, images}, prov),
         outcome}

      {:failed, {:refusal, reason}} ->
        {Launchpad.composer_images_read(
           state,
           effect.offer,
           effect.drop_id,
           {:error, {:refusal, reason}},
           prov
         ), outcome}

      {:failed, reason} when is_binary(reason) ->
        {Launchpad.composer_images_read(
           state,
           effect.offer,
           effect.drop_id,
           {:error, reason},
           prov
         ), outcome}

      {status, _} when status in [:failed, :canceled] ->
        result = {:error, "The dropped images could not be read."}

        {Launchpad.composer_images_read(state, effect.offer, effect.drop_id, result, prov),
         outcome}

      _lifecycle ->
        {state, outcome}
    end
  end

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(outcome), do: Outcome.terminal?(outcome)
end
