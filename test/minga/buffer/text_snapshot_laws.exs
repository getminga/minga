defmodule Minga.Buffer.TextSnapshotLaws do
  # Lynx invokes Lake in an external process.
  use ExUnit.Case, async: false
  use Lynx.Case

  alias Minga.Buffer.TextSnapshot

  @moduletag timeout: 120_000

  laws "restoring the old text and version cannot restore the old Replace All identity" do
    law(same_text_and_version(path, text, version, offered, current),
      expects:
        TextSnapshot.identity(%TextSnapshot{
          file_path: path,
          content: text,
          version: version,
          sequence: offered
        }) ===
          TextSnapshot.identity(%TextSnapshot{
            file_path: path,
            content: text,
            version: version,
            sequence: current
          }) ===
          (offered === current),
      proof: ~LEAN"""
      change (Erlang.erlang.«=:=/2» _ _) = _
      simp [Erlang.erlang.«=:=/2», Lynx.Term.compareExact_tuple, List.compareLex]
      cases Lynx.Term.compareExact (offered.fuel current) offered current <;> decide
      """
    )
  end
end
