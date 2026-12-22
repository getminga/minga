Code.require_file("mix/protocol_generator.ex")

defmodule Minga.Mix.ProtocolGeneratorTest do
  use ExUnit.Case, async: true

  alias Minga.Mix.ProtocolGenerator
  alias Minga.Protocol.EncodingError

  @fixture_path "test/fixtures/protocol_encoder_bounds.toml"
  @encoder Minga.ProtocolFixture.Encode
  @enum_line_shapes [
    ~r/^public enum GeneratedProtocol \{$/,
    ~r/^    public enum \w+: UInt(8|16|32), Equatable, Sendable \{$/,
    ~r/^        case [`\w]+ = \d+$/,
    ~r/^ {0,4}\}$/
  ]

  setup_all do
    {:ok, schema} = @fixture_path |> File.read!() |> Toml.decode()
    compile_encoder(schema, @encoder)
    %{schema: schema}
  end

  test "consumer declarations classify each frontend exactly once" do
    for declaration <- [
          %{"consumers" => ["swift", "go", "rust"]},
          %{
            "consumers" => ["swift", "rust"],
            "skip" => %{"go" => "Terminal owns font selection"}
          },
          %{
            "skip" => %{
              "swift" => "Native layout",
              "go" => "Terminal layout",
              "rust" => "Not drawn"
            }
          }
        ] do
      assert :ok = ProtocolGenerator.validate_consumers!(consumer_schema(declaration))
    end
  end

  test "incomplete, ambiguous, or invalid consumer declarations name the opcode" do
    for declaration <- [
          %{},
          %{"consumers" => ["swift", "rust"]},
          %{"consumers" => ["swift", "go"]},
          %{"consumers" => ["swift", "go", "go", "rust"]},
          %{"consumers" => ["swift", "gtk", "rust"]},
          %{"consumers" => ["swift", "go", "rust"], "skip" => %{"go" => "Duplicate"}},
          %{"consumers" => ["swift", "rust"], "skip" => %{"go" => ""}},
          %{"consumers" => ["swift", "rust"], "skip" => %{"go" => "  "}},
          %{"consumers" => ["swift", "rust"], "skip" => %{"go" => "Two\nlines"}},
          %{"consumers" => ["swift", "rust"], "skip" => %{"go" => 42}},
          %{"consumers" => "swift"},
          %{"skip" => ["go"]}
        ] do
      assert_raise Mix.Error, ~r/fixture_command/, fn ->
        ProtocolGenerator.validate_consumers!(consumer_schema(declaration))
      end
    end
  end

  describe "Swift outputs" do
    setup do
      %{swift: swift_outputs(ProtocolGenerator.generated_files(ProtocolGenerator.load_schema!()))}
    end

    test "are the opcode constants and the enum vocabularies, never a decoder", %{swift: swift} do
      assert Map.keys(swift) == [
               "ProtocolEnums.generated.swift",
               "ProtocolOpcodes.generated.swift"
             ]

      assert Enum.sort(
               Enum.filter(ProtocolGenerator.generated_paths(), &String.ends_with?(&1, ".swift"))
             ) ==
               Enum.map(
                 Map.keys(swift),
                 &"macos/Packages/MingaProtocol/Sources/MingaProtocol/#{&1}"
               )

      enum_lines =
        swift
        |> Map.fetch!("ProtocolEnums.generated.swift")
        |> declarations()

      assert Enum.all?(enum_lines, fn line -> Enum.any?(@enum_line_shapes, &(line =~ &1)) end)
    end

    test "the opcode file holds only constants", %{swift: swift} do
      declarations =
        swift
        |> Map.fetch!("ProtocolOpcodes.generated.swift")
        |> declarations()

      assert Enum.all?(
               declarations,
               &(&1 =~ ~r/^public let (PROTOCOL_VERSION|OP_\w+|GUI_ACTION_\w+): UInt(8|16) = /)
             )

      assert "public let OP_GUI_WINDOW_CONTENT: UInt8 = 0x80" in declarations
    end

    test "each schema enum keeps its wire values", %{swift: swift} do
      enums = Map.fetch!(swift, "ProtocolEnums.generated.swift")

      assert enums =~ "public enum FrameRejectionReason: UInt8, Equatable, Sendable {"
      assert enums =~ "        case resourcePolicy = 15\n"
    end
  end

  defp declarations(content) do
    content
    |> String.split("\n")
    |> Enum.reject(&(&1 == "" or &1 =~ ~r/^\s*\/\//))
  end

  defp swift_outputs(files) do
    for {path, content} <- files, String.ends_with?(path, ".swift"), into: %{} do
      {Path.basename(path), content}
    end
  end

  test "validate_sections!/1 allows repeatable only as a boolean and true only on counted_array" do
    counted = %{
      "opcode" => "fixture_command",
      "id" => 1,
      "name" => "items",
      "layout" => "counted_array",
      "count_type" => "u16",
      "element" => "fixture_item"
    }

    inline = %{
      "opcode" => "fixture_command",
      "id" => 1,
      "name" => "header",
      "fields" => [%{"name" => "id", "type" => "u8"}]
    }

    custom = %{
      "opcode" => "fixture_command",
      "id" => 1,
      "name" => "blob",
      "layout" => "custom"
    }

    assert :ok =
             ProtocolGenerator.validate_sections!(
               section_schema(Map.put(counted, "repeatable", true))
             )

    assert :ok =
             ProtocolGenerator.validate_sections!(
               section_schema(Map.put(counted, "repeatable", false))
             )

    assert :ok =
             ProtocolGenerator.validate_sections!(
               section_schema(Map.put(inline, "repeatable", false))
             )

    for bad_section <- [Map.put(inline, "repeatable", true), Map.put(custom, "repeatable", true)] do
      assert_raise Mix.Error, ~r/counted_array/, fn ->
        ProtocolGenerator.validate_sections!(section_schema(bad_section))
      end
    end

    for bad_value <- ["yes", 1, nil] do
      assert_raise Mix.Error, ~r/boolean/, fn ->
        ProtocolGenerator.validate_sections!(
          section_schema(Map.put(counted, "repeatable", bad_value))
        )
      end
    end
  end

  defp section_schema(section) do
    %{
      "opcodes" => [
        %{"name" => "fixture_command", "value" => 1, "direction" => "beam_to_frontend"}
      ],
      "structures" => [
        %{"name" => "fixture_item", "fields" => [%{"name" => "id", "type" => "u8"}]}
      ],
      "sections" => [section]
    }
  end

  defp consumer_schema(declaration) do
    opcode =
      Map.merge(
        %{"name" => "fixture_command", "value" => 1, "direction" => "beam_to_frontend"},
        declaration
      )

    %{"opcodes" => [opcode]}
  end

  test "validates every bounded numeric primitive from the schema" do
    for {field, actual, max} <- [
          {:tiny, 256, 255},
          {:small, 65_536, 65_535},
          {:color, 16_777_216, 16_777_215},
          {:large, 4_294_967_296, 4_294_967_295},
          {:huge, 18_446_744_073_709_551_616, 18_446_744_073_709_551_615}
        ] do
      assert_error(%{valid_model() | field => actual}, [field], actual, max)
    end
  end

  test "validates string byte lengths at their schema path" do
    assert_error(
      %{valid_model() | title: String.duplicate("x", 65_536)},
      [:title],
      65_536,
      65_535
    )
  end

  test "recurses through nested structs and counted array elements" do
    assert_error(
      put_in(valid_model(), [:child, :label], String.duplicate("x", 256)),
      [:child, :label],
      256,
      255
    )

    assert_error(
      put_in(valid_model(), [:children, Access.at(0), :score], 65_536),
      [:children, 0, :score],
      65_536,
      65_535
    )
  end

  test "validates counted array prefixes" do
    assert_error(
      %{valid_model() | children: List.duplicate(valid_child(), 256)},
      [:children],
      256,
      255
    )
  end

  test "validates fields in an active conditional tail" do
    model =
      valid_model()
      |> Map.put(:tiny, 1)
      |> Map.put(:conditional_note, String.duplicate("x", 256))

    assert_error(model, [:conditional_note], 256, 255)
  end

  test "a newly added schema field is enforced by regeneration alone", %{schema: schema} do
    module = Minga.ProtocolFixture.ExtendedEncode
    future_field = %{"name" => "future_sequence", "type" => "u16"}

    extended_schema =
      update_in(schema, ["command_fields", Access.at(0), "fields"], fn fields ->
        List.insert_at(fields, -1, future_field)
      end)

    compile_encoder(extended_schema, module)
    model = Map.put(valid_model(), :future_sequence, 65_536)

    assert %EncodingError{
             command: :fixture_command,
             field: :future_sequence,
             field_path: [:future_sequence],
             actual: 65_536,
             max: 65_535
           } =
             assert_raise(EncodingError, fn -> encode_fixture_command(module, model) end)
  end

  defp encode_fixture_command(module, model), do: module.encode_fixture_command(model)

  defp assert_error(model, field_path, actual, max) do
    assert %EncodingError{
             command: :fixture_command,
             field: field,
             field_path: ^field_path,
             actual: ^actual,
             min: 0,
             max: ^max
           } =
             assert_raise(EncodingError, fn -> encode_fixture_command(@encoder, model) end)

    assert field == Enum.find(Enum.reverse(field_path), &is_atom/1)
  end

  defp valid_model do
    %{
      tiny: 0,
      small: 0,
      color: 0,
      large: 0,
      huge: 0,
      title: "title",
      child: valid_child(),
      children: [valid_child()]
    }
  end

  defp valid_child, do: %{score: 1, label: "child"}

  defp compile_encoder(schema, module) do
    schema
    |> ProtocolGenerator.render_encode_module(module)
    |> Code.compile_string()

    :ok
  end
end

defmodule Minga.Mix.ProtocolGeneratorRetiredOutputsTest do
  # `run/1` writes relative to the working directory, which is global to the VM.
  use ExUnit.Case, async: false

  alias Minga.Mix.ProtocolGenerator

  @moduletag :tmp_dir

  test "generating deletes the Swift decode outputs of earlier generators and writes every current output",
       %{
         tmp_dir: dir
       } do
    schema = Path.join(dir, "docs/protocol_schema.toml")
    File.mkdir_p!(Path.dirname(schema))
    File.cp!("docs/protocol_schema.toml", schema)

    for path <- ProtocolGenerator.retired_paths() do
      File.mkdir_p!(Path.join(dir, Path.dirname(path)))
      File.write!(Path.join(dir, path), "// stale decoder\n")
    end

    File.cd!(dir, fn -> ProtocolGenerator.run([]) end)

    for path <- ProtocolGenerator.retired_paths(), do: refute(File.exists?(Path.join(dir, path)))

    for path <- ProtocolGenerator.generated_paths(),
        do: assert(File.regular?(Path.join(dir, path)))

    File.cd!(dir, fn -> ProtocolGenerator.run(["--check"]) end)
  end
end
