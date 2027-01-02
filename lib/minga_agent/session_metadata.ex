defmodule MingaAgent.SessionMetadata do
  @moduledoc """
  Lightweight session metadata for the session picker and history display.

  Contains just enough information to render a session list entry without
  loading the full conversation history. Built from session state via
  `from_state/1` or loaded from the session store.
  """

  @typedoc "Session metadata."
  @type t :: %__MODULE__{
          id: String.t(),
          title: String.t() | nil,
          archived?: boolean(),
          model_name: String.t(),
          provider_name: String.t(),
          provider_id: String.t() | nil,
          created_at: DateTime.t() | nil,
          last_message_at: DateTime.t(),
          message_count: non_neg_integer(),
          turn_count: non_neg_integer(),
          first_prompt: String.t() | nil,
          cost: float(),
          status: MingaAgent.Session.status(),
          workdir: String.t() | nil,
          active_request_id: String.t() | nil
        }

  @enforce_keys [:id, :model_name, :created_at, :last_message_at]
  defstruct id: nil,
            title: nil,
            archived?: false,
            model_name: nil,
            provider_name: "unknown",
            provider_id: nil,
            created_at: nil,
            last_message_at: nil,
            message_count: 0,
            turn_count: 0,
            first_prompt: nil,
            cost: 0.0,
            status: :idle,
            workdir: nil,
            # Request of the running turn, if any. An abort that names it cannot stop a later turn.
            active_request_id: nil

  @greetings ~r/\A(?:hey|hi|hello|yo|sup|thanks|thank you|ok|okay|ping|test)(?:[\s,!.]*(?:there|minga|team|all))?[.!?,]*\z/iu
  @boilerplate_prefixes [
    ~r/\Acheck the logs[.!:,;\s]+/iu,
    ~r/\alook at this[.!:,;\s]+/iu,
    ~r/\aquick question[.!:,;\s]+/iu,
    ~r/\acan you help me(?: with)?\s+/iu,
    ~r/\aplease\s+/iu
  ]
  @trailing_stopwords MapSet.new(~w(a an and as at by for from in into of on or the to with))
  @max_default_title_graphemes 48

  @doc """
  Derives a short, meaningful default title from a single prompt string, or `nil` when the prompt is empty or only a bare greeting.

  An explicit `custom_title` always takes precedence over this fallback.
  """
  @spec default_title(String.t() | nil) :: String.t() | nil
  def default_title(nil), do: nil

  def default_title(text) when is_binary(text) do
    text
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.find(&(&1 != ""))
    |> case do
      nil -> nil
      line -> normalize_default_title(line)
    end
  end

  @doc """
  Derives a short, meaningful default title from a list of user prompts, skipping bare greetings when a later prompt describes the task.
  """
  @spec default_title_from_prompts([String.t()]) :: String.t() | nil
  def default_title_from_prompts(prompts) when is_list(prompts) do
    Enum.find_value(prompts, &default_title/1)
  end

  @spec normalize_default_title(String.t()) :: String.t() | nil
  defp normalize_default_title(line) do
    collapsed = line |> String.replace(~r/\s+/u, " ") |> String.trim()

    if collapsed == "" or Regex.match?(@greetings, collapsed) do
      nil
    else
      collapsed
      |> strip_boilerplate()
      |> String.trim_trailing(".")
      |> String.trim()
      |> word_bound_truncate(@max_default_title_graphemes)
      |> case do
        "" -> nil
        title -> title
      end
    end
  end

  @spec strip_boilerplate(String.t()) :: String.t()
  defp strip_boilerplate(text) do
    Enum.reduce(@boilerplate_prefixes, text, fn pattern, acc ->
      case Regex.replace(pattern, acc, "", global: false) do
        "" -> acc
        stripped -> capitalize_leading(String.trim(stripped))
      end
    end)
  end

  @spec capitalize_leading(String.t()) :: String.t()
  defp capitalize_leading(<<first::utf8, rest::binary>>),
    do: String.upcase(<<first::utf8>>) <> rest

  defp capitalize_leading(""), do: ""

  @spec word_bound_truncate(String.t(), pos_integer()) :: String.t()
  defp word_bound_truncate(text, max_graphemes) do
    if String.length(text) <= max_graphemes do
      text
    else
      sliced = String.slice(text, 0, max_graphemes)

      trimmed =
        case Regex.run(~r/\A(.+)\s+\S*\z/u, sliced) do
          [_, head] when head != "" -> head
          _single_word -> sliced
        end

      trimmed
      |> drop_trailing_stopwords()
      |> then(&Regex.replace(~r/[,;:\-\s]+\z/u, &1, ""))
      |> String.trim()
    end
  end

  @spec drop_trailing_stopwords(String.t()) :: String.t()
  defp drop_trailing_stopwords(text) do
    words = String.split(text, " ", trim: true)

    case words do
      [] ->
        text

      [_single] ->
        text

      _multiple ->
        words
        |> Enum.reverse()
        |> drop_leading_stopwords()
        |> Enum.reverse()
        |> Enum.join(" ")
    end
  end

  @spec drop_leading_stopwords([String.t()]) :: [String.t()]
  defp drop_leading_stopwords([_only] = kept), do: kept

  defp drop_leading_stopwords([word | rest] = kept) do
    if MapSet.member?(@trailing_stopwords, String.downcase(word)),
      do: drop_leading_stopwords(rest),
      else: kept
  end

  @doc """
  Counts the user turns in a transcript message list.

  A user turn is one user message, with or without image attachments. The session and every transcript projection use this one definition so `turn_count` means the same thing everywhere.
  """
  @spec turn_count([MingaAgent.Message.t()]) :: non_neg_integer()
  def turn_count(messages) when is_list(messages) do
    Enum.count(messages, fn
      {:user, _text} -> true
      {:user, _text, _attachments} -> true
      _message -> false
    end)
  end
end
