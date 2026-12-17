defmodule Minga.Frontend.Adapter.GUI.InstallOutputDrawerEncoder do
  @moduledoc """
  Emits the Show output drawer: all of a run's lines once per offer, then only the lines that arrived since.

  A run's output only grows, and only its last line can still be growing, so within one offer a later frame resends the last line the frontend has and appends the rest. Header, hints, tint and cursor changes travel without lines.
  """

  alias Minga.Design.Tokens
  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.Wire.Writer
  alias Minga.Protocol.{Encode, Opcodes}
  alias Minga.RenderModel.UI.InstallOutputDrawer

  @typedoc "What the frontend holds: the drawer's metadata, and the offer, count and last line of its lines."
  @type cursor :: {tuple(), non_neg_integer(), non_neg_integer(), String.t() | nil}

  @doc "Encodes a new offer, new lines, or changed metadata; nil when nothing changed."
  @spec encode(InstallOutputDrawer.t(), Caches.t()) :: {binary() | nil, Caches.t()}
  def encode(%InstallOutputDrawer{} = model, %Caches{} = caches) do
    meta =
      {model.offer, model.focused?, model.title, model.state, model.state_label, model.footer,
       model.hints, model.failing, model.cursor, model.follow?}

    count = tuple_size(model.lines)
    cursor = {meta, model.offer, count, last_line(model.lines)}

    case caches.last_install_output_drawer do
      ^cursor ->
        {nil, caches}

      prior ->
        {encode_command(model, from(prior, model.offer, count)),
         %{caches | last_install_output_drawer: cursor}}
    end
  end

  # Where the lines to send start, or :all to replace them. Nil sends none.
  @spec from(cursor() | nil, non_neg_integer(), non_neg_integer()) ::
          :all | non_neg_integer() | nil
  defp from({_meta, offer, held, _last}, offer, count) when count >= held and held > 0,
    do: held - 1

  defp from({_meta, offer, 0, _last}, offer, 0), do: nil
  defp from(_prior, _offer, _count), do: :all

  @spec encode_command(InstallOutputDrawer.t(), :all | non_neg_integer() | nil) :: binary()
  defp encode_command(model, from) do
    fields = %{
      offer: model.offer,
      focused: if(model.focused?, do: 1, else: 0),
      title: model.title,
      state: state_wire(model.state),
      state_label: model.state_label,
      footer: model.footer,
      hints: for({key, label} <- model.hints, do: %{key: key, label: label}),
      failing_id: model.failing || 0,
      cursor_id: model.cursor || 0,
      follow: if(model.follow?, do: 1, else: 0),
      replace_lines: if(from == :all, do: 1, else: 0),
      lines: lines(model.lines, from)
    }

    payload = fields |> Encode.encode_gui_install_output_drawer() |> :erlang.iolist_to_binary()

    :gui_install_output_drawer
    |> Writer.new()
    |> Writer.uint8(:opcode, Opcodes.gui_install_output_drawer())
    |> Writer.payload32(:payload, payload)
    |> Writer.finish()
  end

  @spec lines(tuple(), :all | non_neg_integer() | nil) :: [map()]
  defp lines(_lines, nil), do: []
  defp lines(lines, :all), do: lines(lines, 0)

  defp lines(lines, from) when from >= tuple_size(lines), do: []

  defp lines(lines, from) do
    for index <- from..(tuple_size(lines) - 1)//1,
        do: %{id: index + 1, text: elem(lines, index)}
  end

  @spec last_line(tuple()) :: String.t() | nil
  defp last_line({}), do: nil
  defp last_line(lines), do: elem(lines, tuple_size(lines) - 1)

  @spec state_wire(Tokens.state_id() | nil) :: non_neg_integer()
  defp state_wire(nil), do: 0
  defp state_wire(state), do: Tokens.state_wire(state)
end
