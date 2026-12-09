defmodule Minga.Extension.Providers do
  @moduledoc """
  Extension API for contributing external agent providers to Minga.

  Call `register/2` from your extension's `init/1` and keep the returned `MingaAgent.Provider.Reporter`. `report_status/3` works from any process.

  This is a compile-time stub. At runtime, the real module in Minga's BEAM VM provides the implementation.
  """

  alias MingaAgent.Provider.Reporter

  @typedoc "Registration failure reason."
  @type register_error ::
          :no_extension_context
          | {:duplicate_provider_id, String.t(), term(), term()}
          | {:invalid_spec, atom()}
          | {:invalid_provider_module, module()}
          | :reserved_provider_id

  @typedoc "Dynamic model entry reported by an external provider."
  @type model_entry :: %{
          required(:id) => String.t(),
          required(:name) => String.t(),
          optional(:description) => String.t() | nil
        }

  @typedoc "Status or model reporting failure reason."
  @type report_error :: :unknown_provider | :stale_reporter | :invalid_status | :invalid_models

  @doc "Registers an agent provider owned by the calling extension."
  @spec register(map() | keyword(), keyword()) :: {:ok, Reporter.t()} | {:error, register_error()}
  def register(_attrs, _opts \\ []), do: raise("minga_sdk is compile-time only")

  @doc "Reports availability through a reporter returned by `register/2`. Works from any process."
  @spec report_status(Reporter.t(), term(), keyword()) :: :ok | {:error, report_error()}
  def report_status(_reporter, _availability, _opts \\ []),
    do: raise("minga_sdk is compile-time only")

  @doc "Reports available models through a reporter returned by `register/2`. Works from any process."
  @spec report_models(Reporter.t(), [model_entry()], keyword()) :: :ok | {:error, report_error()}
  def report_models(_reporter, _models, _opts \\ []),
    do: raise("minga_sdk is compile-time only")
end
