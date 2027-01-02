defmodule MingaAgent.CommandHelp.Freshness do
  @moduledoc "The read owners' versions, checked when a Session accepts a command Help answer."

  alias Minga.Buffer
  alias Minga.Command.Registry
  alias Minga.Config.Loader
  alias Minga.Keymap.Active
  alias Minga.LiveDefinition.Admission

  @enforce_keys [
    :pane_revision,
    :loader,
    :config,
    :keymap,
    :routing,
    :registry,
    :subject,
    :selection,
    :registrations,
    :filetype
  ]
  @derive {Inspect, only: []}
  defstruct [{:trial_view, nil} | @enforce_keys]

  @type t :: %__MODULE__{
          pane_revision: non_neg_integer(),
          loader: GenServer.server(),
          config: reference(),
          keymap: GenServer.server(),
          routing: Active.routing_revision(),
          registry: Registry.server(),
          subject: Registry.subject(),
          selection: :all | {:name, String.t()},
          registrations: [{String.t(), Registry.registration_id()}],
          filetype: {pid(), {atom(), reference()}} | nil,
          trial_view: {pid(), String.t() | nil, [reference()]} | nil
        }

  @doc "Checks that each observed owner still has the same facts."
  @spec current?(t(), non_neg_integer()) :: boolean()
  def current?(%__MODULE__{pane_revision: revision} = witness, revision) do
    Loader.command_generation(witness.loader) == {witness.config, :verified} and
      Active.routing_revision(witness.keymap) == {:ok, witness.routing} and
      current_filetype?(witness.filetype) and Registry.available?(witness.registry) and
      Registry.visible_registrations(witness.registry, witness.subject, witness.selection) ==
        witness.registrations and current_trials?(witness.trial_view) and
      current_filetype?(witness.filetype) and
      Active.routing_revision(witness.keymap) == {:ok, witness.routing} and
      Loader.command_generation(witness.loader) == {witness.config, :verified}
  rescue
    ArgumentError -> false
  catch
    :exit, _ -> false
  end

  def current?(%__MODULE__{}, _revision), do: false

  defp current_trials?(nil), do: true
  defp current_trials?(witness), do: Admission.current_view?(witness)

  @spec current_filetype?({pid(), {atom(), reference()}} | nil) :: boolean()
  defp current_filetype?(nil), do: true
  defp current_filetype?({pid, version}), do: Buffer.filetype_identity(pid) == version
end
