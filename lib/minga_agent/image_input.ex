defmodule MingaAgent.ImageInput do
  @moduledoc """
  The one rule for which image files an agent message can carry.

  An image is admitted when its name ends in a supported extension, its first bytes match that format, and it is at most 5 MB. Some image types are recognised but not sendable (BMP, HEIC, SVG and similar); a path to one of those is still an attach attempt, and it is refused with a reason rather than pasted as text.

  `@file` mentions (`MingaAgent.FileMention`) and composer image markers both read images through this module, so the two can never disagree about what is an image.
  """

  @max_bytes 5 * 1024 * 1024
  @max_label_bytes 255
  # The native reader exits independently after three seconds.
  @read_timeout_ms 3_250

  @media_types %{
    ".png" => "image/png",
    ".jpg" => "image/jpeg",
    ".jpeg" => "image/jpeg",
    ".gif" => "image/gif",
    ".webp" => "image/webp"
  }

  @unsupported_extensions ~w(.bmp .heic .heif .svg .tif .tiff .avif .ico)

  @typedoc "Why a file could not be attached."
  @type refusal ::
          {:too_large, non_neg_integer()}
          | :unsupported
          | :not_found
          | {:unreadable, String.t()}

  @typedoc "An image read and checked for sending."
  @type image :: %{
          required(:path) => String.t(),
          required(:bytes) => binary(),
          required(:media_type) => String.t(),
          required(:byte_size) => non_neg_integer(),
          required(:sha256) => String.t()
        }

  @doc "Returns the largest image an agent message can carry, in bytes."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc "Returns true if the path names a PNG, JPEG, GIF or WebP file by its extension."
  @spec image_path?(String.t()) :: boolean()
  def image_path?(path) when is_binary(path), do: Map.has_key?(@media_types, extension(path))

  @doc "Returns true if the path names any image file by its extension, including types Minga cannot send."
  @spec image_like_path?(String.t()) :: boolean()
  def image_like_path?(path) when is_binary(path),
    do: image_path?(path) or extension(path) in @unsupported_extensions

  @doc "Returns the media type for a supported image path, or `nil`."
  @spec media_type(String.t()) :: String.t() | nil
  def media_type(path) when is_binary(path), do: Map.get(@media_types, extension(path))

  @doc "Returns the media type the first bytes of a file declare, or `:unknown`."
  @spec sniff(binary()) :: {:ok, String.t()} | :unknown
  def sniff(<<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, _::binary>>), do: {:ok, "image/png"}
  def sniff(<<0xFF, 0xD8, 0xFF, _::binary>>), do: {:ok, "image/jpeg"}
  def sniff(<<"GIF87a", _::binary>>), do: {:ok, "image/gif"}
  def sniff(<<"GIF89a", _::binary>>), do: {:ok, "image/gif"}
  def sniff(<<"RIFF", _size::binary-size(4), "WEBP", _::binary>>), do: {:ok, "image/webp"}
  def sniff(_bytes), do: :unknown

  @doc """
  Reads and checks one image file.

  The extension must be supported, the file must be a regular file of at most 5 MB, and its first bytes must match an image format. The media type comes from the bytes, so a JPEG saved as `.png` is still sent as a JPEG.
  """
  @spec read(String.t()) :: {:ok, image()} | {:error, refusal()}
  def read(path) when is_binary(path), do: read_image(path, &read_local_bytes/1)

  @doc "Captures a dropped image through a bounded, isolated native reader."
  @spec capture_snapshot(String.t()) :: {:ok, image()} | {:error, refusal()}
  def capture_snapshot(path) when is_binary(path), do: read_image(path, &read_bytes/1)

  @doc """
  Checks raw image bytes dropped from another application without touching the filesystem.

  Enforces the 5 MB limit first, then validates the magic bytes against PNG, JPEG, GIF, or WebP. The media type always comes from the bytes rather than the advisory `:media_type` option.
  """
  @spec from_bytes(binary(), keyword()) :: {:ok, image()} | {:error, refusal()}
  def from_bytes(bytes, opts \\ []) when is_binary(bytes) and is_list(opts) do
    suggested_name = Keyword.get(opts, :suggested_name, "")

    if byte_size(bytes) > @max_bytes do
      {:error, {:too_large, byte_size(bytes)}}
    else
      with {:ok, media_type} <- sniffed(bytes) do
        {:ok,
         %{
           path: resolved_name(suggested_name, media_type),
           bytes: bytes,
           media_type: media_type,
           byte_size: byte_size(bytes),
           sha256: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
         }}
      end
    end
  end

  @spec resolved_name(String.t(), String.t()) :: String.t()
  defp resolved_name(suggested_name, media_type) do
    case clean_suggested_name(suggested_name) do
      "" -> default_filename(media_type)
      cleaned -> cleaned
    end
  end

  @doc "Returns the default filename for a supported image media type, or `\"image\"` when unrecognized."
  @spec default_filename(String.t() | nil) :: String.t()
  def default_filename("image/png"), do: "image.png"
  def default_filename("image/jpeg"), do: "image.jpg"
  def default_filename("image/jpg"), do: "image.jpg"
  def default_filename("image/gif"), do: "image.gif"
  def default_filename("image/webp"), do: "image.webp"
  def default_filename(_other), do: "image"

  @doc """
  Resolves the display filename for raw dropped image bytes.

  Uses the cleaned basename of `suggested_name` when non-empty; otherwise derives `"image.<ext>"` from the sniffed magic bytes, falling back to the advisory `media_type` and finally `"image"`.
  """
  @spec raw_display_name(String.t(), String.t(), binary()) :: String.t()
  def raw_display_name(suggested_name, advisory_media_type, bytes)
      when is_binary(suggested_name) and is_binary(advisory_media_type) and is_binary(bytes) do
    case clean_suggested_name(suggested_name) do
      "" ->
        case sniff(bytes) do
          {:ok, sniffed_type} ->
            default_filename(sniffed_type)

          :unknown ->
            advisory_media_type
            |> String.trim()
            |> String.downcase()
            |> default_filename()
        end

      name ->
        name
    end
  end

  @doc """
  Formats the `*Messages*` provenance name for raw dropped image data.

  Uses `"<name> from <App>"` when `source_label` is non-empty, or `"<name> (dropped image data)"` when absent.
  """
  @spec raw_provenance_name(String.t(), String.t()) :: String.t()
  def raw_provenance_name(display_name, source_label)
      when is_binary(display_name) and is_binary(source_label) do
    case source_label
         |> strip_control_chars()
         |> truncate_utf8_bytes(@max_label_bytes)
         |> String.trim_trailing() do
      "" -> "#{display_name} (dropped image data)"
      label -> "#{display_name} from #{label}"
    end
  end

  @spec read_image(String.t(), (String.t() -> {:ok, binary()} | {:error, refusal()})) ::
          {:ok, image()} | {:error, refusal()}
  defp read_image(path, reader) do
    with :ok <- supported(path),
         {:ok, bytes} <- reader.(path),
         {:ok, media_type} <- sniffed(bytes) do
      {:ok,
       %{
         path: path,
         bytes: bytes,
         media_type: media_type,
         byte_size: byte_size(bytes),
         sha256: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
       }}
    end
  end

  @doc "Says why a file was refused, naming it as given, for a notice or a `*Messages*` line."
  @spec refusal_message(String.t(), refusal()) :: String.t()
  def refusal_message(name, {:too_large, size}),
    do: "Not attached: #{name} is #{format_size(size)}, the limit is #{format_size(@max_bytes)}"

  def refusal_message(name, :unsupported),
    do: "Not attached: #{name} isn't a PNG, JPEG, GIF or WebP image"

  def refusal_message(name, :not_found), do: "Not attached: #{name} was not found"
  def refusal_message(name, {:unreadable, reason}), do: "Not attached: #{name} (#{reason})"

  @doc "Names an image format for people, such as `PNG`."
  @spec format_name(String.t()) :: String.t()
  def format_name("image/png"), do: "PNG"
  def format_name("image/jpeg"), do: "JPEG"
  def format_name("image/gif"), do: "GIF"
  def format_name("image/webp"), do: "WebP"
  def format_name(other), do: other

  @doc "Formats a byte count the way the composer's messages do: `412 KB` or `7.2 MB`."
  @spec format_size(non_neg_integer()) :: String.t()
  # Megabytes round up, so a file just over the limit never reads as the limit itself.
  def format_size(bytes) when bytes >= 1024 * 1024 do
    megabytes = Float.ceil(bytes / (1024 * 1024), 1)

    if megabytes == Float.round(megabytes),
      do: "#{trunc(megabytes)} MB",
      else: "#{:erlang.float_to_binary(megabytes, decimals: 1)} MB"
  end

  def format_size(bytes) when bytes >= 1024, do: "#{div(bytes, 1024)} KB"
  def format_size(bytes), do: "#{bytes} bytes"

  @doc """
  Reads pasted text as a list of image file paths, or answers `:not_paths`.

  This is what a terminal pastes when files are dropped on it. Each path is absolute (`/…`), in the home folder (`~/…`) or a `file://` URL, and may be quoted or use backslash escapes. Paths are separated by spaces or newlines. Every path must name an image by its extension, including types Minga cannot send; one other path makes the whole paste ordinary text.
  """
  @spec parse_paths(String.t()) :: {:ok, [String.t(), ...]} | :not_paths
  def parse_paths(text) when is_binary(text) do
    case tokens(String.trim(text), [], []) do
      {:ok, [_ | _] = paths} ->
        paths = Enum.map(paths, &normalize_path/1)

        if Enum.all?(paths, &(absolute?(&1) and image_like_path?(&1))),
          do: {:ok, paths},
          else: :not_paths

      _other ->
        :not_paths
    end
  end

  @spec clean_suggested_name(String.t()) :: String.t()
  defp clean_suggested_name(name) do
    segment =
      name
      |> strip_control_chars()
      |> String.replace("\\", "/")
      |> Path.basename()
      |> String.trim()
      |> truncate_utf8_bytes(@max_label_bytes)
      |> String.trim_trailing()

    if segment in ["", ".", "..", "/"], do: "", else: segment
  end

  @spec strip_control_chars(String.t()) :: String.t()
  defp strip_control_chars(text) do
    text
    |> String.replace(~r/[\x00-\x1F\x7F]/u, "")
    |> String.trim()
  end

  @spec truncate_utf8_bytes(String.t(), non_neg_integer()) :: String.t()
  defp truncate_utf8_bytes(text, max_bytes) when byte_size(text) <= max_bytes, do: text

  defp truncate_utf8_bytes(text, max_bytes) do
    text
    |> String.graphemes()
    |> Enum.reduce_while({[], 0}, fn grapheme, {acc, bytes} ->
      next_bytes = bytes + byte_size(grapheme)

      if next_bytes <= max_bytes,
        do: {:cont, {[grapheme | acc], next_bytes}},
        else: {:halt, {acc, bytes}}
    end)
    |> elem(0)
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  @spec extension(String.t()) :: String.t()
  defp extension(path), do: path |> Path.extname() |> String.downcase()

  @spec supported(String.t()) :: :ok | {:error, :unsupported}
  defp supported(path), do: if(image_path?(path), do: :ok, else: {:error, :unsupported})

  @spec read_local_bytes(String.t()) :: {:ok, binary()} | {:error, refusal()}
  defp read_local_bytes(path) do
    with {:ok, %{type: :regular, size: size}} when size <= @max_bytes <- File.stat(path),
         {:ok, bytes} when byte_size(bytes) <= @max_bytes <- File.read(path) do
      {:ok, bytes}
    else
      {:ok, %{type: :regular, size: size}} -> {:error, {:too_large, size}}
      {:ok, %{type: type}} -> {:error, {:unreadable, "not a regular file (#{type})"}}
      {:ok, bytes} -> {:error, {:too_large, byte_size(bytes)}}
      {:error, :enoent} -> {:error, :not_found}
      {:error, reason} -> {:error, {:unreadable, reason |> :file.format_error() |> to_string()}}
    end
  end

  @spec read_bytes(String.t()) :: {:ok, binary()} | {:error, refusal()}
  defp read_bytes(path) do
    with {:ok, port} <- open_reader() do
      try do
        with :ok <- request_bytes(port, path), do: receive_bytes(port)
      after
        close_reader(port)
      end
    end
  end

  @spec open_reader() :: {:ok, port()} | {:error, refusal()}
  defp open_reader do
    reader = Path.join(:code.priv_dir(:minga), "minga-read-file")
    {:ok, Port.open({:spawn_executable, reader}, [:binary, :exit_status, packet: 4])}
  rescue
    ErlangError -> {:error, {:unreadable, "the file reader is unavailable"}}
  end

  @spec request_bytes(port(), String.t()) :: :ok | {:error, refusal()}
  defp request_bytes(port, path) do
    if Port.command(port, [<<@max_bytes::32>>, path], [:nosuspend]),
      do: :ok,
      else: {:error, {:unreadable, "the file reader is busy"}}
  rescue
    ArgumentError -> {:error, {:unreadable, "the file reader closed"}}
  end

  @spec close_reader(port()) :: :ok
  defp close_reader(port) do
    try do
      Port.close(port)
    rescue
      ArgumentError -> :ok
    end

    drain_reader(port)
  end

  @spec drain_reader(port()) :: :ok
  defp drain_reader(port) do
    receive do
      {^port, _message} -> drain_reader(port)
    after
      0 -> :ok
    end
  end

  @spec receive_bytes(port()) :: {:ok, binary()} | {:error, refusal()}
  defp receive_bytes(port) do
    receive do
      {^port, {:data, <<?R, bytes::binary>>}} ->
        {:ok, bytes}

      {^port, {:data, <<?L, size::64>>}} ->
        {:error, {:too_large, size}}

      {^port, {:data, <<?T, type::binary>>}} ->
        {:error, {:unreadable, "not a regular file (#{type})"}}

      {^port, {:data, <<?N>>}} ->
        {:error, :not_found}

      {^port, {:data, <<?C>>}} ->
        {:error, {:unreadable, "the file changed while it was being read"}}

      {^port, {:data, <<?E, error::binary>>}} ->
        {:error, {:unreadable, error}}

      {^port, {:exit_status, _status}} ->
        {:error, {:unreadable, "the file reader closed"}}
    after
      @read_timeout_ms -> {:error, {:unreadable, "the file read timed out"}}
    end
  end

  @spec sniffed(binary()) :: {:ok, String.t()} | {:error, :unsupported}
  defp sniffed(bytes) do
    case sniff(bytes) do
      {:ok, media_type} -> {:ok, media_type}
      :unknown -> {:error, :unsupported}
    end
  end

  @spec absolute?(String.t()) :: boolean()
  defp absolute?("/" <> _), do: true
  defp absolute?(_path), do: false

  @spec normalize_path(String.t()) :: String.t()
  defp normalize_path("file://" <> rest) do
    rest |> String.replace_prefix("localhost", "") |> URI.decode()
  end

  defp normalize_path("~/" <> rest), do: Path.join(System.user_home!(), rest)
  defp normalize_path(path), do: path

  # Splits on unquoted, unescaped whitespace. Quotes and backslashes are removed.
  @spec tokens(String.t(), [String.t()], iodata()) :: {:ok, [String.t()]} | :error
  defp tokens("", paths, []), do: {:ok, Enum.reverse(paths)}
  defp tokens("", paths, current), do: {:ok, Enum.reverse([IO.iodata_to_binary(current) | paths])}

  defp tokens(<<quote, rest::binary>>, paths, current) when quote in [?", ?'] do
    case :binary.split(rest, <<quote>>) do
      [quoted, after_quote] -> tokens(after_quote, paths, [current, quoted])
      [_unterminated] -> :error
    end
  end

  defp tokens(<<?\\, char::utf8, rest::binary>>, paths, current),
    do: tokens(rest, paths, [current, <<char::utf8>>])

  defp tokens(<<char, rest::binary>>, paths, current) when char in [?\s, ?\t, ?\n, ?\r] do
    case IO.iodata_length(current) do
      0 -> tokens(rest, paths, [])
      _ -> tokens(rest, [IO.iodata_to_binary(current) | paths], [])
    end
  end

  defp tokens(<<char::utf8, rest::binary>>, paths, current),
    do: tokens(rest, paths, [current, <<char::utf8>>])

  defp tokens(_invalid, _paths, _current), do: :error
end
