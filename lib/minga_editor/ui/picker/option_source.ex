defmodule MingaEditor.UI.Picker.OptionSource do
  @moduledoc """
  Picker source for describing editor options.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Buffer
  alias Minga.Config.Options
  alias MingaEditor.Commands.Help
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Item.Status

  @impl true
  @spec title() :: String.t()
  def title, do: "Options"

  @impl true
  @spec row_layout() :: MingaEditor.UI.Picker.Source.row_layout()
  def row_layout, do: :aligned_value_rail

  @impl true
  @spec label_style() :: MingaEditor.UI.Picker.Source.label_style()
  def label_style, do: :monospaced

  @impl true
  @spec placeholder() :: String.t()
  def placeholder, do: "Filter options or values…"

  @impl true
  @spec confirm_word() :: String.t()
  def confirm_word, do: "describe"

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{} = context) do
    options_server = options_server(context)
    filetype = current_filetype(context)

    (builtin_items(context) ++ extension_items(options_server, filetype))
    |> sort_grouped()
  end

  @doc "Sorts option items with `Modified` ahead of `All Options`, alphabetically inside each group."
  @spec sort_grouped([Item.t()]) :: [Item.t()]
  def sort_grouped(items) do
    {modified, defaults} = Enum.split_with(items, &(&1.group == "Modified"))
    Enum.sort_by(modified, & &1.label) ++ Enum.sort_by(defaults, & &1.label)
  end

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(%Item{id: {:extension, extension, name}}, state)
      when is_atom(extension) and is_atom(name) do
    Help.describe_extension_option(state, extension, name)
  end

  def on_select(%Item{id: name}, state) when is_atom(name) do
    Help.describe_option(state, name)
  end

  def on_select(_item, state), do: state

  @doc "Builds picker items for all or a selected set of built-in options."
  @spec builtin_items(Context.t(), :all | [Options.option_name()]) :: [Item.t()]
  def builtin_items(%Context{} = context, names \\ :all) do
    options_server = options_server(context)
    filetype = current_filetype(context)
    buffer = active_buffer(context)

    Enum.map(option_specs(names), fn {name, _type, default, description} ->
      current = current_value(options_server, name, filetype, buffer)
      build_option_item(name, Atom.to_string(name), current, default, description)
    end)
  end

  @spec option_specs(:all | [Options.option_name()]) :: [
          {Options.option_name(), term(), term(), String.t()}
        ]
  defp option_specs(:all), do: Options.option_specs()

  defp option_specs(names) when is_list(names) do
    specs = Options.option_specs()
    Enum.map(names, &List.keyfind(specs, &1, 0))
  end

  @spec extension_items(Options.server(), atom() | nil) :: [Item.t()]
  defp extension_items(options_server, filetype) do
    Enum.map(Options.extension_option_specs(options_server), fn %{
                                                                  extension: extension,
                                                                  name: name,
                                                                  default: default,
                                                                  description: description
                                                                } ->
      current =
        Options.get_extension_option_for_filetype(options_server, extension, name, filetype)

      build_option_item(
        {:extension, extension, name},
        "#{extension}.#{name}",
        current,
        default,
        description
      )
    end)
  end

  @spec build_option_item(term(), String.t(), term(), term(), String.t()) :: Item.t()
  defp build_option_item(id, label, current, default, description) do
    changed? = current != default
    value = inspect(current)

    %Item{
      id: id,
      label: label,
      description: value,
      annotation: description,
      status: if(changed?, do: Status.new(:warn, "modified"), else: nil),
      group: if(changed?, do: "Modified", else: "All Options"),
      search_text: String.trim("#{label} #{value} #{description}")
    }
  end

  @spec current_value(Options.server(), Options.option_name(), atom() | nil, pid() | nil) ::
          term()
  defp current_value(options_server, name, filetype, buffer) when is_pid(buffer) do
    case Map.fetch(Buffer.local_options(buffer), name) do
      {:ok, value} -> value
      :error -> Options.get_for_filetype(options_server, name, filetype)
    end
  catch
    :exit, _ -> Options.get_for_filetype(options_server, name, filetype)
  end

  defp current_value(options_server, name, filetype, _buffer) do
    Options.get_for_filetype(options_server, name, filetype)
  end

  @spec options_server(Context.t()) :: Options.server()
  defp options_server(%Context{options_server: nil}), do: Options.default_server()
  defp options_server(%Context{options_server: server}), do: server

  @spec current_filetype(Context.t()) :: atom() | nil
  defp current_filetype(context) do
    case active_buffer(context) do
      nil -> nil
      buffer -> Buffer.filetype(buffer)
    end
  catch
    :exit, _ -> nil
  end

  @spec active_buffer(Context.t()) :: pid() | nil
  defp active_buffer(%Context{buffers: %{active: buffer}}) when is_pid(buffer), do: buffer
  defp active_buffer(_context), do: nil
end
