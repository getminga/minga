defmodule Minga.Editing.FormatterPureTest do
  use ExUnit.Case, async: true

  alias Minga.Config.Options
  alias Minga.Editing.Formatter
  alias Minga.Extensions.LanguagePacks.Bundled
  alias Minga.Language.Registry
  alias Minga.Test.PrivateLanguageRegistry

  describe "formatter resolution" do
    setup do
      events = :"formatter_options_events_#{System.unique_integer([:positive])}"
      start_supervised!({Minga.Events, name: events})
      options = start_supervised!({Options, name: nil, events_registry: events})
      languages = PrivateLanguageRegistry.start!()
      :ok = Registry.register(Minga.Language.Elixir.definition(), :builtin, languages)
      %{options: options, languages: languages}
    end

    test "returns the default formatter and expands the file placeholder", %{
      options: options,
      languages: languages
    } do
      assert Formatter.resolve_formatter(options, :elixir, "lib/foo.ex", languages) ==
               "mix format --stdin-filename lib/foo.ex -"
    end

    test "does not resolve a language missing from the supplied registry", %{
      options: options,
      languages: languages
    } do
      assert Formatter.resolve_formatter(options, :go, nil, languages) == nil
    end

    test "ignores a registered default that is not a shell command", %{
      options: options,
      languages: languages
    } do
      language = %{Minga.Language.Go.definition() | formatter: :not_a_command}
      :ok = Registry.register(language, :runtime, languages)

      assert Formatter.resolve_formatter(options, :go, "main.go", languages) == nil
    end

    test "uses the supplied filetype override with or without a file placeholder", %{
      options: options,
      languages: languages
    } do
      Options.set_for_filetype(options, :elixir, :formatter, "custom-fmt {file}")
      Options.set_for_filetype(options, :ruby, :formatter, "rubocop --stdin")

      assert Formatter.resolve_formatter(options, :elixir, "test.ex", languages) ==
               "custom-fmt test.ex"

      assert Formatter.resolve_formatter(options, :ruby, "test.rb", languages) ==
               "rubocop --stdin"
    end
  end

  test "default formatters include the supported language families" do
    languages = PrivateLanguageRegistry.start!()

    Enum.each(Bundled.language_modules(), fn module ->
      :ok = Registry.register(module.definition(), :builtin, languages)
    end)

    defaults = Formatter.default_formatters(languages)

    assert Enum.all?([:elixir, :go, :rust, :python, :zig], &Map.has_key?(defaults, &1))
  end

  describe "apply_save_transforms/3" do
    test "trims whitespace and adds a missing final newline when both transforms are enabled" do
      assert Formatter.apply_save_transforms("func main() {   \n}  ", true, true) ==
               "func main() {\n}\n"
    end

    test "trims line content without changing LF, CRLF, or mixed separators" do
      cases = [
        {"alpha  \nbeta\t\n", "alpha\nbeta\n"},
        {"alpha  \r\nbeta\t\r\n", "alpha\r\nbeta\r\n"},
        {"αβ  \r\n  \n你好\t\r\n", "αβ\r\n\n你好\r\n"}
      ]

      for {input, expected} <- cases do
        assert Formatter.apply_save_transforms(input, true, false) == expected
      end
    end

    test "inserts the final newline using the last complete separator" do
      cases = [
        {"alpha\nbeta", "alpha\nbeta\n"},
        {"alpha\r\nbeta", "alpha\r\nbeta\r\n"},
        {"alpha\r\nbeta\ngamma", "alpha\r\nbeta\ngamma\n"},
        {"alpha\nbeta\r\ngamma", "alpha\nbeta\r\ngamma\r\n"},
        {"alpha", "alpha\n"}
      ]

      for {input, expected} <- cases do
        assert Formatter.apply_save_transforms(input, false, true) == expected
      end
    end

    test "does not change empty content or duplicate an existing final newline" do
      for content <- ["", "alpha\n", "alpha\r\n"] do
        assert Formatter.apply_save_transforms(content, false, true) == content
      end
    end

    test "each transform and their combination are idempotent" do
      cases = [
        {"alpha  \r\nbeta\t", true, false},
        {"alpha\r\nbeta", false, true},
        {"alpha  \r\nbeta\t", true, true}
      ]

      for {content, trim?, final_newline?} <- cases do
        once = Formatter.apply_save_transforms(content, trim?, final_newline?)
        assert Formatter.apply_save_transforms(once, trim?, final_newline?) == once
      end
    end

    test "disabled transforms preserve content byte for byte" do
      content = "α  \r\n\t\n你好\r\n"
      assert Formatter.apply_save_transforms(content, false, false) == content
    end
  end
end
