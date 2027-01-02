defmodule Minga.Clipboard.System do
  @moduledoc """
  System clipboard backend using platform-native tools.

  Reads from and writes to the system clipboard using the best available
  tool for the current platform:

  - **macOS**: native plain-text pasteboard via `osascript`
  - **Linux (Wayland)**: `wl-paste` / `wl-copy`
  - **Linux (X11)**: `xclip -selection clipboard`
  - **Linux (X11 alt)**: `xsel --clipboard`

  All functions degrade gracefully: `read/0` returns `nil` and `write/1`
  returns `:unavailable` when no clipboard tool is found.

  ## Executable caching

  The clipboard tool and its path are detected once on first use and cached
  in `:persistent_term`. The tool doesn't change during a session, so
  repeating `System.find_executable/1` on every read/write is wasted work.
  """

  @behaviour Minga.Clipboard.Behaviour

  # pbcopy infers RTF and EPS from the first bytes. Declare the text type explicitly.
  @write_macos_text """
  ObjC.import("AppKit");
  function run() {
    const input = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile;
    const board = $.NSPasteboard.generalPasteboard;
    board.clearContents;
    if (!board.setDataForType(input, $.NSPasteboardTypeString)) {
      throw new Error("The pasteboard rejected the text");
    }
  }
  """

  # pbpaste can fall back to RTF or EPS. Editor pastes read only plain text.
  # Write the exact bytes to stdout instead of osascript's line-oriented result.
  @read_macos_text """
  ObjC.import("AppKit");
  function run() {
    const text = $.NSPasteboard.generalPasteboard.stringForType($.NSPasteboardTypeString);
    if (ObjC.unwrap(text) != null) {
      $.NSFileHandle.fileHandleWithStandardOutput.writeData(text.dataUsingEncoding($.NSUTF8StringEncoding));
    }
  }
  """

  @read_macos_image """
  ObjC.import("AppKit");
  function run() {
    const pb = $.NSPasteboard.generalPasteboard;
    const types = [
      ["public.png", "image/png", "image.png"],
      ["org.webmproject.webp", "image/webp", "image.webp"],
      ["com.compuserve.gif", "image/gif", "image.gif"],
      ["public.jpeg", "image/jpeg", "image.jpg"]
    ];
    const out = $.NSFileHandle.fileHandleWithStandardOutput;
    const maxBytes = 25 * 1024 * 1024;
    for (const [uti, mt, fallbackName] of types) {
      const data = pb.dataForType(uti);
      if (ObjC.unwrap(data) != null && data.length > 0) {
        if (data.length > maxBytes) {
          out.writeData($("TOO_LARGE:" + data.length + "\\n").dataUsingEncoding($.NSUTF8StringEncoding));
          return;
        }
        const rawName = ObjC.unwrap(pb.stringForType("public.url-name")) || fallbackName;
        const cleanName = String(rawName).replace(/[\\r\\n]/g, "");
        out.writeData($(mt + "\\n" + cleanName + "\\n").dataUsingEncoding($.NSUTF8StringEncoding));
        out.writeData(data);
        return;
      }
    }
    const tiff = pb.dataForType("public.tiff");
    const tiffLen = ObjC.unwrap(tiff) != null ? Number(tiff.length) : 0;
    if (tiffLen > 0) {
      if (tiffLen > 64 * 1024 * 1024) {
        out.writeData($("TOO_LARGE:" + tiffLen + "\\n").dataUsingEncoding($.NSUTF8StringEncoding));
        return;
      }
      ObjC.import("ImageIO");
      const maxDim = 16384;
      const maxPixels = 67108864;
      const maxAllocBytes = 300 * 1024 * 1024;
      const maxLongEdge = 1568;
      const src = $.CGImageSourceCreateWithData(tiff, $({}));
      if (ObjC.unwrap(src) == null || $.CGImageSourceGetCount(src) < 1) {
        return;
      }
      const rawProps = $.CGImageSourceCopyPropertiesAtIndex(src, 0, $({}));
      if (rawProps == null || ObjC.unwrap(rawProps) == null) {
        return;
      }
      const props = ObjC.castRefToObject(rawProps);
      if (!props || typeof props.objectForKey !== "function") {
        return;
      }
      const w = Number(ObjC.unwrap(props.objectForKey("PixelWidth")) || 0);
      const h = Number(ObjC.unwrap(props.objectForKey("PixelHeight")) || 0);
      const depth = Number(ObjC.unwrap(props.objectForKey("Depth")) || 8);
      if (!(w > 0 && h > 0)) {
        return;
      }
      const bytesPerSample = Math.max(1, Math.ceil(depth / 8));
      const pixels = w * h;
      const decodedBytes = pixels * 4 * bytesPerSample;
      let peakBytes = decodedBytes + tiffLen;
      const longEdge = Math.max(w, h);
      if (longEdge > maxLongEdge) {
        const scale = maxLongEdge / longEdge;
        const tw = Math.min(maxLongEdge, Math.max(1, Math.round(w * scale)));
        const th = Math.min(maxLongEdge, Math.max(1, Math.round(h * scale)));
        peakBytes = decodedBytes + (w * th * 16) + (tw * th * 4) + tiffLen;
      }
      if (w > maxDim || h > maxDim) {
        const msg = "image dimensions (" + w + "x" + h + ") exceed the " + maxDim + "px limit";
        out.writeData($("REFUSED:" + msg + "\\n").dataUsingEncoding($.NSUTF8StringEncoding));
        return;
      }
      if (pixels > maxPixels || decodedBytes > maxAllocBytes || peakBytes > maxAllocBytes) {
        const msg = "image decoded working memory (" + w + "x" + h + ") exceeds the 300 MiB safety limit";
        out.writeData($("REFUSED:" + msg + "\\n").dataUsingEncoding($.NSUTF8StringEncoding));
        return;
      }
      const rep = $.NSBitmapImageRep.imageRepWithData(tiff);
      if (ObjC.unwrap(rep) != null) {
        const png = rep.representationUsingTypeProperties($.NSBitmapImageFileTypePNG, $({}));
        const pngLen = ObjC.unwrap(png) != null ? Number(png.length) : 0;
        if (pngLen > 0) {
          if (pngLen > maxBytes) {
            out.writeData($("TOO_LARGE:" + pngLen + "\\n").dataUsingEncoding($.NSUTF8StringEncoding));
            return;
          }
          const rawName = ObjC.unwrap(pb.stringForType("public.url-name")) || "image.png";
          const cleanName = String(rawName).replace(/[\\r\\n]/g, "");
          out.writeData($("image/png\\n" + cleanName + "\\n").dataUsingEncoding($.NSUTF8StringEncoding));
          out.writeData(png);
        }
      }
    }
  }
  """

  @max_image_clipboard_bytes 25 * 1024 * 1024
  @image_mimes [
    {"image/png", "image.png"},
    {"image/webp", "image.webp"},
    {"image/gif", "image.gif"},
    {"image/jpeg", "image.jpg"}
  ]

  @typedoc "Raw image payload read from the system clipboard."
  @type image_payload :: %{
          media_type: String.t(),
          suggested_name: String.t(),
          source_label: String.t(),
          data: binary()
        }

  @typedoc "Result of reading an image from the system clipboard."
  @type image_read_result ::
          {:ok, image_payload()}
          | :none
          | {:too_large, non_neg_integer()}
          | {:refused, String.t()}
          | {:error, term()}

  # Cached tool info stores the resolved paths for both the read and write
  # executables. The clipboard tool doesn't change during a session, so we
  # detect once and cache in :persistent_term to avoid repeated PATH lookups.
  @typep tool_info ::
           %{read: {String.t(), [String.t()]}, write: {String.t(), [String.t()]}}
           | :none

  @impl true
  @spec read() :: String.t() | nil
  def read do
    case cached_tool_info() do
      %{read: {path, args}} -> run_read(path, args)
      :none -> nil
    end
  end

  @doc "Reads raw image bytes from the system clipboard when an image item is present."
  @spec read_image() :: image_read_result()
  def read_image do
    cond do
      osascript = System.find_executable("osascript") ->
        read_macos_image(osascript)

      wl_paste = System.find_executable("wl-paste") ->
        read_linux_image(wl_paste, ["--list-types"], &["--type", &1])

      xclip = System.find_executable("xclip") ->
        read_linux_image(
          xclip,
          ["-selection", "clipboard", "-t", "TARGETS", "-o"],
          &["-selection", "clipboard", "-t", &1, "-o"]
        )

      true ->
        :none
    end
  end

  @impl true
  @spec write(String.t()) :: :ok | :unavailable | {:error, term()}
  def write(text) when is_binary(text) do
    case cached_tool_info() do
      %{write: command} -> write(text, command)
      :none -> :unavailable
    end
  end

  @doc "Writes through an already resolved clipboard executable and its arguments."
  @spec write(String.t(), {String.t(), [String.t()]}, pos_integer()) :: :ok | {:error, term()}
  def write(text, {path, args}, timeout_ms \\ 5_000)
      when is_binary(text) and is_integer(timeout_ms) and timeout_ms > 0,
      do: run_write(path, args, text, timeout_ms)

  # ── Tool detection and caching ─────────────────────────────────────────────

  @persistent_term_key {__MODULE__, :tool_info}

  @spec cached_tool_info() :: tool_info()
  defp cached_tool_info do
    case :persistent_term.get(@persistent_term_key, nil) do
      nil ->
        info = detect_tool()
        :persistent_term.put(@persistent_term_key, info)
        info

      info ->
        info
    end
  end

  @doc false
  @spec reset_cache() :: :ok
  def reset_cache do
    :persistent_term.erase(@persistent_term_key)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec detect_tool() :: tool_info()
  defp detect_tool do
    find_platform(
      "osascript",
      "osascript",
      ["-l", "JavaScript", "-e", @write_macos_text],
      ["-l", "JavaScript", "-e", @read_macos_text]
    ) ||
      find_platform("wl-copy", "wl-paste", [], ~w[--no-newline --type text]) ||
      find_platform("xclip", "xclip", ~w[-selection clipboard], ~w[-selection clipboard -o]) ||
      find_platform("xsel", "xsel", ~w[--clipboard --input], ~w[--clipboard --output]) ||
      :none
  end

  @spec find_platform(String.t(), String.t(), [String.t()], [String.t()]) :: tool_info() | nil
  defp find_platform(write_cmd, read_cmd, write_args, read_args) do
    with write_path when write_path != nil <- System.find_executable(write_cmd),
         read_path when read_path != nil <- System.find_executable(read_cmd) do
      %{write: {write_path, write_args}, read: {read_path, read_args}}
    else
      _ -> nil
    end
  end

  # ── Read/Write ─────────────────────────────────────────────────────────────

  @spec run_read(String.t(), [String.t()]) :: String.t() | nil
  defp run_read(executable, args) do
    port =
      Port.open({:spawn_executable, executable}, [
        :binary,
        :exit_status,
        :use_stdio,
        args: args
      ])

    collect_port_output(port, [])
  rescue
    ErlangError -> nil
    ArgumentError -> nil
  end

  @spec collect_port_output(port(), [binary()], non_neg_integer(), pos_integer() | :infinity) ::
          String.t() | {:too_large, non_neg_integer()} | nil
  defp collect_port_output(port, chunks, total_bytes \\ 0, max_bytes \\ :infinity) do
    receive do
      {^port, {:data, data}} ->
        next_total = total_bytes + byte_size(data)

        if max_bytes != :infinity and next_total > max_bytes do
          Port.close(port)
          {:too_large, next_total}
        else
          collect_port_output(port, [data | chunks], next_total, max_bytes)
        end

      {^port, {:exit_status, 0}} ->
        chunks |> Enum.reverse() |> IO.iodata_to_binary()

      {^port, {:exit_status, _code}} ->
        nil
    after
      5_000 ->
        Port.close(port)
        nil
    end
  end

  @spec read_macos_image(String.t()) :: image_read_result()
  defp read_macos_image(osascript) do
    port =
      Port.open({:spawn_executable, osascript}, [
        :binary,
        :exit_status,
        :use_stdio,
        args: ["-l", "JavaScript", "-e", @read_macos_image]
      ])

    case collect_port_output(port, [], 0, @max_image_clipboard_bytes + 4096) do
      nil -> :none
      "" -> :none
      {:too_large, size} -> {:too_large, size}
      output -> parse_macos_image_output(output)
    end
  rescue
    ErlangError -> :none
    ArgumentError -> :none
  end

  @doc "Parses stdout from the macOS image pasteboard helper script."
  @spec parse_macos_image_output(binary()) :: image_read_result()
  def parse_macos_image_output("TOO_LARGE:" <> len_str) do
    len_line = len_str |> :binary.split("\n") |> hd() |> String.trim()

    case Integer.parse(len_line) do
      {size, _} -> {:too_large, size}
      :error -> :none
    end
  end

  def parse_macos_image_output("REFUSED:" <> reason_str) do
    reason = reason_str |> :binary.split("\n") |> hd() |> String.trim()
    if reason == "", do: :none, else: {:refused, reason}
  end

  def parse_macos_image_output(output) do
    with [media_type, rest] <- :binary.split(output, "\n"),
         [suggested_name, data] when byte_size(data) > 0 <- :binary.split(rest, "\n") do
      {:ok,
       %{
         media_type: media_type,
         suggested_name: suggested_name,
         source_label: "clipboard",
         data: data
       }}
    else
      _ -> :none
    end
  end

  @spec read_linux_image(String.t(), [String.t()], (String.t() -> [String.t()])) ::
          image_read_result()
  defp read_linux_image(tool, list_args, read_args_fn) do
    with targets_text when is_binary(targets_text) <- run_read(tool, list_args),
         {mime, default_name} <- pick_image_mime(targets_text) do
      read_linux_image_bytes(tool, read_args_fn.(mime), mime, default_name)
    else
      _none -> :none
    end
  end

  @spec pick_image_mime(String.t()) :: {String.t(), String.t()} | nil
  defp pick_image_mime(targets_text) do
    offered = targets_text |> String.split(~r/\r?\n/, trim: true) |> MapSet.new()
    Enum.find(@image_mimes, fn {mime, _name} -> MapSet.member?(offered, mime) end)
  end

  @spec read_linux_image_bytes(String.t(), [String.t()], String.t(), String.t()) ::
          image_read_result()
  defp read_linux_image_bytes(tool, args, mime, default_name) do
    port =
      Port.open({:spawn_executable, tool}, [
        :binary,
        :exit_status,
        :use_stdio,
        args: args
      ])

    case collect_port_output(port, [], 0, @max_image_clipboard_bytes) do
      nil ->
        :none

      "" ->
        :none

      {:too_large, size} ->
        {:too_large, size}

      data ->
        {:ok,
         %{
           media_type: mime,
           suggested_name: default_name,
           source_label: "clipboard",
           data: data
         }}
    end
  rescue
    ErlangError -> :none
    ArgumentError -> :none
  end

  @spec run_write(String.t(), [String.t()], String.t(), pos_integer()) :: :ok | {:error, term()}
  defp run_write(executable, args, text, timeout_ms) do
    # The shipped native runner feeds exactly the supplied bytes, closes the
    # child's stdin and owns its process group. Its timeout result is emitted
    # only after the terminated child has been reaped, so a later clipboard
    # writer cannot overtake a still-running older command.
    helper = Path.join(:code.priv_dir(:minga), "minga-hook-runner")
    command = "exec " <> Enum.map_join([executable | args], " ", &shell_quote/1)
    arguments = [Integer.to_string(timeout_ms), Integer.to_string(byte_size(text)), command]

    port =
      Port.open({:spawn_executable, helper}, [
        :binary,
        :exit_status,
        :use_stdio,
        args: arguments
      ])

    if text != "", do: Port.command(port, text)
    await_write_result(port, [])
  rescue
    e in [ErlangError, ArgumentError] -> {:error, Exception.message(e)}
  end

  @spec shell_quote(String.t()) :: String.t()
  defp shell_quote(arg), do: "'" <> String.replace(arg, "'", "'\"'\"'") <> "'"

  @spec await_write_result(port(), [binary()]) :: :ok | {:error, term()}
  defp await_write_result(port, chunks) do
    receive do
      {^port, {:data, data}} ->
        await_write_result(port, [data | chunks])

      {^port, {:exit_status, 0}} ->
        chunks |> Enum.reverse() |> IO.iodata_to_binary() |> decode_write_result()

      {^port, {:exit_status, code}} ->
        {:error, {:clipboard_runner_exit, code}}
    end
  end

  @spec decode_write_result(binary()) :: :ok | {:error, term()}
  defp decode_write_result(output) do
    case JSON.decode(output) do
      {:ok, %{"status" => "allow"}} -> :ok
      {:ok, %{"reason" => %{"type" => "timeout"}}} -> {:error, :timeout}
      {:ok, %{"reason" => %{"type" => "exit", "status" => code}}} -> {:error, "exit #{code}"}
      _ -> {:error, :clipboard_runner_failed}
    end
  end
end
