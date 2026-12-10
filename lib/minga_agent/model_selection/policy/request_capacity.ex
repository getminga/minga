defmodule MingaAgent.ModelSelection.Policy.RequestCapacity do
  @moduledoc "Checks the capacity of a prepared request using its measured input and encoded output cap."

  alias MingaAgent.ModelSelection.Policy.Limits

  @type acquisition_error ::
          :invalid_request_body
          | :invalid_count_response
          | :count_transport
          | {:count_http, pos_integer()}

  @typedoc """
  How the prepared input was sized.

  A `{:provider_count, total, prefix}` measurement also carries the provider's count of the fixed prefix (instructions and tool declarations) within the total, so a refusal can say which part does not fit.

  An `{:upper_bound, total, smallest}` measurement is a hosted request body: `total` bounds the whole body, and `smallest` estimates the request compaction could leave, which is everything outside the conversation plus its single largest message. Only `smallest` is checked, so the request is refused up front only when one item cannot fit even after compaction; a whole conversation that is too long is compacted before the request (`MingaAgent.Compaction`) or recovered from the provider's overflow error.
  """
  @type input_measurement ::
          {:provider_count, non_neg_integer()}
          | {:provider_count, non_neg_integer(), non_neg_integer()}
          | {:upper_bound, non_neg_integer()}
          | {:upper_bound, non_neg_integer(), non_neg_integer()}
          | {:estimate, non_neg_integer()}
          | {:unavailable, atom()}
          | {:failed, acquisition_error()}
  @typedoc """
  The output cap the transport actually sends.

  `{:encoded, cap}` is a cap present in the prepared request. `:omitted` means the request carries no cap, so admission cannot reserve output and refuses whenever a limit depends on it. `:unenforced` means the route's transport deliberately sends no cap and the provider applies its own: shared context is checked against the policy reserve, and the evidence records that nothing enforces that reserve.
  """
  @type output_cap :: {:encoded, pos_integer()} | :omitted | :unenforced

  @typedoc "Secret-free evidence and disposition for a single prepared request."
  @type t :: %__MODULE__{
          limits: Limits.t(),
          observed_context: pos_integer() | nil,
          input: input_measurement(),
          output_cap: output_cap(),
          decision: :ok | {:error, refusal()}
        }

  @enforce_keys [:limits, :input, :output_cap, :decision]
  defstruct List.insert_at(@enforce_keys, -1, {:observed_context, nil})

  @typedoc "The estimated smallest request behind an item refusal: everything outside the conversation plus its largest message."
  @type item_overflow :: %{
          item: non_neg_integer(),
          reserve: non_neg_integer(),
          context: pos_integer() | nil,
          input: pos_integer() | nil,
          limit: pos_integer()
        }

  @typedoc "Provider-counted tokens behind a context refusal. `history` is retained history plus the new input."
  @type overflow :: %{
          prefix: non_neg_integer(),
          history: non_neg_integer(),
          reserve: pos_integer(),
          context: pos_integer()
        }

  @type refusal ::
          {:unknown_input_size, atom()}
          | :estimate_not_a_bound
          | {:count_acquisition_failed, acquisition_error()}
          | :missing_capacity
          | :missing_output_cap
          | :input_limit_exceeded
          | :output_limit_exceeded
          | :context_reservation_exceeded
          | {:fixed_prefix_exceeded, overflow()}
          | {:history_exceeded, overflow()}
          | {:item_exceeded, item_overflow()}

  @doc "Reports exact count provenance, reserve, encoded cap, and any uncertainty or refusal."
  @spec assess(Limits.t(), input_measurement(), output_cap(), pos_integer() | nil) :: t()
  def assess(%Limits{} = limits, measurement, cap, observed_context \\ nil) do
    effective_context = context_ceiling(limits.context, observed_context)

    %__MODULE__{
      limits: limits,
      observed_context: observed_context,
      input: measurement,
      output_cap: cap,
      decision: check(limits, measurement, cap, effective_context)
    }
  end

  @spec context_ceiling(pos_integer() | nil, pos_integer() | nil) :: pos_integer() | nil
  defp context_ceiling(nil, observed), do: observed
  defp context_ceiling(configured, nil), do: configured
  defp context_ceiling(configured, observed), do: min(configured, observed)

  @doc """
  Checks each applicable limit, using the greater of the policy reserve and the encoded cap for shared context.

  When the measurement separates the fixed prefix from the rest, a context refusal names the part that does not fit: `{:fixed_prefix_exceeded, overflow}` when the prefix alone leaves no room for the reserve, otherwise `{:history_exceeded, overflow}`.
  """
  @spec check(Limits.t(), input_measurement(), output_cap()) :: :ok | {:error, refusal()}
  def check(%Limits{context: context} = limits, measurement, cap),
    do: check(limits, measurement, cap, context)

  @spec check(Limits.t(), input_measurement(), output_cap(), pos_integer() | nil) ::
          :ok | {:error, refusal()}
  defp check(%Limits{}, {:failed, reason}, _cap, _context),
    do: {:error, {:count_acquisition_failed, reason}}

  defp check(%Limits{}, {:unavailable, reason}, _cap, _context),
    do: {:error, {:unknown_input_size, reason}}

  defp check(%Limits{}, {:estimate, _tokens}, _cap, _context),
    do: {:error, :estimate_not_a_bound}

  defp check(%Limits{} = limits, {method, tokens}, cap, context)
       when method in [:provider_count, :upper_bound] and is_integer(tokens) and tokens >= 0 do
    with :ok <- check_input(limits.input, context, tokens),
         :ok <- check_output(limits, cap) do
      check_context(context, limits.request_output, tokens, cap)
    end
  end

  defp check(%Limits{} = limits, {:upper_bound, total, smallest}, cap, context)
       when is_integer(total) and is_integer(smallest) and smallest >= 0 do
    case check(limits, {:upper_bound, smallest}, cap, context) do
      {:error, reason} when reason in [:input_limit_exceeded, :context_reservation_exceeded] ->
        {:error,
         {:item_exceeded,
          %{
            item: smallest,
            reserve: max(limits.request_output, encoded(cap)),
            context: context,
            input: limits.input,
            # The limit the item actually passes, so the refusal names the right number.
            limit: if(reason == :input_limit_exceeded, do: limits.input, else: context)
          }}}

      result ->
        result
    end
  end

  defp check(%Limits{} = limits, {:provider_count, tokens, prefix}, cap, context)
       when is_integer(tokens) and is_integer(prefix) and prefix >= 0 and prefix <= tokens do
    case check(limits, {:provider_count, tokens}, cap, context) do
      {:error, :context_reservation_exceeded} ->
        {:error, overflow(tokens, prefix, max(limits.request_output, encoded(cap)), context)}

      result ->
        result
    end
  end

  defp check(%Limits{}, {:provider_count, _tokens, _prefix}, _cap, _context),
    do: {:error, {:count_acquisition_failed, :invalid_count_response}}

  @spec encoded(output_cap()) :: non_neg_integer()
  defp encoded({:encoded, cap}), do: cap
  defp encoded(cap) when cap in [:omitted, :unenforced], do: 0

  @spec overflow(non_neg_integer(), non_neg_integer(), pos_integer(), pos_integer()) ::
          {:fixed_prefix_exceeded | :history_exceeded, overflow()}
  defp overflow(tokens, prefix, reserve, context) do
    counts = %{prefix: prefix, history: tokens - prefix, reserve: reserve, context: context}

    if prefix + reserve > context,
      do: {:fixed_prefix_exceeded, counts},
      else: {:history_exceeded, counts}
  end

  @spec check_input(pos_integer() | nil, pos_integer() | nil, non_neg_integer()) ::
          :ok | {:error, :missing_capacity | :input_limit_exceeded}
  defp check_input(nil, nil, _tokens), do: {:error, :missing_capacity}

  defp check_input(limit, _context, tokens) when is_integer(limit) and tokens > limit,
    do: {:error, :input_limit_exceeded}

  defp check_input(_limit, _context, _tokens), do: :ok

  @spec check_output(Limits.t(), output_cap()) ::
          :ok | {:error, :missing_output_cap | :output_limit_exceeded}
  defp check_output(%Limits{output: limit}, :omitted) when is_integer(limit),
    do: {:error, :missing_output_cap}

  defp check_output(%Limits{output: limit}, {:encoded, cap})
       when is_integer(limit) and cap > limit,
       do: {:error, :output_limit_exceeded}

  defp check_output(%Limits{}, _cap), do: :ok

  @spec check_context(pos_integer() | nil, non_neg_integer(), non_neg_integer(), output_cap()) ::
          :ok | {:error, :missing_output_cap | :context_reservation_exceeded}
  defp check_context(nil, _reserve, _tokens, _cap), do: :ok
  defp check_context(_context, _reserve, _tokens, :omitted), do: {:error, :missing_output_cap}

  defp check_context(context, reserve, tokens, :unenforced) do
    if tokens + reserve <= context,
      do: :ok,
      else: {:error, :context_reservation_exceeded}
  end

  defp check_context(context, reserve, tokens, {:encoded, cap}) do
    if tokens + max(reserve, cap) <= context,
      do: :ok,
      else: {:error, :context_reservation_exceeded}
  end
end
