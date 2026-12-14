defmodule Minga.Extension.HexClient do
  @moduledoc """
  Queries the Hex API for compatible extension releases.

  Checks `https://hex.pm/api/packages/<package>` and release metadata so
  update checks can filter out retired releases, versions excluded by the
  user's config requirement, and releases whose `minga_sdk` dependency does
  not match the running Minga.
  """

  alias Minga.Extension.Sdk

  @default_base_url "https://hex.pm/api"
  @http_timeout_ms 5_000

  @typedoc "Result of checking a Hex package for a newer compatible release."
  @type check_result ::
          {:ok, %{installed_version: String.t() | nil, latest_version: String.t()}}
          | :up_to_date
          | {:error, String.t()}

  @doc """
  Checks whether `package` has a newer release compatible with `installed_version`,
  the user's `constraint`, and the running Minga's `minga_sdk` version.
  """
  @spec latest_compatible(String.t(), String.t() | nil, String.t() | nil, keyword()) ::
          check_result()
  def latest_compatible(package, installed_version, constraint, opts \\ [])
      when is_binary(package) and (is_binary(installed_version) or is_nil(installed_version)) and
             (is_binary(constraint) or is_nil(constraint)) and is_list(opts) do
    base_url = Keyword.get(opts, :base_url, @default_base_url)
    sdk_version = Keyword.get_lazy(opts, :sdk_version, &Sdk.version/0)

    with {:ok, package_data} <- fetch_json("#{base_url}/packages/#{package}", opts),
         {:ok, releases} <- extract_releases(package_data),
         candidates = filter_candidates(releases, installed_version, constraint),
         {:ok, latest} <-
           find_compatible_release(base_url, package, candidates, sdk_version, opts) do
      case latest do
        nil -> :up_to_date
        version -> {:ok, %{installed_version: installed_version, latest_version: version}}
      end
    end
  end

  # ── Candidate filtering ─────────────────────────────────────────────────────

  @spec extract_releases(term()) :: {:ok, [map()]} | {:error, String.t()}
  defp extract_releases(%{"releases" => releases}) when is_list(releases), do: {:ok, releases}
  defp extract_releases(_other), do: {:error, "invalid Hex package response"}

  @spec filter_candidates([map()], String.t() | nil, String.t() | nil) :: [{Version.t(), map()}]
  defp filter_candidates(releases, installed_version, constraint) do
    installed_ver = parse_optional_version(installed_version)
    parsed_constraint = parse_optional_requirement(constraint)

    releases
    |> Enum.reject(&retired?/1)
    |> Enum.reduce([], fn release, acc ->
      case candidate_version(release, installed_ver, parsed_constraint) do
        {:ok, ver} -> [{ver, release} | acc]
        :skip -> acc
      end
    end)
    |> Enum.sort_by(&elem(&1, 0), {:desc, Version})
  end

  @spec candidate_version(map(), Version.t() | nil, Version.Requirement.t() | nil | :invalid) ::
          {:ok, Version.t()} | :skip
  defp candidate_version(%{"version" => raw_ver}, installed_ver, parsed_constraint) do
    case Version.parse(raw_ver) do
      {:ok, ver} ->
        if matches_constraint?(ver, parsed_constraint) and
             newer_than_installed?(ver, installed_ver) do
          {:ok, ver}
        else
          :skip
        end

      :error ->
        :skip
    end
  end

  defp candidate_version(_release, _installed_ver, _parsed_constraint), do: :skip

  @spec retired?(map()) :: boolean()
  defp retired?(%{"retired" => false}), do: false
  defp retired?(%{"retired" => nil}), do: false
  defp retired?(%{"retired" => _}), do: true
  defp retired?(_release), do: false

  @spec parse_optional_version(String.t() | nil) :: Version.t() | nil
  defp parse_optional_version(nil), do: nil

  defp parse_optional_version(raw) when is_binary(raw) do
    case Version.parse(raw) do
      {:ok, ver} -> ver
      :error -> nil
    end
  end

  @spec parse_optional_requirement(String.t() | nil) :: Version.Requirement.t() | nil | :invalid
  defp parse_optional_requirement(nil), do: nil

  defp parse_optional_requirement(raw) when is_binary(raw) do
    case Version.parse_requirement(raw) do
      {:ok, req} -> req
      :error -> :invalid
    end
  end

  @spec matches_constraint?(Version.t(), Version.Requirement.t() | nil | :invalid) :: boolean()
  defp matches_constraint?(_ver, nil), do: true
  defp matches_constraint?(_ver, :invalid), do: false
  defp matches_constraint?(ver, req), do: Version.match?(ver, req)

  @spec newer_than_installed?(Version.t(), Version.t() | nil) :: boolean()
  defp newer_than_installed?(_ver, nil), do: true
  defp newer_than_installed?(ver, installed_ver), do: Version.compare(ver, installed_ver) == :gt

  # ── SDK compatibility check ─────────────────────────────────────────────────

  @spec find_compatible_release(
          String.t(),
          String.t(),
          [{Version.t(), map()}],
          String.t(),
          keyword()
        ) :: {:ok, String.t() | nil} | {:error, String.t()}
  defp find_compatible_release(_base_url, _package, [], _sdk_version, _opts), do: {:ok, nil}

  defp find_compatible_release(base_url, package, [{ver, release} | rest], sdk_version, opts) do
    ver_str = Version.to_string(ver)

    with {:ok, requirements} <- fetch_requirements(base_url, package, ver_str, release, opts) do
      if sdk_compatible?(requirements, sdk_version) do
        {:ok, ver_str}
      else
        find_compatible_release(base_url, package, rest, sdk_version, opts)
      end
    end
  end

  @spec fetch_requirements(String.t(), String.t(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, String.t()}
  defp fetch_requirements(_base_url, _package, _ver_str, %{"requirements" => reqs}, _opts)
       when is_map(reqs),
       do: {:ok, reqs}

  defp fetch_requirements(base_url, package, ver_str, _release, opts) do
    case fetch_json("#{base_url}/packages/#{package}/releases/#{ver_str}", opts) do
      {:ok, %{"requirements" => reqs}} when is_map(reqs) -> {:ok, reqs}
      {:ok, _other} -> {:ok, %{}}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec sdk_compatible?(map(), String.t()) :: boolean()
  defp sdk_compatible?(requirements, sdk_version) do
    case Map.get(requirements, "minga_sdk") do
      %{"requirement" => req_str} when is_binary(req_str) ->
        case Version.parse_requirement(req_str) do
          {:ok, req} -> Version.match?(sdk_version, req)
          :error -> false
        end

      nil ->
        true

      _other ->
        false
    end
  end

  # ── HTTP helper ─────────────────────────────────────────────────────────────

  @spec fetch_json(String.t(), keyword()) :: {:ok, term()} | {:error, String.t()}
  defp fetch_json(url, opts) do
    timeout_ms = Keyword.get(opts, :timeout_ms, @http_timeout_ms)

    request_opts =
      [
        url: url,
        headers: [{"accept", "application/json"}, {"user-agent", "minga/#{Minga.version()}"}],
        receive_timeout: timeout_ms,
        connect_options: [timeout: timeout_ms],
        retry: false,
        max_retries: 0
      ] ++ Keyword.take(opts, [:plug])

    case perform_get(request_opts, opts) do
      {:ok, %{status: 200, body: body}} -> decode_body(body)
      {:ok, %{status: status}} -> {:error, "Hex API returned HTTP #{status}"}
      {:error, reason} -> {:error, "Hex API request failed: #{inspect(reason)}"}
    end
  end

  @spec perform_get(keyword(), keyword()) :: {:ok, map()} | {:error, term()}
  defp perform_get(request_opts, opts) do
    case Keyword.get(opts, :fetcher) do
      fetcher when is_function(fetcher, 1) -> fetcher.(request_opts)
      nil -> Req.get(request_opts)
    end
  rescue
    exception -> {:error, exception}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  @spec decode_body(term()) :: {:ok, term()} | {:error, String.t()}
  defp decode_body(body) when is_map(body) or is_list(body), do: {:ok, body}

  defp decode_body(body) when is_binary(body) do
    case JSON.decode(body) do
      {:ok, decoded} -> {:ok, decoded}
      {:error, _reason} -> {:error, "invalid JSON from Hex API"}
    end
  end

  defp decode_body(_other), do: {:error, "invalid response body from Hex API"}
end
