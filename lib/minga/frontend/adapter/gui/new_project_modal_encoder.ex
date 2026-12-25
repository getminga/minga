defmodule Minga.Frontend.Adapter.GUI.NewProjectModalEncoder do
  @moduledoc false

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.Wire.Writer
  alias Minga.Protocol.Opcodes
  alias Minga.RenderModel.UI.NewProjectModal

  @op_gui_new_project_modal Opcodes.gui_new_project_modal()

  @spec encode(NewProjectModal.t() | nil, Caches.t()) :: {binary() | nil, Caches.t()}
  def encode(nil, %Caches{} = caches), do: encode(NewProjectModal.hidden(), caches)

  def encode(%NewProjectModal{} = model, %Caches{} = caches) do
    fp = :erlang.phash2(model)

    if fp != caches.last_new_project_modal_fp do
      {encode_command(model), %{caches | last_new_project_modal_fp: fp}}
    else
      {nil, caches}
    end
  end

  @spec encode_command(NewProjectModal.t()) :: binary()
  def encode_command(%NewProjectModal{visible?: false}) do
    encode_payload(%NewProjectModal{visible?: false})
  end

  def encode_command(%NewProjectModal{} = model) do
    encode_payload(model)
  end

  @spec encode_payload(NewProjectModal.t()) :: binary()
  defp encode_payload(%NewProjectModal{} = model) do
    writer =
      :gui_new_project_modal
      |> Writer.new()
      |> Writer.uint8(:visible, bool_byte(model.visible?))
      |> Writer.uint8(:is_existing_git, bool_byte(model.is_existing_git?))
      |> Writer.uint8(:submitting, bool_byte(model.submitting?))
      |> Writer.uint8(:can_submit, bool_byte(model.can_submit?))
      |> Writer.string16(:title, model.title)
      |> Writer.string16(:path_text, model.path_text)
      |> Writer.string16(:resolved_path, model.resolved_path)
      |> Writer.string16(:error, model.error)
      |> Writer.string16(:status_text, model.status_text)
      |> Writer.string16(:create_hint, model.create_hint)
      |> Writer.string16(:submit_label, model.submit_label)
      |> Writer.string8(:submit_key, model.submit_key)
      |> Writer.string16(:cancel_label, model.cancel_label)
      |> Writer.string8(:cancel_key, model.cancel_key)
      |> Writer.uint8(:step_count, length(model.steps))

    payload =
      model.steps
      |> Enum.reduce(writer, fn label, acc -> Writer.string16(acc, :step_label, label) end)
      |> Writer.uint32(:generation, model.generation)
      |> Writer.uint32(:acknowledged_edit_seq, model.acknowledged_edit_seq)
      |> Writer.finish()

    :gui_new_project_modal
    |> Writer.new()
    |> Writer.append(<<@op_gui_new_project_modal>>)
    |> Writer.payload32(:payload, payload)
    |> Writer.finish()
  end

  @spec bool_byte(boolean()) :: 0 | 1
  defp bool_byte(true), do: 1
  defp bool_byte(false), do: 0
end
