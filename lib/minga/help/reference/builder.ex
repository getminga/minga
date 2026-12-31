defmodule Minga.Help.Reference.Builder do
  @moduledoc false

  alias Code.Typespec
  alias Minga.Help.Docs
  alias Minga.Help.Reference
  alias Minga.Help.Reference.Guide
  alias Minga.Help.Search.Index

  @type source :: %{
          name: String.t(),
          version: String.t(),
          root: Path.t(),
          ebin: Path.t(),
          extras: [Path.t() | {Path.t(), keyword()}],
          modules: [Path.t()]
        }
  @typep kind :: :function | :macro | :callback | :macrocallback | :type | :module | :guide
  @typep page :: %{
           id: String.t(),
           origin: String.t(),
           kind: kind(),
           aliases: [String.t()],
           source: String.t(),
           path: Path.t(),
           docs: String.t(),
           signatures: [String.t()],
           specs: [String.t()],
           metadata: map()
         }

  @callable_kinds [:function, :macro]
  @kinds @callable_kinds ++ [:callback, :macrocallback, :type]
  @callable_entry_kinds Enum.map(@callable_kinds, &Atom.to_string/1)

  # Consume fences and complete links before considering bare ExDoc code references.
  @markdown_tokens ~r/^ {0,3}(?:(`{3,})|(~{3,}))[^\n]*\n.*?(?:^ {0,3}(?:\1`*|\2~*)[ \t]*$|\z)|(?<label>\[[^\]\n]*\])\((?<destination>[^)\s#]*)(?<anchor>#[^)]*)?\)|(?<![\\`])(`+)(?!`)([^\n]*?)(?<!`)\6(?!`)/msu

  @doc "Builds the reference and a separate coverage receipt from the selected ExDoc inputs."
  @spec build!([source()], String.t()) :: {binary(), binary()}
  def build!(sources, version) do
    app = Enum.find(sources, &(&1.name == "minga"))
    sdk = Enum.find(sources, &(&1.name == "minga_sdk"))
    published = Enum.flat_map(sources, &public_pages/1)

    sdk_ids =
      for %{source: "minga_sdk", id: id, aliases: aliases, kind: kind} <- published,
          kind != :guide,
          callable <- [id | aliases],
          into: MapSet.new(),
          do: callable

    app_modules = MapSet.new(app.modules)

    # The SDK publishes stubs, including declarations whose actual usage docs live on the host.
    # Pair only public SDK identities. Do not expand to other host exports of those modules.
    host = host_pages(app, published, app_modules, sdk_ids)
    groups = declaration_groups(published ++ host)
    identities = Enum.map(groups, &identity!/1)
    selectors = local_selectors(published, app.root)

    entries =
      groups
      |> Enum.zip_with(identities, fn {_id, pages}, identity ->
        entry(pages, identity, selectors)
      end)
      |> link_module_pages()

    names =
      for %{source: "minga", origin: origin, kind: kind} <- published ++ host,
          kind != :guide,
          into: MapSet.new(),
          do: origin

    {:ok, digests} = Reference.module_digests(app.ebin, Enum.sort(names))

    payload = %{
      "format_version" => Reference.format_version(),
      "app_version" => version,
      "sdk_version" => sdk.version,
      "entries" => entries,
      "modules" => digests
    }

    bytes = JSON.encode!(payload)

    inventory = %{
      "format_version" => Reference.format_version(),
      "app_version" => version,
      "sdk_version" => sdk.version,
      "entries" => identities,
      "source_files" => source_files(app.root, sdk.root, published ++ host),
      "sha256" => Reference.digest(bytes)
    }

    case Reference.check(payload, version, digests, inventory) do
      :ok -> {bytes, JSON.encode!(inventory)}
      {:error, problem} -> raise ArgumentError, "incomplete Help reference: #{problem}"
    end
  end

  @spec source_files(Path.t(), Path.t(), [page()]) :: %{Path.t() => String.t()}
  defp source_files(root, sdk_root, pages) do
    paths = [
      Path.join(root, "mix.exs"),
      Path.join(sdk_root, "mix.exs") | Enum.map(pages, & &1.path)
    ]

    paths
    |> Enum.uniq()
    |> Map.new(fn path ->
      relative = Path.relative_to(path, root)
      {relative, path |> File.read!() |> Reference.digest()}
    end)
  end

  @spec public_pages(source()) :: [page()]
  defp public_pages(source) do
    guides = Enum.map(source.extras, &guide!(source, &1))
    Enum.flat_map(source.modules, &beam_pages(&1, source.name)) ++ guides
  end

  @spec host_pages(source(), [page()], MapSet.t(Path.t()), MapSet.t(String.t())) :: [page()]
  defp host_pages(app, published, app_modules, sdk_ids) do
    for %{source: "minga_sdk", kind: :module, origin: module} <- published,
        beam = Path.join(app.ebin, "Elixir.#{module}.beam"),
        not MapSet.member?(app_modules, beam),
        File.regular?(beam),
        page <- beam_pages(beam, "minga"),
        Enum.any?([page.id | page.aliases], &MapSet.member?(sdk_ids, &1)),
        do: page
  end

  @spec beam_pages(Path.t(), String.t()) :: [page()]
  defp beam_pages(path, source) do
    case Code.fetch_docs(path) do
      {:docs_v1, _, :elixir, "text/markdown", doc, metadata, definitions} when doc != :hidden ->
        beam = File.read!(path)
        {:ok, {module, [compile_info: compile]}} = :beam_lib.chunks(beam, [:compile_info])
        path = compile |> Keyword.fetch!(:source) |> to_string()
        origin = inspect(module)
        specs = fetch_types(beam, &Typespec.fetch_specs/1)
        callbacks = fetch_types(beam, &Typespec.fetch_callbacks/1)
        types = fetch_types(beam, &Typespec.fetch_types/1)
        module_page = page(origin, origin, :module, source, path, doc, metadata)

        for {{kind, name, arity} = key, _, signatures, docs, meta} <- definitions,
            kind in @kinds,
            docs != :hidden,
            reduce: [module_page] do
          pages ->
            id = symbol(origin, key)
            aliases = aliases(origin, key, meta)
            specs = definition_specs(kind, name, arity, length(aliases), specs, callbacks, types)
            page = page(id, origin, kind, source, path, docs, meta)
            signatures = Enum.map(signatures, &"#{origin}.#{&1}")
            [%{page | aliases: aliases, signatures: signatures, specs: specs} | pages]
        end

      {:docs_v1, _, _, _, :hidden, _, _} ->
        []

      {:error, :chunk_not_found} ->
        []

      other ->
        raise ArgumentError, "cannot read documentation for #{path}: #{inspect(other, limit: 4)}"
    end
  end

  @spec fetch_types(binary(), (binary() -> {:ok, list()} | :error)) :: list()
  defp fetch_types(beam, fetch) do
    case fetch.(beam) do
      {:ok, values} -> values
      :error -> []
    end
  end

  @spec definition_specs(
          kind(),
          atom(),
          non_neg_integer(),
          non_neg_integer(),
          list(),
          list(),
          list()
        ) :: [String.t()]
  defp definition_specs(kind, name, arity, defaults, specs, _callbacks, _types)
       when kind in @callable_kinds do
    name = if kind == :macro, do: {:macro, name}, else: name
    Enum.flat_map(arity..(arity - defaults)//-1, &Docs.format_matching_specs(specs, name, &1))
  end

  defp definition_specs(kind, name, arity, _defaults, _specs, callbacks, _types)
       when kind in [:callback, :macrocallback] do
    macro? = kind == :macrocallback
    lookup = if macro?, do: {:macro, name}, else: name
    prefix = if macro?, do: "@macrocallback ", else: "@callback "

    Enum.map(Docs.format_matching_specs(callbacks, lookup, arity), fn "@spec " <> spec ->
      prefix <> spec
    end)
  end

  defp definition_specs(:type, name, arity, _defaults, _specs, _callbacks, types) do
    for {visibility, {^name, _, args} = spec} <- types,
        visibility in [:type, :opaque, :nominal],
        length(args) == arity do
      quoted = Typespec.type_to_quoted(spec)
      quoted = if visibility == :opaque, do: elem(quoted, 2) |> hd(), else: quoted
      "@#{visibility} #{Macro.to_string(quoted)}"
    end
  end

  @spec aliases(String.t(), {kind(), atom(), non_neg_integer()}, map()) :: [String.t()]
  defp aliases(origin, {kind, name, arity}, metadata) when kind in @callable_kinds do
    defaults = Map.get(metadata, :defaults, 0)
    for value <- (arity - defaults)..(arity - 1)//1, do: symbol(origin, {kind, name, value})
  end

  defp aliases(_origin, _key, _metadata), do: []

  @spec symbol(String.t(), {kind(), atom(), non_neg_integer()}) :: String.t()
  defp symbol(origin, {kind, name, arity}) do
    prefix =
      case kind do
        :type -> "t:"
        kind when kind in [:callback, :macrocallback] -> "c:"
        _callable -> ""
      end

    "#{prefix}#{origin}.#{name}/#{arity}"
  end

  @spec guide!(source(), Path.t() | {Path.t(), keyword()}) :: page()
  defp guide!(source, {file, options}) do
    path = Path.expand(file, source.root)

    slug =
      Keyword.get_lazy(options, :filename, fn ->
        file
        |> Path.basename(Path.extname(file))
        |> String.replace(~r/&#\d+;|&[A-Za-z0-9]+;/, "")
        |> String.replace(~r/\W+/u, "-")
        |> String.trim("-")
        |> String.downcase()
      end)

    id = "guide:#{source.name}/#{slug}"
    markdown = File.read!(path)
    title = Keyword.get_lazy(options, :title, fn -> heading(markdown, slug) end)
    page(id, source.name, :guide, source.name, path, %{"en" => markdown}, %{title: title})
  end

  defp guide!(source, file), do: guide!(source, {file, []})

  @spec heading(String.t(), String.t()) :: String.t()
  defp heading(markdown, fallback) do
    case Regex.run(~r/^# (.+)$/m, markdown, capture: :all_but_first) do
      [title] -> title
      nil -> fallback
    end
  end

  @spec page(String.t(), String.t(), kind(), String.t(), Path.t(), term(), map()) :: page()
  defp page(id, origin, kind, source, path, docs, metadata) do
    %{
      id: id,
      origin: origin,
      kind: kind,
      source: source,
      path: path,
      docs: if(is_map(docs), do: Map.get(docs, "en", ""), else: ""),
      aliases: [],
      signatures: [],
      specs: [],
      metadata: metadata
    }
  end

  @spec declaration_groups([page()]) :: [{String.t(), [page()]}]
  defp declaration_groups(pages) do
    host_aliases =
      Map.new(
        for %{source: "minga", id: id, aliases: aliases} <- pages,
            alias_id <- aliases,
            do: {alias_id, id}
      )

    # An SDK can publish a callable as its own declaration where the host implements it with a default argument.
    # Keep the host's canonical ID and attach the SDK's narrower declaration to that page.
    pages
    |> Enum.group_by(fn
      %{source: "minga_sdk", id: id} -> Map.get(host_aliases, id, id)
      page -> page.id
    end)
    |> Enum.sort()
  end

  @spec identity!({String.t(), [page()]}) :: map()
  defp identity!({id, pages}) do
    kinds = Enum.uniq_by(pages, & &1.kind)
    sources = Enum.map(pages, & &1.source)

    unless match?([_], kinds) and length(sources) == length(Enum.uniq(sources)) do
      raise ArgumentError, "conflicting public Help declarations for #{id}: #{inspect(sources)}"
    end

    %{kind: kind} = hd(kinds)

    %{
      "id" => id,
      "kind" => Atom.to_string(kind),
      "aliases" =>
        pages
        |> Enum.flat_map(&[&1.id | &1.aliases])
        |> Enum.reject(&(&1 == id))
        |> Enum.uniq()
        |> Enum.sort(),
      "sources" => Enum.sort(sources)
    }
  end

  @spec entry([page()], map(), map()) :: Reference.entry()
  defp entry(pages, identity, links) do
    [primary | others] = Enum.sort_by(pages, & &1.source)
    metadata = primary.metadata
    markdown = markdown(primary, links)
    context = support(pages)
    documentation = if Enum.any?(pages, &(&1.docs != "")), do: "available", else: "missing"
    summary = summary(primary, others)

    Map.merge(identity, %{
      "context" => context,
      "origin" => primary.origin,
      "title" => Map.get(metadata, :title, primary.id),
      "summary" => summary,
      "markdown" => Enum.reduce(others, markdown, &append_declaration(&1, primary, &2, links)),
      "signature" => primary.signatures,
      "spec" => primary.specs,
      "documentation" => documentation,
      "examples" => examples!(primary.docs, Map.get(metadata, :minga_examples, [])),
      "search_phrases" => Map.get(metadata, :minga_search, []),
      "search_shorthand" => Map.get(metadata, :minga_search_shorthand, [])
    })
    |> add_prerequisite(context)
    |> pack_guide()
  end

  @spec link_module_pages([Reference.entry()]) :: [Reference.entry()]
  defp link_module_pages(entries) do
    operations =
      entries
      |> Enum.filter(&(&1["kind"] in @callable_entry_kinds and &1["context"] != "reference"))
      |> Enum.group_by(& &1["origin"])

    Enum.map(entries, fn
      %{"kind" => "module", "id" => id} = entry ->
        link_module_page(entry, Map.get(operations, id, []))

      entry ->
        entry
    end)
  end

  @spec link_module_page(Reference.entry(), [Reference.entry()]) :: Reference.entry()
  defp link_module_page(entry, []), do: entry

  defp link_module_page(%{"markdown" => markdown} = entry, operations) do
    existing = MapSet.new(guide_links(markdown), &elem(&1, 0))

    guides =
      operations
      |> Enum.flat_map(&guide_links(&1["markdown"]))
      |> Enum.uniq_by(&elem(&1, 0))
      |> Enum.reject(&MapSet.member?(existing, elem(&1, 0)))
      |> Enum.map(fn {target, label} -> "- #{label}(#{target})" end)

    links = for %{"id" => id} <- operations, do: "- [`#{id}`](help:#{id})"

    body =
      [
        String.trim_trailing(markdown),
        link_section("Related guides", guides),
        link_section("Supported operations", links)
      ]
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n\n")

    %{entry | "markdown" => body}
  end

  @spec guide_links(String.t()) :: [{String.t(), String.t()}]
  defp guide_links(markdown) do
    for [label, "help:guide:" <> _ = target, anchor] <-
          Regex.scan(@markdown_tokens, markdown, capture: ["label", "destination", "anchor"]),
        do: {target <> anchor, label}
  end

  @spec link_section(String.t(), [String.t()]) :: String.t()
  defp link_section(_heading, []), do: ""
  defp link_section(heading, links), do: "## #{heading}\n\n" <> Enum.join(links, "\n")

  @spec pack_guide(Reference.entry()) :: Reference.entry()
  defp pack_guide(%{"kind" => "guide", "markdown" => markdown} = entry) do
    # The search index needs only guide headings until someone opens a page.
    entry
    |> Map.replace!("markdown", "")
    |> Map.put("guide_headings", Index.guide_headings(markdown))
    |> Map.put("guide_body", Guide.encode!(markdown))
  end

  defp pack_guide(entry), do: entry

  @spec summary(page(), [page()]) :: String.t()
  defp summary(primary, others) do
    primary.metadata[:title] ||
      Enum.find_value([primary | others], primary.id, fn page ->
        page.docs
        |> String.split("\n", trim: true)
        |> Enum.find(&(String.trim(&1) != ""))
        |> then(&if(&1, do: String.trim(&1)))
      end)
  end

  @spec support([page()]) :: String.t()
  defp support(pages) do
    explicit = Enum.find_value(pages, & &1.metadata[:minga_help])
    sdk_callable? = Enum.any?(pages, &(&1.source == "minga_sdk" and &1.kind in @callable_kinds))
    runtime? = Enum.any?(pages, &(&1.source == "minga"))

    cond do
      explicit in [:config, :extension, :command] -> Atom.to_string(explicit)
      sdk_callable? and runtime? -> "extension"
      true -> "reference"
    end
  end

  @spec add_prerequisite(Reference.entry(), String.t()) :: Reference.entry()
  defp add_prerequisite(entry, "extension"),
    do: Map.put(entry, "prerequisite", Reference.extension_prerequisite())

  defp add_prerequisite(entry, _context), do: entry

  @spec append_declaration(page(), page(), String.t(), map()) :: String.t()
  defp append_declaration(sdk, host, markdown, links) do
    sdk_doc = markdown(sdk, links)
    host_doc = markdown(host, links)

    differing =
      sdk.id != host.id or sdk.signatures != host.signatures or sdk.specs != host.specs or
        sdk.aliases != host.aliases

    prose = if sdk_doc != host_doc and sdk_doc != "", do: "\n\n" <> sdk_doc, else: ""

    declaration =
      if differing,
        do:
          "\n\nThe SDK declaration differs from the Minga declaration.\n\n```elixir\n" <>
            Enum.join(sdk.signatures ++ sdk.specs, "\n") <> "\n```",
        else: ""

    if prose == "" and declaration == "",
      do: markdown,
      else: markdown <> "\n\n## SDK reference" <> declaration <> prose
  end

  @spec markdown(page(), map()) :: String.t()
  defp markdown(page, links) do
    body =
      Regex.replace(@markdown_tokens, page.docs, fn original,
                                                    _ticks,
                                                    _tildes,
                                                    label,
                                                    target,
                                                    anchor,
                                                    _span,
                                                    ref ->
        cond do
          label != "" -> markdown_link(original, label, target, anchor, page, links)
          ref != "" -> inline_link(original, ref, page, links)
          true -> original
        end
      end)

    case page.metadata[:deprecated] do
      message when is_binary(message) -> "Deprecated: #{message}\n\n" <> body
      _ -> body
    end
  end

  @spec markdown_link(String.t(), String.t(), String.t(), String.t(), page(), map()) ::
          String.t()
  defp markdown_link(original, _label, "", "", _page, _links), do: original

  defp markdown_link(original, label, "`" <> ref, anchor, page, links) do
    case exdoc_id(String.trim_trailing(ref <> anchor, "`"), page, links) do
      nil -> original
      id -> "#{label}(help:#{id})"
    end
  end

  defp markdown_link(original, label, target, anchor, page, links) do
    case link_id(target, page, links) do
      nil -> original
      id -> "#{label}(help:#{link_target(id, anchor, links.ids)})"
    end
  end

  @spec inline_link(String.t(), String.t(), page(), map()) :: String.t()
  defp inline_link(original, ref, page, links) do
    case exdoc_id(ref, page, links) do
      nil -> original
      id -> "[#{original}](help:#{id})"
    end
  end

  @spec exdoc_id(String.t(), page(), map()) :: String.t() | nil
  defp exdoc_id("e:" <> rest, _page, links) do
    with [project, selector] <- String.split(rest, ":", parts: 2),
         {file, anchor} = split_anchor(selector),
         id when is_binary(id) <-
           Map.get(links.published, {project, Path.rootname(file) <> ".html"}) do
      link_target(id, anchor, links.ids)
    else
      _ -> nil
    end
  end

  defp exdoc_id(ref, page, links) do
    {selector, anchor} = ref |> String.replace_prefix("m:", "") |> split_anchor()

    cond do
      MapSet.member?(links.ids, selector) -> link_target(selector, anchor, links.ids)
      page.kind == :guide -> nil
      true -> local_reference(selector, anchor, page.origin, links.ids)
    end
  end

  @spec split_anchor(String.t()) :: {String.t(), String.t()}
  defp split_anchor(target) do
    case String.split(target, "#", parts: 2) do
      [file, anchor] -> {file, "#" <> anchor}
      [file] -> {file, ""}
    end
  end

  @spec local_reference(String.t(), String.t(), String.t(), MapSet.t(String.t())) ::
          String.t() | nil
  defp local_reference(selector, anchor, origin, ids) do
    id = qualify_reference(selector, origin)
    if MapSet.member?(ids, id), do: link_target(id, anchor, ids)
  end

  @spec qualify_reference(String.t(), String.t()) :: String.t()
  defp qualify_reference(<<kind, ?:, name::binary>>, origin) when kind in [?c, ?t],
    do: <<kind, ?:, origin::binary, ?., name::binary>>

  defp qualify_reference(name, origin), do: "#{origin}.#{name}"

  @spec link_id(String.t(), page(), map()) :: String.t() | nil
  defp link_id("https://hexdocs.pm/" <> rest, _page, %{published: published}) do
    case String.split(String.trim_trailing(rest, "/"), "/") do
      ["minga"] -> Map.get(published, {"minga", "reference.html"})
      ["minga_sdk"] -> Map.get(published, {"minga_sdk", "readme.html"})
      [project, file] -> Map.get(published, {project, file})
      _other -> nil
    end
  end

  defp link_id("https://github.com/getminga/minga/blob/main/" <> path, _page, links),
    do: Map.get(links.paths, Path.join(links.root, path))

  defp link_id("", page, _links), do: page.id

  defp link_id(target, page, links) do
    Map.get(links.paths, Path.expand(target, Path.dirname(page.path))) ||
      Map.get(links.published, {page.source, target})
  end

  @spec link_target(String.t(), String.t(), MapSet.t(String.t())) :: String.t()
  defp link_target(id, "#" <> anchor, ids) do
    anchor = URI.decode(anchor)

    symbol =
      case anchor do
        "c:" <> callback -> "c:#{id}.#{callback}"
        "t:" <> type -> "t:#{id}.#{type}"
        callable -> "#{id}.#{callable}"
      end

    if MapSet.member?(ids, symbol), do: symbol, else: "#{id}##{anchor}"
  end

  defp link_target(id, "", _ids), do: id

  @spec local_selectors([page()], Path.t()) :: map()
  defp local_selectors(pages, root) do
    paths = Map.new(for %{kind: :guide, path: path, id: id} <- pages, do: {path, id})

    published =
      Map.new(
        for %{kind: kind, source: source, id: id} <- pages, kind in [:module, :guide] do
          slug = if kind == :guide, do: id |> String.split("/", parts: 2) |> List.last(), else: id
          {{source, slug <> ".html"}, id}
        end
      )

    ids =
      Enum.reduce(pages, MapSet.new(), fn page, ids ->
        Enum.reduce(page.aliases, MapSet.put(ids, page.id), &MapSet.put(&2, &1))
      end)

    %{paths: paths, published: published, ids: ids, root: root}
  end

  @spec examples!(String.t(), [{atom(), String.t()}]) :: %{String.t() => String.t()}
  defp examples!(markdown, examples) do
    Map.new(examples, fn {name, heading} ->
      pattern = ~r/^## #{Regex.escape(heading)}\s*\n\s*```elixir\n(.*?)^```/ms

      case Regex.run(pattern, markdown, capture: :all_but_first) do
        [source] -> {Atom.to_string(name), source}
        _missing -> raise ArgumentError, "missing Help example #{name} under #{heading}"
      end
    end)
  end
end
