defmodule MingaAgent.Session.JobLedger.Record do
  @moduledoc """
  One shell job as the owning Session knows it.

  The record holds the job's identity, the JobOwner epoch that ran it, its tagged lifecycle status, a reference to its retained output plus a bounded preview, wall-clock timestamps, and the state of its completion notice. The exit code lives in the terminal status, separate from output text, so a command that prints `PASS` and exits 42 reports failure with exit 42.

  A named job is a service: it runs until it exits or is stopped, with no deadline (`timeout_secs: :infinity`), and it may carry a readiness condition (an output pattern, a TCP port, or both). `readiness` tracks that condition separately from the lifecycle status, so a service can be running but not yet ready, or running after its readiness wait timed out. A job started in the background or as a service reads standard input from a pipe the agent can write (`input?`); a foreground job reads `/dev/null`, so a command that reads input fails fast instead of waiting.

  A foreground job still running after the auto-background threshold is moved to the background (`background/1`): its caller gets the job id instead of the result, and its end is delivered as a notice like any background job.

  Transitions dispatch on the status tag. Settling or interrupting a record that has already left `:running` returns it unchanged, so exactly one terminal transition takes effect. `MingaAgent.Session.JobLedger` is the only caller.
  """

  alias MingaAgent.Tool.Invocation
  alias MingaAgent.Tool.Output.Codec, as: OutputCodec
  alias MingaAgent.Tool.Output.Reference
  alias MingaAgent.Tools.OutputLimit

  @preview_bytes 4_096

  @typedoc "Stable job identifier, unique within a session."
  @type id :: String.t()

  @typedoc "Generation of the JobOwner process that ran the job."
  @type epoch :: pos_integer()

  @typedoc "Outcome of a job that ran to an observed end."
  @type outcome :: :completed | :failed | :timeout | :cancelled | :crashed

  @typedoc "Why a running job lost its supervisor before an observed end."
  @type interrupt_reason :: :owner_down | :restart

  @typedoc "Job lifecycle status."
  @type status ::
          :running
          | {:terminal, outcome(), exit_code :: integer() | nil}
          | {:interrupted, interrupt_reason()}

  @typedoc "Delivery state of the completion notice for the owning agent."
  @type notice :: :none | :pending | :delivered

  @typedoc "Captured output facts reported when a job ends."
  @type output :: %{reference: Reference.t() | nil, preview: String.t() | nil}

  @typedoc "What a service waits for before it is ready: an output pattern, a TCP port on 127.0.0.1, or both."
  @type ready_condition :: %{pattern: String.t() | nil, port: 1..65_535 | nil}

  @typedoc "Where a service is with its readiness condition; `:none` for a job without one."
  @type readiness :: :none | :waiting | :ready | :timed_out

  @typedoc "Facts the caller supplies when admitting a job. `name` and `ready` are optional and make a service."
  @type spec :: %{
          required(:command) => String.t(),
          required(:cwd) => String.t(),
          required(:background?) => boolean(),
          required(:timeout_secs) => pos_integer() | :infinity,
          optional(:name) => String.t() | nil,
          optional(:ready) => ready_condition() | nil,
          optional(:tool_call_key) => Invocation.key() | nil
        }

  @type t :: %__MODULE__{
          id: id(),
          epoch: epoch(),
          command: String.t(),
          cwd: String.t(),
          background?: boolean(),
          timeout_secs: pos_integer() | :infinity,
          name: String.t() | nil,
          ready: ready_condition() | nil,
          readiness: readiness(),
          input?: boolean(),
          tool_call_key: Invocation.key() | nil,
          status: status(),
          output_ref: Reference.t() | nil,
          preview: String.t() | nil,
          started_at: DateTime.t(),
          finished_at: DateTime.t() | nil,
          notice: notice()
        }

  @enforce_keys [:id, :epoch, :command, :cwd, :background?, :timeout_secs, :started_at]
  defstruct [
    :id,
    :epoch,
    :command,
    :cwd,
    :background?,
    :timeout_secs,
    :started_at,
    :output_ref,
    :preview,
    :finished_at,
    name: nil,
    ready: nil,
    readiness: :none,
    input?: false,
    tool_call_key: nil,
    status: :running,
    notice: :none
  ]

  @doc "Returns the maximum preview size in bytes."
  @spec preview_bytes() :: pos_integer()
  def preview_bytes, do: @preview_bytes

  @doc "Builds a running record for an admitted job."
  @spec admit(id(), epoch(), spec(), DateTime.t()) :: t()
  def admit(id, epoch, spec, %DateTime{} = now)
      when is_binary(id) and is_integer(epoch) and epoch > 0 do
    name = Map.get(spec, :name)
    ready = Map.get(spec, :ready)
    background? = Map.fetch!(spec, :background?) or is_binary(name)

    %__MODULE__{
      id: id,
      epoch: epoch,
      command: Map.fetch!(spec, :command),
      cwd: Map.fetch!(spec, :cwd),
      background?: background?,
      timeout_secs: if(is_binary(name), do: :infinity, else: Map.fetch!(spec, :timeout_secs)),
      name: name,
      ready: if(is_binary(name), do: ready),
      readiness: if(is_binary(name) and ready != nil, do: :waiting, else: :none),
      input?: background?,
      tool_call_key: normalize_tool_call_key(Map.get(spec, :tool_call_key)),
      started_at: now
    }
  end

  @doc "True for a named job, which runs as a service."
  @spec service?(t()) :: boolean()
  def service?(%__MODULE__{name: name}), do: is_binary(name)

  @doc """
  Moves a running foreground job to the background: its caller stops waiting and its end becomes a pending notice. Any other record is returned unchanged.
  """
  @spec background(t()) :: t()
  def background(%__MODULE__{status: :running, background?: false} = record),
    do: %{record | background?: true}

  def background(%__MODULE__{} = record), do: record

  @doc "Records the outcome of a running service's readiness wait. Any other record is returned unchanged."
  @spec readiness(t(), :ready | :timed_out) :: t()
  def readiness(%__MODULE__{status: :running, readiness: :waiting} = record, outcome)
      when outcome in [:ready, :timed_out],
      do: %{record | readiness: outcome}

  def readiness(%__MODULE__{} = record, _outcome), do: record

  @doc """
  Records the observed end of a running job.

  A background job gets a pending notice; a foreground job's caller already received the result, so it gets none. A record that is no longer running is returned unchanged.
  """
  @spec settle(t(), outcome(), integer() | nil, output(), DateTime.t()) :: t()
  def settle(%__MODULE__{status: :running} = record, outcome, exit_code, output, now)
      when outcome in [:completed, :failed, :timeout, :cancelled, :crashed] and
             (is_nil(exit_code) or is_integer(exit_code)) do
    %{
      record
      | status: {:terminal, outcome, exit_code},
        readiness: finished_readiness(record.readiness),
        output_ref: Map.get(output, :reference),
        preview: bounded_preview(Map.get(output, :preview)),
        finished_at: now,
        notice: finished_notice(record)
    }
  end

  def settle(%__MODULE__{status: {:terminal, _outcome, _exit_code}} = record, _, _, _, _),
    do: record

  def settle(%__MODULE__{status: {:interrupted, _reason}} = record, _, _, _, _), do: record

  @doc "Marks a running job whose supervisor is gone. Its outcome is unknown, so it is never reported as running or rerun."
  @spec interrupt(t(), interrupt_reason(), DateTime.t()) :: t()
  def interrupt(%__MODULE__{status: :running} = record, reason, now)
      when reason in [:owner_down, :restart] do
    %{
      record
      | status: {:interrupted, reason},
        readiness: finished_readiness(record.readiness),
        finished_at: now,
        notice: finished_notice(record)
    }
  end

  def interrupt(%__MODULE__{status: {:terminal, _outcome, _exit_code}} = record, _reason, _now),
    do: record

  def interrupt(%__MODULE__{status: {:interrupted, _reason}} = record, _reason2, _now), do: record

  @doc "Marks a pending notice delivered. Other notice states are unchanged."
  @spec deliver_notice(t()) :: t()
  def deliver_notice(%__MODULE__{notice: :pending} = record), do: %{record | notice: :delivered}

  def deliver_notice(%__MODULE__{notice: notice} = record) when notice in [:none, :delivered],
    do: record

  @doc "Returns true while the job's process may still be running."
  @spec running?(t()) :: boolean()
  def running?(%__MODULE__{status: :running}), do: true
  def running?(%__MODULE__{}), do: false

  @doc "Returns true when the record may be evicted: it has ended and owes no notice."
  @spec evictable?(t()) :: boolean()
  def evictable?(%__MODULE__{status: :running}), do: false
  def evictable?(%__MODULE__{notice: :pending}), do: false
  def evictable?(%__MODULE__{}), do: true

  @doc "Returns the user-visible status name."
  @spec status_name(t()) :: :running | outcome() | :interrupted
  def status_name(%__MODULE__{status: :running}), do: :running
  def status_name(%__MODULE__{status: {:terminal, outcome, _exit_code}}), do: outcome
  def status_name(%__MODULE__{status: {:interrupted, _reason}}), do: :interrupted

  @doc "Returns the observed exit code, or nil when none was observed."
  @spec exit_code(t()) :: integer() | nil
  def exit_code(%__MODULE__{status: {:terminal, _outcome, exit_code}}), do: exit_code
  def exit_code(%__MODULE__{}), do: nil

  @doc """
  Encodes the record as a JSON-safe map for the session snapshot.

  The map holds identity, status, output reference, preview, timestamps and notice state. It never holds a process or monitor, so a decoded record is history, not live authority.
  """
  @spec encode(t()) :: map()
  def encode(%__MODULE__{} = record) do
    encoded = %{
      "id" => record.id,
      "epoch" => record.epoch,
      "command" => record.command,
      "cwd" => record.cwd,
      "background" => record.background?,
      "timeout_secs" => encode_timeout(record.timeout_secs),
      "service" => encode_service(record),
      "input" => record.input?,
      "status" => encode_status(record.status),
      "output_ref" => OutputCodec.encode_reference(record.output_ref),
      "preview" => record.preview,
      "started_at" => DateTime.to_iso8601(record.started_at),
      "finished_at" => encode_datetime(record.finished_at),
      "notice" => Atom.to_string(record.notice)
    }

    case record.tool_call_key do
      {req, cp, call} -> Map.put(encoded, "tool_call_key", [req, cp, call])
      nil -> encoded
    end
  end

  @doc """
  Decodes a record written by `encode/1`. Rejects any field with an unknown tag or wrong type.

  A record saved before services existed has no `"service"` or `"input"` field; it decodes as an unnamed job without input.
  """
  @spec decode(term()) :: {:ok, t()} | {:error, :invalid_job_record}
  def decode(%{"tool_call_key" => [req, cp, call]} = encoded)
      when map_size(encoded) == 15 and is_binary(req) and req != "" and is_binary(cp) and cp != "" and
             is_binary(call) and call != "" do
    case encoded |> Map.delete("tool_call_key") |> decode() do
      {:ok, record} -> {:ok, %{record | tool_call_key: {req, cp, call}}}
      {:error, :invalid_job_record} -> {:error, :invalid_job_record}
    end
  end

  def decode(%{"service" => service, "input" => input?} = encoded)
      when map_size(encoded) == 14 and is_boolean(input?) do
    with {:ok, record} <- encoded |> Map.drop(["service", "input"]) |> decode(),
         {:ok, {name, ready, readiness}} <- decode_service(service),
         :ok <- validate_service(record, name, ready, readiness) do
      {:ok, %{record | name: name, ready: ready, readiness: readiness, input?: input?}}
    else
      _invalid -> {:error, :invalid_job_record}
    end
  end

  def decode(
        %{
          "id" => id,
          "epoch" => epoch,
          "command" => command,
          "cwd" => cwd,
          "background" => background?,
          "timeout_secs" => timeout_secs,
          "status" => status,
          "output_ref" => output_ref,
          "preview" => preview,
          "started_at" => started_at,
          "finished_at" => finished_at,
          "notice" => notice
        } = encoded
      )
      when map_size(encoded) == 12 and is_binary(id) and id != "" and is_integer(epoch) and
             epoch > 0 and is_binary(command) and is_binary(cwd) and is_boolean(background?) do
    with :ok <- validate_bounds(timeout_secs, preview),
         {:ok, status} <- decode_status(status),
         {:ok, notice} <- decode_notice(notice),
         {:ok, %DateTime{} = started_at} <- decode_datetime(started_at),
         {:ok, finished_at} <- decode_datetime(finished_at),
         :ok <- validate_finish(status, finished_at, notice, background?),
         {:ok, output_ref} <- decode_reference(output_ref) do
      {:ok,
       %__MODULE__{
         id: id,
         epoch: epoch,
         command: command,
         cwd: cwd,
         background?: background?,
         timeout_secs: timeout_secs || :infinity,
         status: status,
         output_ref: output_ref,
         preview: preview,
         started_at: started_at,
         finished_at: finished_at,
         notice: notice
       }}
    else
      _invalid -> {:error, :invalid_job_record}
    end
  end

  def decode(_invalid), do: {:error, :invalid_job_record}

  @spec validate_bounds(term(), term()) :: :ok | :error
  defp validate_bounds(timeout_secs, preview)
       when ((is_integer(timeout_secs) and timeout_secs > 0) or is_nil(timeout_secs)) and
              (is_nil(preview) or (is_binary(preview) and byte_size(preview) <= @preview_bytes)),
       do: :ok

  defp validate_bounds(_timeout_secs, _preview), do: :error

  @spec encode_timeout(pos_integer() | :infinity) :: pos_integer() | nil
  defp encode_timeout(:infinity), do: nil
  defp encode_timeout(secs), do: secs

  @spec encode_service(t()) :: map() | nil
  defp encode_service(%__MODULE__{name: nil}), do: nil

  defp encode_service(%__MODULE__{name: name, ready: ready, readiness: readiness}) do
    %{
      "name" => name,
      "pattern" => ready && ready.pattern,
      "port" => ready && ready.port,
      "readiness" => Atom.to_string(readiness)
    }
  end

  @spec decode_service(term()) ::
          {:ok, {String.t() | nil, ready_condition() | nil, readiness()}} | :error
  defp decode_service(nil), do: {:ok, {nil, nil, :none}}

  defp decode_service(
         %{
           "name" => name,
           "pattern" => pattern,
           "port" => port,
           "readiness" => readiness
         } = encoded
       )
       when map_size(encoded) == 4 and is_binary(name) and name != "" and
              (is_nil(pattern) or is_binary(pattern)) and
              (is_nil(port) or port in 1..65_535) do
    ready = if pattern == nil and port == nil, do: nil, else: %{pattern: pattern, port: port}

    case decode_readiness(readiness) do
      {:ok, readiness} -> {:ok, {name, ready, readiness}}
      :error -> :error
    end
  end

  defp decode_service(_invalid), do: :error

  @spec validate_service(t(), String.t() | nil, ready_condition() | nil, readiness()) ::
          :ok | :error
  defp validate_service(_record, nil, nil, :none), do: :ok

  defp validate_service(
         %__MODULE__{background?: true, timeout_secs: :infinity, status: status},
         name,
         ready,
         readiness
       )
       when is_binary(name) and
              ((is_nil(ready) and readiness == :none) or
                 (not is_nil(ready) and
                    (readiness in [:ready, :timed_out] or
                       (status == :running and readiness == :waiting)))),
       do: :ok

  defp validate_service(_record, _name, _ready, _readiness), do: :error

  @spec decode_readiness(term()) :: {:ok, readiness()} | :error
  defp decode_readiness("none"), do: {:ok, :none}
  defp decode_readiness("waiting"), do: {:ok, :waiting}
  defp decode_readiness("ready"), do: {:ok, :ready}
  defp decode_readiness("timed_out"), do: {:ok, :timed_out}
  defp decode_readiness(_invalid), do: :error

  @spec encode_status(status()) :: map()
  defp encode_status(:running), do: %{"state" => "running"}

  defp encode_status({:terminal, outcome, exit_code}),
    do: %{"state" => "terminal", "outcome" => Atom.to_string(outcome), "exit_code" => exit_code}

  defp encode_status({:interrupted, reason}),
    do: %{"state" => "interrupted", "reason" => Atom.to_string(reason)}

  @spec decode_status(term()) :: {:ok, status()} | :error
  defp decode_status(%{"state" => "running"} = encoded) when map_size(encoded) == 1,
    do: {:ok, :running}

  defp decode_status(
         %{"state" => "terminal", "outcome" => outcome, "exit_code" => exit_code} = encoded
       )
       when map_size(encoded) == 3 and (is_nil(exit_code) or is_integer(exit_code)) do
    case decode_outcome(outcome) do
      {:ok, outcome} -> {:ok, {:terminal, outcome, exit_code}}
      :error -> :error
    end
  end

  defp decode_status(%{"state" => "interrupted", "reason" => "owner_down"} = encoded)
       when map_size(encoded) == 2,
       do: {:ok, {:interrupted, :owner_down}}

  defp decode_status(%{"state" => "interrupted", "reason" => "restart"} = encoded)
       when map_size(encoded) == 2,
       do: {:ok, {:interrupted, :restart}}

  defp decode_status(_invalid), do: :error

  @spec decode_outcome(term()) :: {:ok, outcome()} | :error
  defp decode_outcome("completed"), do: {:ok, :completed}
  defp decode_outcome("failed"), do: {:ok, :failed}
  defp decode_outcome("timeout"), do: {:ok, :timeout}
  defp decode_outcome("cancelled"), do: {:ok, :cancelled}
  defp decode_outcome("crashed"), do: {:ok, :crashed}
  defp decode_outcome(_invalid), do: :error

  @spec decode_notice(term()) :: {:ok, notice()} | :error
  defp decode_notice("none"), do: {:ok, :none}
  defp decode_notice("pending"), do: {:ok, :pending}
  defp decode_notice("delivered"), do: {:ok, :delivered}
  defp decode_notice(_invalid), do: :error

  # A running record has no end time and owes no notice yet; an ended foreground record owes no notice.
  @spec validate_finish(status(), DateTime.t() | nil, notice(), boolean()) :: :ok | :error
  defp validate_finish(:running, nil, :none, _background?), do: :ok
  defp validate_finish(:running, _finished_at, _notice, _background?), do: :error
  defp validate_finish(_ended, %DateTime{}, :none, false), do: :ok
  defp validate_finish(_ended, %DateTime{}, _notice, false), do: :error
  defp validate_finish(_ended, %DateTime{}, _notice, true), do: :ok
  defp validate_finish(_ended, nil, _notice, _background?), do: :error

  @spec encode_datetime(DateTime.t() | nil) :: String.t() | nil
  defp encode_datetime(nil), do: nil
  defp encode_datetime(%DateTime{} = datetime), do: DateTime.to_iso8601(datetime)

  @spec decode_datetime(term()) :: {:ok, DateTime.t() | nil} | :error
  defp decode_datetime(nil), do: {:ok, nil}

  defp decode_datetime(encoded) when is_binary(encoded) do
    case DateTime.from_iso8601(encoded) do
      {:ok, datetime, _offset} -> {:ok, datetime}
      {:error, _reason} -> :error
    end
  end

  defp decode_datetime(_invalid), do: :error

  @spec decode_reference(term()) :: {:ok, Reference.t() | nil} | :error
  defp decode_reference(encoded) do
    case OutputCodec.decode_reference(encoded) do
      {:ok, reference} -> {:ok, reference}
      {:error, _reason} -> :error
    end
  end

  @spec finished_readiness(readiness()) :: readiness()
  defp finished_readiness(:waiting), do: :timed_out
  defp finished_readiness(readiness), do: readiness

  @spec finished_notice(t()) :: notice()
  defp finished_notice(%__MODULE__{background?: true}), do: :pending
  defp finished_notice(%__MODULE__{background?: false}), do: :none

  @spec bounded_preview(String.t() | nil) :: String.t() | nil
  defp bounded_preview(nil), do: nil

  defp bounded_preview(text) when is_binary(text),
    do: OutputLimit.utf8_prefix(text, @preview_bytes)

  @spec normalize_tool_call_key(term()) :: Invocation.key() | nil
  defp normalize_tool_call_key({req, cp, call})
       when is_binary(req) and req != "" and is_binary(cp) and cp != "" and is_binary(call) and
              call != "",
       do: {req, cp, call}

  defp normalize_tool_call_key(_other), do: nil
end
