defmodule MingaAgent.ToolApproval.Offer do
  @moduledoc """
  What one approval card offers: the decisions it shows with their keys and words, what the call needs, and the trust rule a decision grants.

  The Session builds the offer when it asks, and the card shows it as sent, so no frontend derives an action, a key, the access or the rule text. The offer is also the binding for a grant: `:approve_rule_session` and `:approve_rule_project` grant exactly the `rules` stored here, and a decision the card did not offer is refused.

  Most cards offer the standard four: allow once (`y`), always for this session (`a`), this turn (`t`), and deny (`n`); for a shell command the session and turn trust cover that exact command. A shell command that needs more than the sandbox's defaults and that the parser understands gets `shell/1`'s rule card, following Claude Code's and Codex's escalation prompts: allow once (`y`), trust that kind of command for the session (**Trust like this**, `l`, whose label shows the exact rule), always for this project (`a`, only when the project's rules can be saved), or deny (`n`). `a` keeps meaning "always": on a rule card the rule is always trusted in this project.
  """

  alias MingaAgent.ShellRules
  alias MingaAgent.ShellRules.Rule
  alias MingaAgent.Tools.SandboxPolicy.Access

  @typedoc "An approval decision."
  @type decision ::
          :approve
          | :approve_session
          | :approve_turn
          | :approve_rule_session
          | :approve_rule_project
          | :reject

  @typedoc "One control on the card: the key that answers it, the decision it sends and its words."
  @type action :: %{key: String.t(), decision: decision(), label: String.t()}

  @typedoc """
  Why a command runs without the sandbox: it asked to, it is in `:agent_sandbox_excluded_commands`, or the sandbox cannot confine commands here (or has not been checked yet).
  """
  @type unconfined_cause :: :requested | :excluded | :unavailable | nil

  @type t :: %__MODULE__{
          actions: [action(), ...],
          access_lines: [String.t()],
          rule_text: String.t(),
          rules: [Rule.t()],
          project_root: String.t() | nil
        }

  @standard_actions [
    %{key: "y", decision: :approve, label: "Allow once"},
    %{key: "a", decision: :approve_session, label: "Always for this session"},
    %{key: "t", decision: :approve_turn, label: "This turn"},
    %{key: "n", decision: :reject, label: "Deny"}
  ]

  @single_request_actions [
    %{key: "y", decision: :approve, label: "Allow once"},
    %{key: "n", decision: :reject, label: "Deny"}
  ]

  # The default is the standard card, so an approval built without an offer still offers the standard decisions.
  @derive JSON.Encoder
  defstruct actions: @standard_actions,
            access_lines: [],
            rule_text: "",
            rules: [],
            project_root: nil

  @decisions [
    :approve,
    :approve_session,
    :approve_turn,
    :approve_rule_session,
    :approve_rule_project,
    :reject
  ]

  @doc "Every decision an approval can be answered with."
  @spec decisions() :: [decision(), ...]
  def decisions, do: @decisions

  @doc "The standard card: allow once, trust the tool for the session or the turn, or deny."
  @spec standard([String.t()]) :: t()
  def standard(access_lines \\ []) when is_list(access_lines) do
    %__MODULE__{actions: @standard_actions, access_lines: access_lines}
  end

  @doc "A single-request card: allow this exact request once or deny it, with no reusable trust grant."
  @spec single_request([String.t()]) :: t()
  def single_request(access_lines \\ []) when is_list(access_lines) do
    %__MODULE__{actions: @single_request_actions, access_lines: access_lines}
  end

  @doc """
  The card for a shell command that needs more than the sandbox's defaults.

  Options:

    * `:access` is the normalized access the command will run with.
    * `:reason` is the model's one-line reason, or empty.
    * `:unconfined` says why it runs without the sandbox, or nil.
    * `:rules` is `{:ok, rules}` with the rules not already trusted that would cover this command. `:unclassifiable` (the command only gets exact-command trust) and `:not_applicable` (rules do not apply: approval `:all`, or a per-tool permission for shell) keep the standard decisions.
    * `:project_root` is where **Always for this project** saves the rule, or nil when the project's rules cannot be saved.
    * `:rerun` is the kind of access the sandbox denied this command on its last run, or nil.
    * `:home` shortens paths for display.
  """
  @spec shell(keyword()) :: t()
  def shell(opts) when is_list(opts) do
    access = Keyword.fetch!(opts, :access)
    home = Keyword.get(opts, :home)

    lines =
      rerun_lines(Keyword.get(opts, :rerun)) ++
        access_lines(access, Keyword.get(opts, :unconfined), home) ++
        reason_lines(Keyword.get(opts, :reason, ""))

    # A command the parser cannot split, or one no rule can be offered for, keeps the standard card: its session
    # and turn trust are for that exact command, never a rule.
    case Keyword.fetch!(opts, :rules) do
      {:ok, [_ | _] = rules} -> rule_offer(rules, lines, Keyword.get(opts, :project_root), home)
      _unclassifiable_or_not_applicable -> standard(lines)
    end
  end

  @doc "True when the card offered `decision`."
  @spec offered?(t(), decision()) :: boolean()
  def offered?(%__MODULE__{actions: actions}, decision),
    do: Enum.any?(actions, &(&1.decision == decision))

  @doc "The decision the card's `key` answers with, or nil."
  @spec decision_for_key(t(), String.t()) :: decision() | nil
  def decision_for_key(%__MODULE__{actions: actions}, key) when is_binary(key) do
    case Enum.find(actions, &(&1.key == key)) do
      %{decision: decision} -> decision
      nil -> nil
    end
  end

  @spec rule_offer([Rule.t(), ...], [String.t()], String.t() | nil, String.t() | nil) :: t()
  defp rule_offer(rules, lines, project_root, home) do
    text = ShellRules.describe(rules, home)

    deny = action("n", :reject, "Deny")

    closing =
      if project_root,
        do: [action("a", :approve_rule_project, "Always for this project"), deny],
        else: [deny]

    %__MODULE__{
      actions: [
        action("y", :approve, "Allow once"),
        action("l", :approve_rule_session, "Trust #{text} for this session") | closing
      ],
      access_lines: lines,
      rule_text: text,
      rules: rules,
      project_root: project_root
    }
  end

  @spec access_lines(Access.t(), unconfined_cause(), String.t() | nil) :: [String.t()]
  defp access_lines(_access, :excluded, _home),
    do: ["Runs without the sandbox, because it matches agent_sandbox_excluded_commands"]

  defp access_lines(_access, :unavailable, _home),
    do: ["Runs without the sandbox, because the sandbox cannot confine commands here"]

  defp access_lines(access, _cause, home), do: Access.needs(access, home)

  @spec reason_lines(String.t()) :: [String.t()]
  defp reason_lines(""), do: []
  defp reason_lines(reason), do: ["Why: " <> reason]

  @spec rerun_lines(atom() | nil) :: [String.t()]
  defp rerun_lines(nil), do: []

  defp rerun_lines(:network),
    do: ["The sandbox blocked this command's network access. Approving reruns it with:"]

  defp rerun_lines(_filesystem),
    do: ["The sandbox blocked this command's last run. Approving reruns it with:"]

  @spec action(String.t(), decision(), String.t()) :: action()
  defp action(key, decision, label), do: %{key: key, decision: decision, label: label}
end
