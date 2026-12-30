defmodule MingaAgent.CommandHelp.Freshness do
  @moduledoc "The read owners' versions, checked when a Session accepts a command Help answer."

  alias Minga.Buffer
  alias Minga.Command.Registry
  alias Minga.Config.Loader
  alias Minga.Keymap.Active

  @enforce_keys [
    :pane_revision,
    :read_config_generation,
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
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          pane_revision: non_neg_integer(),
          read_config_generation: (-> Loader.command_generation()),
          config: reference(),
          keymap: GenServer.server(),
          routing: Active.routing_revision(),
          registry: Registry.server(),
          subject: Registry.subject(),
          selection: :all | {:name, String.t()},
          registrations: [{String.t(), Registry.registration_id()}],
          filetype: {pid(), {atom(), reference()}} | nil
        }

  @doc "Checks that each observed owner still has the same facts."
  @spec current?(t(), non_neg_integer()) :: boolean()
  def current?(%__MODULE__{pane_revision: revision} = witness, revision) do
    witness.read_config_generation.() == {witness.config, :verified} and
      Active.routing_revision(witness.keymap) == {:ok, witness.routing} and
      current_filetype?(witness.filetype) and Registry.available?(witness.registry) and
      Registry.visible_registrations(witness.registry, witness.subject, witness.selection) ==
        witness.registrations and current_filetype?(witness.filetype) and
      Active.routing_revision(witness.keymap) == {:ok, witness.routing} and
      witness.read_config_generation.() == {witness.config, :verified}
  rescue
    ArgumentError -> false
  catch
    :exit, _ -> false
  end

  def current?(%__MODULE__{}, _revision), do: false

  @spec current_filetype?({pid(), {atom(), reference()}} | nil) :: boolean()
  defp current_filetype?(nil), do: true
  defp current_filetype?({pid, version}), do: Buffer.filetype_identity(pid) == version
end
