defmodule Minga.Frontend.Adapter.GUI.InstallOutputDrawerEncoder do
  @moduledoc """
  Emits the Show output drawer (`docs/GUI_PROTOCOL.md`, 0xBA): every kept line once per offer and in every keyframe, then only the lines that arrived since.

  The cache holds what the frontend has: the drawer's header and the offer, and the id of the last line it was sent. A new offer, a keyframe (an empty cache), or older lines pruned past what the frontend has replace the lines (`replace_lines = 1`); otherwise a frame appends the lines after the last one sent, or carries the header alone. The hidden drawer is offer 0 with every other field empty, sent once when it hides and in every keyframe.
  """

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.Wire.Writer
  alias Minga.Protocol.{Encode, Opcodes}
  alias Minga.RenderModel.UI.InstallOutputDrawer

  @typedoc "What the frontend holds: the drawer's header, its offer, and the id of the last line it was sent (0 for none)."
  @type cursor :: {tuple(), non_neg_integer(), non_neg_integer()}

  @doc "Encodes a new offer, new lines, or a changed header; nil when nothing changed."
  @spec encode(InstallOutputDrawer.t(), Caches.t()) :: {binary() | nil, Caches.t()}
  def encode(%InstallOutputDrawer{} = model, %Caches{} = caches) do
    meta =
      {model.focused?, model.name, model.stage, model.stage_label, model.caption, model.hints,
       model.follow?, model.selected, model.marked}

    last = InstallOutputDrawer.last_id(model) || 0

    case {caches.last_install_output_drawer, model.offer} do
      {{^meta, offer, ^last}, offer} ->
        {nil, caches}

      {prior, offer} ->
        {encode_command(model, lines_from(prior, model, offer)),
         %{caches | last_install_output_drawer: {meta, offer, last}}}
    end
  end

  # The id of the first line to send, or :all to replace the lines.
  @spec lines_from(cursor() | nil, InstallOutputDrawer.t(), non_neg_integer()) ::
          :all | pos_integer()
  defp lines_from({_meta, offer, sent}, %InstallOutputDrawer{first_id: first}, offer)
       when offer != 0 and sent + 1 >= first,
       do: sent + 1

  defp lines_from(_prior, _model, _offer), do: :all

  @spec encode_command(InstallOutputDrawer.t(), :all | pos_integer()) :: binary()
  defp encode_command(%InstallOutputDrawer{offer: 0}, _from) do
    fields = %{
      offer: 0,
      focused: 0,
      name: "",
      stage: :waiting,
      stage_label: "",
      caption: "",
      hints: [],
      follow: 0,
      selected_id: 0,
      marked_id: 0,
      replace_lines: 1,
      first_retained_id: 0,
      lines: []
    }

    write(fields)
  end

  defp encode_command(model, from) do
    write(%{
      offer: model.offer,
      focused: flag(model.focused?),
      name: model.name,
      stage: model.stage,
      stage_label: model.stage_label,
      caption: model.caption,
      hints:
        for({action, key, label} <- model.hints, do: %{action: action, key: key, label: label}),
      follow: flag(model.follow?),
      selected_id: model.selected || 0,
      marked_id: model.marked || 0,
      replace_lines: flag(from == :all),
      first_retained_id: model.first_id,
      lines: lines(model, from)
    })
  end

  @spec write(map()) :: binary()
  defp write(fields) do
    payload = fields |> Encode.encode_gui_install_output_drawer() |> :erlang.iolist_to_binary()

    :gui_install_output_drawer
    |> Writer.new()
    |> Writer.uint8(:opcode, Opcodes.gui_install_output_drawer())
    |> Writer.payload32(:payload, payload)
    |> Writer.finish()
  end

  # The kept lines from `from` on, each with its id.
  @spec lines(InstallOutputDrawer.t(), :all | pos_integer()) :: [map()]
  defp lines(%InstallOutputDrawer{count: 0}, _from), do: []
  defp lines(%InstallOutputDrawer{first_id: first} = model, :all), do: lines(model, first)

  defp lines(%InstallOutputDrawer{first_id: first, count: count, lines: queue}, from) do
    skip = from - first

    if skip >= count do
      []
    else
      {_sent, new} = :queue.split(skip, queue)

      new
      |> :queue.to_list()
      |> Enum.with_index(from)
      |> Enum.map(fn {text, id} -> %{id: id, text: text} end)
    end
  end

  @spec flag(boolean()) :: 0 | 1
  defp flag(true), do: 1
  defp flag(false), do: 0
end
