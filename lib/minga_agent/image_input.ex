defmodule MingaAgent.ImageInput do
  @moduledoc """
  The one rule for which image files an agent message can carry.

  An image is admitted when its name ends in a supported extension, its first bytes match that format, and its raw size is at most 25 MB. Images already within 1568 px on the long edge and at most 3.5 MB are kept byte-for-byte unchanged. Larger or higher-resolution images are downscaled locally to fit within 1568 px and 3.5 MB (keeping PNG for crisp text when it fits, or stepping down to lossless WebP or high-quality JPEG when needed). Some image types are recognised but not sendable (BMP, HEIC, SVG and similar); a path to one of those is still an attach attempt, and it is refused with a reason rather than pasted as text.

  `@file` mentions (`MingaAgent.FileMention`) and composer image markers both read images through this module, so the two can never disagree about what is an image.
  """

  @max_raw_bytes 25 * 1024 * 1024
  @max_bytes 7 * 512 * 1024
  @max_stored_bytes 5 * 1024 * 1024
  @max_long_edge 1568
  @max_label_bytes 255
  # The native reader exits independently after three seconds.
  @read_timeout_ms 3_250
  # The native image preparer exits independently after fifteen seconds.
  @prepare_timeout_ms 15_500

  @media_types %{
    ".png" => "image/png",
    ".jpg" => "image/jpeg",
    ".jpeg" => "image/jpeg",
    ".gif" => "image/gif",
    ".webp" => "image/webp"
  }

  @unsupported_extensions ~w(.bmp .heic .heif .svg .tif .tiff .avif .ico)

  @typedoc "Width and height in pixels."
  @type dimensions :: {pos_integer(), pos_integer()}

  @typedoc "Why a file could not be attached."
  @type refusal ::
          {:too_large, non_neg_integer()}
          | {:too_large, non_neg_integer(), pos_integer()}
          | :unsupported
          | :not_found
          | {:unreadable, String.t()}

  @typedoc "An image read, prepared, and checked for sending."
  @type image :: %{
          required(:path) => String.t(),
          required(:bytes) => binary(),
          required(:media_type) => String.t(),
          required(:byte_size) => non_neg_integer(),
          required(:sha256) => String.t(),
          optional(:original_byte_size) => non_neg_integer(),
          optional(:original_dimensions) => dimensions(),
          optional(:prepared_dimensions) => dimensions(),
          optional(:resized?) => boolean()
        }

  @typedoc "Raw image bytes and metadata received from a frontend drop or clipboard read."
  @type raw_payload :: %{
          required(:media_type) => String.t(),
          required(:suggested_name) => String.t(),
          required(:source_label) => String.t(),
          required(:data) => binary()
        }

  @typedoc "Prepared image drop or clipboard result delivered to the Editor without oversized raw bytes."
  @type prepared_payload :: %{
          required(:display_name) => String.t(),
          required(:suggested_name) => String.t(),
          required(:media_type) => String.t(),
          required(:source_label) => String.t(),
          required(:result) => {:ok, image()} | {:error, refusal()}
        }

  @typedoc "Metadata delivered immediately on raw image drop while preparation runs off-Editor."
  @type pending_payload :: %{
          required(:ref) => reference(),
          required(:display_name) => String.t(),
          required(:suggested_name) => String.t(),
          required(:media_type) => String.t(),
          required(:source_label) => String.t(),
          required(:pending) => true
        }

  @typedoc "Either a pending drop metadata payload, a prepared result, or a raw image payload."
  @type drop_or_paste_payload :: raw_payload() | pending_payload() | prepared_payload()

  @doc "Returns the largest prepared image an agent message can carry, in bytes (3.5 MB)."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc "Returns the largest previously stored remote image that can be read back (5 MB)."
  @spec max_stored_bytes() :: pos_integer()
  def max_stored_bytes, do: @max_stored_bytes

  @doc "Returns the largest raw input image accepted before downscaling, in bytes (25 MB)."
  @spec max_raw_bytes() :: pos_integer()
  def max_raw_bytes, do: @max_raw_bytes

  @doc "Returns the largest pixel dimension on the long edge before downscaling (1568 px)."
  @spec max_long_edge() :: pos_integer()
  def max_long_edge, do: @max_long_edge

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
  Reads and prepares one image file.

  The extension must be supported, the file must be a regular file of at most 25 MB, and its first bytes must match an image format. Images within 1568 px on the long edge and 3.5 MB stay byte-for-byte unchanged; larger images are downscaled locally to fit within 1568 px and 3.5 MB. The media type comes from the bytes, so a JPEG saved as `.png` is still sent as a JPEG.
  """
  @spec read(String.t()) :: {:ok, image()} | {:error, refusal()}
  def read(path) when is_binary(path), do: read_image(path, &read_local_bytes/1)

  @doc "Captures and prepares a dropped image through a bounded, isolated native reader."
  @spec capture_snapshot(String.t()) :: {:ok, image()} | {:error, refusal()}
  def capture_snapshot(path) when is_binary(path), do: read_image(path, &read_bytes/1)

  @doc """
  Checks and prepares raw image bytes dropped from another application without touching the filesystem.

  Enforces the 25 MB raw input limit first, validates the magic bytes against PNG, JPEG, GIF, or WebP, and downscales locally if the image exceeds 1568 px on the long edge or 3.5 MB. The media type always comes from the prepared bytes rather than the advisory `:media_type` option.
  """
  @spec from_bytes(binary(), keyword()) :: {:ok, image()} | {:error, refusal()}
  def from_bytes(bytes, opts \\ []) when is_binary(bytes) and is_list(opts) do
    suggested_name = Keyword.get(opts, :suggested_name, "")
    max_raw = Keyword.get(opts, :max_raw_bytes, @max_raw_bytes)

    if byte_size(bytes) > max_raw do
      {:error, {:too_large, byte_size(bytes), max_raw}}
    else
      with {:ok, media_type} <- sniffed(bytes) do
        prepare_image(resolved_name(suggested_name, media_type), bytes, media_type, opts)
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
  Extracts lightweight metadata from a raw image payload without retaining image bytes.

  Delivered immediately to the Editor so drop targets and buffer marks can be reserved
  while `prepare_raw/1` runs asynchronously.
  """
  @spec pending_metadata(reference(), raw_payload()) :: pending_payload()
  def pending_metadata(ref, %{
        media_type: media_type,
        suggested_name: suggested_name,
        source_label: source_label,
        data: data
      })
      when is_reference(ref) and is_binary(media_type) and is_binary(suggested_name) and
             is_binary(source_label) and is_binary(data) do
    %{
      ref: ref,
      display_name: raw_display_name(suggested_name, media_type, data),
      suggested_name: suggested_name,
      media_type: media_type,
      source_label: source_label,
      pending: true
    }
  end

  @doc """
  Prepares a raw dropped or pasted image payload off the Editor process.

  Always returns a bounded `prepared_payload` holding either the downscaled image (<= 3.5 MB)
  or a refusal tuple with zero retained image bytes.
  """
  @spec prepare_raw(raw_payload()) :: prepared_payload()
  def prepare_raw(%{
        media_type: media_type,
        suggested_name: suggested_name,
        source_label: source_label,
        data: data
      })
      when is_binary(media_type) and is_binary(suggested_name) and is_binary(source_label) and
             is_binary(data) do
    display_name = raw_display_name(suggested_name, media_type, data)

    result =
      try do
        from_bytes(data, suggested_name: suggested_name, media_type: media_type)
      rescue
        _error -> {:error, {:unreadable, "image preparation failed"}}
      end

    %{
      display_name: display_name,
      suggested_name: suggested_name,
      media_type: media_type,
      source_label: source_label,
      result: result
    }
  end

  @doc "Returns the display name for a prepared or raw image payload."
  @spec raw_display_name(drop_or_paste_payload()) :: String.t()
  def raw_display_name(%{display_name: display_name}) when is_binary(display_name),
    do: display_name

  def raw_display_name(%{suggested_name: suggested_name, media_type: media_type, data: data}),
    do: raw_display_name(suggested_name, media_type, data)

  @doc """
  Formats the `*Messages*` provenance name for raw dropped or pasted image data.

  Uses `"<name> (clipboard image)"` when `source_label` is `"clipboard"`, `"<name> from <App>"` when another label is present, or `"<name> (dropped image data)"` when absent.
  """
  @spec raw_provenance_name(String.t(), String.t()) :: String.t()
  def raw_provenance_name(display_name, source_label)
      when is_binary(display_name) and is_binary(source_label) do
    case source_label
         |> strip_control_chars()
         |> truncate_utf8_bytes(@max_label_bytes)
         |> String.trim_trailing() do
      "" -> "#{display_name} (dropped image data)"
      "clipboard" -> "#{display_name} (clipboard image)"
      label -> "#{display_name} from #{label}"
    end
  end

  @spec read_image(String.t(), (String.t() -> {:ok, binary()} | {:error, refusal()})) ::
          {:ok, image()} | {:error, refusal()}
  defp read_image(path, reader) do
    with :ok <- supported(path),
         {:ok, bytes} <- reader.(path),
         {:ok, media_type} <- sniffed(bytes) do
      prepare_image(path, bytes, media_type, [])
    end
  end

  @doc "Says why a file was refused, naming it as given, for a notice or a `*Messages*` line."
  @spec refusal_message(String.t(), refusal()) :: String.t()
  def refusal_message(name, {:too_large, size}),
    do: refusal_message(name, {:too_large, size, @max_raw_bytes})

  def refusal_message(name, {:too_large, size, @max_bytes}),
    do:
      "Not attached: #{name} is #{format_size(size)} after downscaling, the limit is #{format_size(@max_bytes)}"

  def refusal_message(name, {:too_large, size, limit}),
    do: "Not attached: #{name} is #{format_size(size)}, the limit is #{format_size(limit)}"

  def refusal_message(name, :unsupported),
    do: "Not attached: #{name} isn't a PNG, JPEG, GIF or WebP image"

  def refusal_message(name, :not_found), do: "Not attached: #{name} was not found"
  def refusal_message(name, {:unreadable, reason}), do: "Not attached: #{name} (#{reason})"

  @doc "Formats prepared format, byte size, and optional resize provenance for `*Messages*`."
  @spec attachment_details(%{
          required(:media_type) => String.t(),
          required(:byte_size) => non_neg_integer(),
          optional(:original_byte_size) => non_neg_integer(),
          optional(:original_dimensions) => dimensions(),
          optional(:prepared_dimensions) => dimensions(),
          optional(:resized?) => boolean(),
          optional(atom()) => term()
        }) :: String.t()
  def attachment_details(%{media_type: media_type, byte_size: byte_size} = image) do
    base = "#{format_name(media_type)} · #{format_size(byte_size)}"

    if Map.get(image, :resized?, false) do
      case {Map.get(image, :original_dimensions), Map.get(image, :original_byte_size)} do
        {{ow, oh}, ob} when is_integer(ob) ->
          "#{base} (resized from #{ow}×#{oh}, #{format_size(ob)})"

        {{ow, oh}, nil} ->
          "#{base} (resized from #{ow}×#{oh})"

        {nil, ob} when is_integer(ob) ->
          "#{base} (resized from #{format_size(ob)})"

        {nil, nil} ->
          "#{base} (resized)"
      end
    else
      base
    end
  end

  @doc "Inspects PNG, JPEG, GIF, or WebP header dimensions without decoding pixels."
  @spec dimensions(binary()) :: {:ok, dimensions()} | :unknown
  def dimensions(
        <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, _ihdr_len::32, "IHDR", w::big-32, h::big-32,
          _::binary>>
      )
      when w > 0 and h > 0,
      do: {:ok, {w, h}}

  def dimensions(<<"GIF87a", w::little-16, h::little-16, _::binary>>) when w > 0 and h > 0,
    do: {:ok, {w, h}}

  def dimensions(<<"GIF89a", w::little-16, h::little-16, _::binary>>) when w > 0 and h > 0,
    do: {:ok, {w, h}}

  def dimensions(
        <<"RIFF", _size::32, "WEBP", "VP8X", _chunk::little-32, _flags::32, w_m1::little-24,
          h_m1::little-24, _::binary>>
      ),
      do: {:ok, {w_m1 + 1, h_m1 + 1}}

  def dimensions(
        <<"RIFF", _size::32, "WEBP", "VP8L", _chunk::little-32, 0x2F, bits::little-32, _::binary>>
      ) do
    w = Bitwise.band(bits, 0x3FFF) + 1
    h = Bitwise.band(Bitwise.bsr(bits, 14), 0x3FFF) + 1
    {:ok, {w, h}}
  end

  def dimensions(
        <<"RIFF", _size::32, "WEBP", "VP8 ", _chunk::little-32, _frame::binary-size(3), 0x9D,
          0x01, 0x2A, w_raw::little-16, h_raw::little-16, _::binary>>
      ) do
    w = Bitwise.band(w_raw, 0x3FFF)
    h = Bitwise.band(h_raw, 0x3FFF)
    if w > 0 and h > 0, do: {:ok, {w, h}}, else: :unknown
  end

  def dimensions(<<0xFF, 0xD8, rest::binary>>), do: jpeg_dimensions(rest)
  def dimensions(_bytes), do: :unknown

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
    with {:ok, %{type: :regular, size: size}} when size <= @max_raw_bytes <- File.stat(path),
         {:ok, bytes} when byte_size(bytes) <= @max_raw_bytes <- File.read(path) do
      {:ok, bytes}
    else
      {:ok, %{type: :regular, size: size}} -> {:error, {:too_large, size, @max_raw_bytes}}
      {:ok, %{type: type}} -> {:error, {:unreadable, "not a regular file (#{type})"}}
      {:ok, bytes} -> {:error, {:too_large, byte_size(bytes), @max_raw_bytes}}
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
    if Port.command(port, [<<@max_raw_bytes::32>>, path], [:nosuspend]),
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
        {:error, {:too_large, size, @max_raw_bytes}}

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

  @spec prepare_image(String.t(), binary(), String.t(), keyword()) ::
          {:ok, image()} | {:error, refusal()}
  defp prepare_image(path, bytes, media_type, opts) do
    raw_size = byte_size(bytes)
    max_raw = Keyword.get(opts, :max_raw_bytes, @max_raw_bytes)
    max_output = Keyword.get(opts, :max_bytes, @max_bytes)
    max_long_edge = Keyword.get(opts, :max_long_edge, @max_long_edge)

    case {raw_size <= max_output, dimensions(bytes)} do
      {true, {:ok, {w, h}}} when w <= max_long_edge and h <= max_long_edge ->
        {:ok, unchanged_image(path, bytes, media_type, {w, h})}

      {true, :unknown} ->
        {:ok, unchanged_image(path, bytes, media_type, nil)}

      _needs_prepare ->
        run_prepare_helper(path, bytes, max_raw, max_output, max_long_edge)
    end
  end

  @spec unchanged_image(String.t(), binary(), String.t(), dimensions() | nil) :: image()
  defp unchanged_image(path, bytes, media_type, dims) do
    size = byte_size(bytes)

    base = %{
      path: path,
      bytes: bytes,
      media_type: media_type,
      byte_size: size,
      sha256: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower),
      original_byte_size: size,
      resized?: false
    }

    case dims do
      {w, h} ->
        Map.merge(base, %{original_dimensions: {w, h}, prepared_dimensions: {w, h}})

      nil ->
        base
    end
  end

  @spec run_prepare_helper(
          String.t(),
          binary(),
          pos_integer(),
          pos_integer(),
          pos_integer()
        ) :: {:ok, image()} | {:error, refusal()}
  defp run_prepare_helper(path, bytes, max_raw, max_output, max_long_edge) do
    with {:ok, port} <- open_preparer() do
      try do
        with :ok <- request_prepare(port, bytes, max_raw, max_output, max_long_edge),
             do: receive_prepared(port, path, bytes)
      after
        close_reader(port)
      end
    end
  end

  @spec open_preparer() :: {:ok, port()} | {:error, refusal()}
  defp open_preparer do
    preparer = Path.join(:code.priv_dir(:minga), "minga-prepare-image")
    {:ok, Port.open({:spawn_executable, preparer}, [:binary, :exit_status, packet: 4])}
  rescue
    ErlangError -> {:error, {:unreadable, "the image preparer is unavailable"}}
  end

  @spec request_prepare(port(), binary(), pos_integer(), pos_integer(), pos_integer()) ::
          :ok | {:error, refusal()}
  defp request_prepare(port, bytes, max_raw, max_output, max_long_edge) do
    payload = [<<max_raw::32, max_output::32, max_long_edge::32>>, bytes]

    if Port.command(port, payload, [:nosuspend]),
      do: :ok,
      else: {:error, {:unreadable, "the image preparer is busy"}}
  rescue
    ArgumentError -> {:error, {:unreadable, "the image preparer closed"}}
  end

  @spec receive_prepared(port(), String.t(), binary()) :: {:ok, image()} | {:error, refusal()}
  defp receive_prepared(port, path, raw_bytes) do
    receive do
      {^port, {:data, <<?U, w::32, h::32, mt_len::16, mt::binary-size(mt_len)>>}} ->
        {:ok, unchanged_image(path, raw_bytes, mt, {w, h})}

      {^port,
       {:data,
        <<?P, ow::32, oh::32, pw::32, ph::32, mt_len::16, mt::binary-size(mt_len),
          prep_bytes::binary>>}} ->
        {:ok,
         %{
           path: path,
           bytes: prep_bytes,
           media_type: mt,
           byte_size: byte_size(prep_bytes),
           sha256: :crypto.hash(:sha256, prep_bytes) |> Base.encode16(case: :lower),
           original_byte_size: byte_size(raw_bytes),
           original_dimensions: {ow, oh},
           prepared_dimensions: {pw, ph},
           resized?: true
         }}

      {^port, {:data, <<?L, actual::64, limit::64, _stage::8>>}} ->
        {:error, {:too_large, actual, limit}}

      {^port, {:data, <<?B, reason::binary>>}} ->
        {:error, {:unreadable, reason}}

      {^port, {:data, <<?S>>}} ->
        {:error, :unsupported}

      {^port, {:data, <<?E, reason::binary>>}} ->
        {:error, {:unreadable, reason}}

      {^port, {:exit_status, _status}} ->
        {:error, {:unreadable, "the image preparer closed"}}
    after
      @prepare_timeout_ms -> {:error, {:unreadable, "the image preparation timed out"}}
    end
  end

  @spec jpeg_dimensions(binary()) :: {:ok, dimensions()} | :unknown
  defp jpeg_dimensions(<<0xFF, 0xFF, rest::binary>>), do: jpeg_dimensions(<<0xFF, rest::binary>>)

  defp jpeg_dimensions(<<0xFF, marker, rest::binary>>)
       when marker in [0x00, 0x01, 0xD0, 0xD1, 0xD2, 0xD3, 0xD4, 0xD5, 0xD6, 0xD7, 0xD8],
       do: jpeg_dimensions(rest)

  defp jpeg_dimensions(<<0xFF, marker, _rest::binary>>) when marker in [0xD9, 0xDA], do: :unknown

  defp jpeg_dimensions(
         <<0xFF, marker, seg_len::big-16, _precision::8, h::big-16, w::big-16, _::binary>>
       )
       when marker in [
              0xC0,
              0xC1,
              0xC2,
              0xC3,
              0xC5,
              0xC6,
              0xC7,
              0xC9,
              0xCA,
              0xCB,
              0xCD,
              0xCE,
              0xCF
            ] and seg_len >= 7 and w > 0 and h > 0,
       do: {:ok, {w, h}}

  defp jpeg_dimensions(<<0xFF, _marker, seg_len::big-16, rest::binary>>) when seg_len >= 2 do
    skip = seg_len - 2

    case rest do
      <<_skipped::binary-size(^skip), tail::binary>> -> jpeg_dimensions(tail)
      _truncated -> :unknown
    end
  end

  defp jpeg_dimensions(_other), do: :unknown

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
