defmodule Minga.Remote.ReleaseResolver do
  @moduledoc """
  Resolves, validates, and locally caches Minga release tarballs and SHA256 digests for remote host installation.
  """

  @default_repo "getminga/minga"

  @type platform :: %{
          required(:os) => String.t(),
          required(:arch) => String.t(),
          required(:libc) => String.t(),
          optional(atom()) => term()
        }

  @type resolved_release :: %{
          version: String.t(),
          filename: String.t(),
          url: String.t() | nil,
          sha256: String.t(),
          archive_path: String.t() | nil
        }

  @type http_get_fun :: (String.t() -> {:ok, binary()} | {:error, term()})

  @doc "Validates that `{os, arch, libc}` has a supported prebuilt Minga release artifact."
  @spec validate_platform(platform()) :: :ok | {:error, {:unsupported_platform, platform()}}
  def validate_platform(%{os: "linux", arch: arch, libc: "glibc"})
      when arch in ["x86_64", "aarch64"],
      do: :ok

  def validate_platform(%{os: "macos", arch: "aarch64", libc: "system"}), do: :ok

  def validate_platform(%{os: os, arch: arch, libc: libc}),
    do: {:error, {:unsupported_platform, %{os: os, arch: arch, libc: libc}}}

  @doc "Formats an unsupported platform error into a diagnostic naming OS, architecture, and libc."
  @spec format_unsupported_platform(platform()) :: String.t()
  def format_unsupported_platform(%{os: os, arch: arch, libc: libc}) do
    "Unsupported remote target platform (os=#{os}, arch=#{arch}, libc=#{libc}). " <>
      "Supported prebuilt targets are linux/x86_64/glibc, linux/aarch64/glibc, and macos/aarch64/system."
  end

  @doc "Resolves a release archive and SHA256 digest for `platform` from a local `--archive` or GitHub Releases."
  @spec resolve(platform(), keyword()) :: {:ok, resolved_release()} | {:error, term()}
  def resolve(platform, opts \\ []) when is_map(platform) and is_list(opts) do
    with :ok <- validate_platform(platform) do
      case Keyword.get(opts, :archive) do
        archive when is_binary(archive) and archive != "" ->
          resolve_local_archive(archive, opts)

        _nil ->
          resolve_remote_release(platform, opts)
      end
    end
  end

  @doc "Downloads `url` to a local temporary file and verifies its SHA256 digest."
  @spec download_local(String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def download_local(url, expected_sha256, opts \\ [])
      when is_binary(url) and is_binary(expected_sha256) and is_list(opts) do
    dest_dir = Keyword.get(opts, :tmp_dir, System.tmp_dir!())
    dest_path = Path.join(dest_dir, "minga-remote-#{System.unique_integer([:positive])}.tar.gz")
    download_fun = Keyword.get(opts, :download_fun, &default_download/2)

    with :ok <- File.mkdir_p(dest_dir),
         :ok <- download_fun.(url, dest_path),
         {:ok, actual} <- sha256_file(dest_path),
         :ok <- verify_sha256(actual, expected_sha256) do
      {:ok, dest_path}
    else
      {:error, _reason} = error ->
        File.rm(dest_path)
        error
    end
  end

  @doc "Computes the lowercase hex SHA256 digest of a file."
  @spec sha256_file(String.t()) :: {:ok, String.t()} | {:error, term()}
  def sha256_file(path) when is_binary(path) do
    if File.regular?(path) do
      hash =
        path
        |> File.stream!(65_536)
        |> Enum.reduce(:crypto.hash_init(:sha256), fn chunk, acc ->
          :crypto.hash_update(acc, chunk)
        end)
        |> :crypto.hash_final()
        |> Base.encode16(case: :lower)

      {:ok, hash}
    else
      {:error, {:archive_not_found, path}}
    end
  end

  @doc "Selects the matching asset from a decoded GitHub release payload."
  @spec select_asset_from_release(map(), platform()) ::
          {:ok, resolved_release()} | {:error, term()}
  def select_asset_from_release(%{"tag_name" => tag, "assets" => assets}, platform)
      when is_binary(tag) and is_list(assets) do
    version = String.trim_leading(tag, "v")
    expected_names = candidate_asset_names(version, platform)

    case Enum.find(assets, fn asset -> Map.get(asset, "name") in expected_names end) do
      nil ->
        {:error, {:release_asset_not_found, version, platform}}

      asset ->
        build_resolved_asset(version, asset, assets)
    end
  end

  def select_asset_from_release(_release, _platform), do: {:error, :invalid_release_payload}

  @spec candidate_asset_names(String.t(), platform()) :: [String.t()]
  defp candidate_asset_names(version, %{os: os, arch: arch}) do
    ["minga_#{version}_#{os}_#{arch}.tar.gz", "minga_#{os}_#{arch}.tar.gz"]
  end

  @spec build_resolved_asset(String.t(), map(), [map()]) ::
          {:ok, resolved_release()} | {:error, term()}
  defp build_resolved_asset(version, asset, assets) do
    name = Map.fetch!(asset, "name")
    url = Map.get(asset, "browser_download_url")

    if is_binary(url) and url != "" do
      with {:ok, sha256} <- extract_asset_sha256(asset, name, assets) do
        {:ok,
         %{
           version: version,
           filename: name,
           url: url,
           sha256: sha256,
           archive_path: nil
         }}
      end
    else
      {:error, {:missing_asset_download_url, name}}
    end
  end

  @spec extract_asset_sha256(map(), String.t(), [map()]) :: {:ok, String.t()} | {:error, term()}
  defp extract_asset_sha256(%{"digest" => "sha256:" <> hex}, _name, _assets) do
    normalize_sha256(hex)
  end

  defp extract_asset_sha256(_asset, name, _assets) do
    {:error, {:missing_asset_sha256, name}}
  end

  @spec resolve_local_archive(String.t(), keyword()) ::
          {:ok, resolved_release()} | {:error, term()}
  defp resolve_local_archive(archive_path, opts) do
    expanded = Path.expand(archive_path)

    with {:ok, actual_sha256} <- sha256_file(expanded),
         :ok <- maybe_verify_expected_sha256(actual_sha256, Keyword.get(opts, :sha256)),
         {:ok, version} <- resolve_archive_version(expanded, Keyword.get(opts, :version)) do
      {:ok,
       %{
         version: version,
         filename: Path.basename(expanded),
         url: nil,
         sha256: actual_sha256,
         archive_path: expanded
       }}
    end
  end

  @spec maybe_verify_expected_sha256(String.t(), String.t() | nil) :: :ok | {:error, term()}
  defp maybe_verify_expected_sha256(_actual, nil), do: :ok

  defp maybe_verify_expected_sha256(actual, expected) when is_binary(expected) do
    with {:ok, normalized} <- normalize_sha256(expected) do
      verify_sha256(actual, normalized)
    end
  end

  @spec verify_sha256(String.t(), String.t()) :: :ok | {:error, {:sha256_mismatch, map()}}
  defp verify_sha256(actual, expected) when actual == expected, do: :ok

  defp verify_sha256(actual, expected),
    do: {:error, {:sha256_mismatch, %{expected: expected, actual: actual}}}

  @spec normalize_sha256(String.t()) :: {:ok, String.t()} | {:error, :invalid_sha256}
  defp normalize_sha256(hex) when is_binary(hex) do
    normalized = String.downcase(String.trim(hex))

    if Regex.match?(~r/^[0-9a-f]{64}$/, normalized),
      do: {:ok, normalized},
      else: {:error, :invalid_sha256}
  end

  @spec resolve_archive_version(String.t(), String.t() | nil) ::
          {:ok, String.t()} | {:error, term()}
  defp resolve_archive_version(_archive, version) when is_binary(version) and version != "",
    do: {:ok, String.trim_leading(version, "v")}

  defp resolve_archive_version(archive, _nil) do
    case System.cmd("tar", ["-xzOf", archive, "minga/releases/start_erl.data"],
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        case output |> String.trim() |> String.split() do
          [_erts, version] when version != "" -> {:ok, version}
          _other -> infer_version_from_filename(archive)
        end

      _error ->
        infer_version_from_filename(archive)
    end
  end

  @spec infer_version_from_filename(String.t()) :: {:ok, String.t()} | {:error, term()}
  defp infer_version_from_filename(archive) do
    base = Path.basename(archive)

    case Regex.run(~r/^minga_([0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9.]+)?)_/, base) do
      [_, version] -> {:ok, version}
      nil -> {:error, {:missing_archive_version, base}}
    end
  end

  @spec resolve_remote_release(platform(), keyword()) ::
          {:ok, resolved_release()} | {:error, term()}
  defp resolve_remote_release(platform, opts) do
    repo = Keyword.get(opts, :repo, @default_repo)
    base_api_url = Keyword.get(opts, :api_base_url, "https://api.github.com/repos/#{repo}")
    http_get = Keyword.get(opts, :http_get, &default_http_get/1)

    with {:ok, release} <- fetch_release_json(base_api_url, Keyword.get(opts, :version), http_get) do
      select_asset_from_release(release, platform)
    end
  end

  @spec fetch_release_json(String.t(), String.t() | nil, http_get_fun()) ::
          {:ok, map()} | {:error, term()}
  defp fetch_release_json(base_api_url, version, http_get)
       when is_binary(version) and version != "" do
    tag = "v" <> String.trim_leading(version, "v")
    url = "#{base_api_url}/releases/tags/#{tag}"

    with {:ok, body} <- http_get.(url),
         {:ok, decoded} when is_map(decoded) <- JSON.decode(body) do
      {:ok, decoded}
    end
  end

  defp fetch_release_json(base_api_url, nil, http_get) do
    # Rolling prereleases are published as GitHub prereleases, so /releases/latest may omit them.
    url = "#{base_api_url}/releases?per_page=10"

    with {:ok, body} <- http_get.(url),
         {:ok, releases} when is_list(releases) <- JSON.decode(body) do
      pick_published_release(releases)
    end
  end

  @spec pick_published_release([term()]) :: {:ok, map()} | {:error, :no_published_releases}
  defp pick_published_release(releases) do
    case Enum.find(releases, &published_release_with_assets?/1) do
      nil -> {:error, :no_published_releases}
      release -> {:ok, release}
    end
  end

  @spec published_release_with_assets?(term()) :: boolean()
  defp published_release_with_assets?(%{"draft" => false, "assets" => assets})
       when is_list(assets) and assets != [],
       do: true

  defp published_release_with_assets?(_other), do: false

  @spec default_http_get(String.t()) :: {:ok, binary()} | {:error, term()}
  defp default_http_get(url) do
    case System.cmd(
           "curl",
           [
             "-fsSL",
             "-H",
             "Accept: application/vnd.github+json",
             "-H",
             "User-Agent: minga-remote-cli",
             url
           ],
           stderr_to_stdout: true
         ) do
      {body, 0} -> {:ok, body}
      {output, status} -> {:error, {:http_get_failed, url, status, String.trim(output)}}
    end
  end

  @spec default_download(String.t(), String.t()) :: :ok | {:error, term()}
  defp default_download(url, dest_path) do
    case System.cmd(
           "curl",
           ["-fsSL", "-o", dest_path, url],
           stderr_to_stdout: true
         ) do
      {_output, 0} -> :ok
      {output, status} -> {:error, {:download_failed, url, status, String.trim(output)}}
    end
  end
end
