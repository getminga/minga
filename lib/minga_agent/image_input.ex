defmodule MingaAgent.ImageInput do
  @moduledoc """
  The one rule for which image files an agent message can carry.

  An image is admitted when its name ends in a supported extension, its first bytes match that format, and it is at most 5 MB. Some image types are recognised but not sendable (BMP, HEIC, SVG and similar); a path to one of those is still an attach attempt, and it is refused with a reason rather than pasted as text.

  `@file` mentions (`MingaAgent.FileMention`) and composer image markers both read images through this module, so the two can never disagree about what is an image.
  """

  @max_bytes 5 * 1024 * 1024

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
  def read(path) when is_binary(path) do
    with :ok <- supported(path),
         {:ok, size} <- regular_size(path),
         {:ok, bytes} <- read_bytes(path),
         {:ok, media_type} <- sniffed(bytes) do
      {:ok,
       %{
         path: path,
         bytes: bytes,
         media_type: media_type,
         byte_size: size,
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

  @spec extension(String.t()) :: String.t()
  defp extension(path), do: path |> Path.extname() |> String.downcase()

  @spec supported(String.t()) :: :ok | {:error, :unsupported}
  defp supported(path), do: if(image_path?(path), do: :ok, else: {:error, :unsupported})

  @spec regular_size(String.t()) :: {:ok, non_neg_integer()} | {:error, refusal()}
  defp regular_size(path) do
    case File.stat(path) do
      {:ok, %{type: :regular, size: size}} when size > @max_bytes -> {:error, {:too_large, size}}
      {:ok, %{type: :regular, size: size}} -> {:ok, size}
      {:ok, %{type: type}} -> {:error, {:unreadable, "not a regular file (#{type})"}}
      {:error, :enoent} -> {:error, :not_found}
      {:error, reason} -> {:error, {:unreadable, :file.format_error(reason) |> to_string()}}
    end
  end

  @spec read_bytes(String.t()) :: {:ok, binary()} | {:error, refusal()}
  defp read_bytes(path) do
    case File.read(path) do
      {:ok, bytes} when byte_size(bytes) > @max_bytes -> {:error, {:too_large, byte_size(bytes)}}
      {:ok, bytes} -> {:ok, bytes}
      {:error, :enoent} -> {:error, :not_found}
      {:error, reason} -> {:error, {:unreadable, :file.format_error(reason) |> to_string()}}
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
