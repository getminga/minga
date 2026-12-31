# Required by test_helper before ExUnit runs any tests. Source selection uses a standalone Mix build, and compiling a
# revised SDK declaration needs its own VM so it cannot replace the running editor's module.
alias Minga.Help.Reference
alias Minga.Help.Reference.Builder

{:ok, _reference} = Reference.load()
version = to_string(Application.spec(:minga, :vsn))
[_, sdk] = sources = Minga.MixProject.help_sources(Application.app_dir(:minga, "ebin"), version)
package = Builder.build!(sources, version)

dir =
  Path.join(
    Path.expand(System.tmp_dir!()),
    "minga-sdk-help-#{System.pid()}-#{System.unique_integer([:positive])}"
  )

File.mkdir!(dir)
ExUnit.after_suite(fn _result -> File.rm_rf!(dir) end)
ebin = Path.join(dir, "ebin")
File.mkdir!(ebin)

published_beam = "Elixir.Minga.Extension.Badge.beam"

for beam <- sdk.modules, Path.basename(beam) != published_beam do
  File.ln_s!(beam, Path.join(ebin, Path.basename(beam)))
end

addition = """
  @doc "Refreshes badges after a theme change."
  @spec refresh_badges() :: :ok
  def refresh_badges, do: :ok
"""

published_source = Path.join(dir, "badge.ex")

revised_source =
  sdk.root
  |> Path.join("lib/minga/extension/badge.ex")
  |> File.read!()
  |> String.replace_suffix("\nend\n", "\n\n" <> addition <> "end\n")

File.write!(published_source, revised_source)

elixirc = Path.expand("../../bin/elixirc", to_string(:code.lib_dir(:elixir)))
new_module = Path.join(__DIR__, "help_defaults.ex")

case System.cmd(elixirc, ["--erl", "+S 2:2", "-o", ebin, published_source, new_module],
       stderr_to_stdout: true
     ) do
  {_, 0} -> :ok
  {output, _status} -> Mix.raise("Could not compile SDK Help test sources:\n#{output}")
end

defmodule Minga.Test.HelpArtifacts do
  @moduledoc false

  @sources sources
  @package package
  @revised_sdk_ebin ebin

  @spec sources() :: [Minga.Help.Reference.Builder.source()]
  def sources, do: @sources

  @spec package() :: {binary(), binary()}
  def package, do: @package

  @spec revised_sdk_ebin() :: Path.t()
  def revised_sdk_ebin, do: @revised_sdk_ebin
end
