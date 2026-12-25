defmodule MingaGitExtended.DiffView do
  @moduledoc """
  Extension-owned semantic diff views rendered through `MingaEditor.Extension.VirtualBuffer`, `Minga.Core.Diff`, and `Minga.Core.DiffView`.

  Stores immutable snapshot metadata on each virtual buffer so hunk navigation, layout toggling, staging, and reverting operate on the exact displayed texts and reject stale sources.
  """

  alias Minga.Buffer
  alias Minga.Core.Diff
  alias Minga.Core.DiffView, as: CoreDiffView
  alias MingaEditor.Extension.EditorAPI
  alias MingaEditor.Extension.VirtualBuffer
  alias MingaEditor.Extension.VirtualBuffer.Decoration
  alias MingaEditor.Extension.VirtualBuffer.Spec

  @type section :: :unstaged | :staged | :conflict
  @type layout :: :unified | :side_by_side
  @type contents :: {binary() | nil, binary() | nil}

  @type origin :: %{
          git_root: String.t(),
          rel_path: String.t(),
          section: section(),
          source_buffer: pid() | nil
        }

  @type hunk :: %{
          index: pos_integer(),
          total: pos_integer(),
          change: Diff.hunk()
        }

  @type target :: %{
          origin: origin(),
          layout: layout(),
          contents: contents(),
          source_version: non_neg_integer() | nil,
          hunk: hunk() | nil
        }

  @typep span :: {non_neg_integer(), non_neg_integer(), Diff.hunk()}
  @typep meta :: %{
           origin: origin(),
           expected_target: String.t() | :error,
           layout: layout(),
           pane_width: pos_integer(),
           contents: contents(),
           base_lines: [String.t()],
           current_lines: [String.t()],
           changes: [Diff.hunk()],
           spans: tuple(),
           source_version: non_neg_integer() | nil
         }

  @type state :: EditorAPI.state()
  @type change_result :: {:ok, state()} | {:error, term()}
  @type target_result :: nil | {:ok, target()} | {:error, {:stale_source, target()}}
  @typep cursor :: {non_neg_integer(), non_neg_integer()}

  @max_symlink_depth 40

  @doc "Opens and activates a unified diff view for exact base and revised texts."
  @spec open(state(), origin(), contents()) :: change_result()
  def open(state, %{} = origin, {base, current} = contents)
      when (is_binary(base) or is_nil(base)) and (is_binary(current) or is_nil(current)) do
    expected_target = expected_source_target(origin)

    with {:ok, version} <- admit_source(origin, expected_target, current) do
      {meta, text, decorations} =
        build(origin, expected_target, contents, version, :unified, pane_width(state))

      spec = build_spec(origin, text, decorations, meta, nil)

      case VirtualBuffer.open(state, spec) do
        {:ok, updated, _pid} -> {:ok, updated}
        {:error, _reason} = error -> error
      end
    end
  end

  @doc "Replaces the snapshots in an open diff view, preserving its layout and cursor."
  @spec replace(state(), pid(), section(), contents()) :: change_result()
  def replace(state, diff_buffer, section, {base, current} = contents)
      when is_pid(diff_buffer) and section in [:unstaged, :staged, :conflict] and
             (is_binary(base) or is_nil(base)) and (is_binary(current) or is_nil(current)) do
    with {:ok, meta} <- fetch_meta(state, diff_buffer),
         {:ok, cursor} <- diff_cursor(diff_buffer),
         origin = %{meta.origin | section: section},
         {:ok, version} <- admit_source(origin, meta.expected_target, current) do
      replace_snapshot(state, diff_buffer, meta, origin, contents, version, cursor)
    end
  end

  @doc "Reprojects a diff view between unified and side-by-side layouts."
  @spec set_layout(state(), pid(), layout()) :: change_result()
  def set_layout(state, diff_buffer, layout)
      when is_pid(diff_buffer) and layout in [:unified, :side_by_side] do
    with {:ok, meta} <- fetch_meta(state, diff_buffer),
         :ok <- supported_layout(state, layout),
         {:ok, cursor} <- diff_cursor(diff_buffer) do
      width = pane_width(state)

      if meta.layout == layout and (layout == :unified or meta.pane_width == width) do
        {:ok, state}
      else
        {projected, text, decorations} = project(meta, layout, width)
        next_cursor = reproject_cursor(meta.spans, projected.spans, cursor)
        update_buffer(state, diff_buffer, projected, text, decorations, next_cursor)
      end
    end
  end

  @doc "Returns the target and hunk at the diff buffer cursor, or nil for non-diff buffers."
  @spec target(state(), pid() | nil) :: target_result()
  def target(state, diff_buffer) when is_pid(diff_buffer) do
    with {:ok, meta} <- fetch_meta(state, diff_buffer),
         {:ok, {row, _col}} <- diff_cursor(diff_buffer) do
      if source_current?(meta) do
        {:ok, to_target(meta, row)}
      else
        {:error, {:stale_source, to_target(meta, nil)}}
      end
    else
      {:error, _reason} -> nil
    end
  end

  def target(_state, _diff_buffer), do: nil

  @doc "Moves the diff view cursor to the next or previous hunk without wrapping."
  @spec navigate(state(), pid(), :next | :previous) :: change_result()
  def navigate(state, diff_buffer, direction)
      when is_pid(diff_buffer) and direction in [:next, :previous] do
    with {:ok, meta} <- fetch_meta(state, diff_buffer),
         {:ok, {row, _col}} <- diff_cursor(diff_buffer) do
      case destination(meta.spans, row, direction) do
        nil -> {:error, :no_hunk}
        row_index -> move_cursor(state, diff_buffer, row_index)
      end
    end
  end

  @spec replace_snapshot(
          state(),
          pid(),
          meta(),
          origin(),
          contents(),
          non_neg_integer() | nil,
          cursor()
        ) :: change_result()
  defp replace_snapshot(state, diff_buffer, meta, origin, contents, version, cursor) do
    width = pane_width(state)

    if meta.origin.section == origin.section and meta.contents == contents and
         (meta.layout == :unified or meta.pane_width == width) do
      if meta.source_version == version do
        {:ok, state}
      else
        updated_meta = %{meta | source_version: version}

        case VirtualBuffer.update(state, diff_buffer, meta: updated_meta) do
          {:ok, updated, _pid} -> {:ok, updated}
          {:error, _reason} = error -> error
        end
      end
    else
      {updated_meta, text, decorations} =
        build(origin, meta.expected_target, contents, version, meta.layout, width)

      if meta.origin.section != origin.section do
        switch_section(state, diff_buffer, updated_meta, text, decorations, cursor)
      else
        update_buffer(state, diff_buffer, updated_meta, text, decorations, cursor)
      end
    end
  end

  @spec switch_section(state(), pid(), meta(), String.t(), [Decoration.t()], cursor()) ::
          change_result()
  defp switch_section(state, old_buffer, meta, text, decorations, cursor) do
    spec = build_spec(meta.origin, text, decorations, meta, cursor)

    with {:ok, installed, _new_pid} <- VirtualBuffer.open(state, spec) do
      case VirtualBuffer.close(installed, old_buffer) do
        {:ok, closed} -> {:ok, closed}
        {:error, :not_found} -> {:ok, installed}
        {:error, _reason} = error -> error
      end
    end
  end

  @spec update_buffer(state(), pid(), meta(), String.t(), [Decoration.t()], cursor()) ::
          change_result()
  defp update_buffer(state, diff_buffer, meta, text, decorations, cursor) do
    spec = build_spec(meta.origin, text, decorations, meta, cursor)

    case VirtualBuffer.update(state, diff_buffer, spec) do
      {:ok, updated, _pid} -> {:ok, updated}
      {:error, _reason} = error -> error
    end
  end

  @spec build_spec(origin(), String.t(), [Decoration.t()], meta(), cursor() | nil) :: Spec.t()
  defp build_spec(origin, text, decorations, meta, cursor) do
    filename = Path.basename(origin.rel_path)

    %Spec{
      key: buffer_key(origin),
      title: "#{filename} [diff:#{origin.section}]",
      content: text,
      filename_hint: filename,
      decorations: decorations,
      cursor: cursor,
      activate?: true,
      meta: meta
    }
  end

  @spec buffer_key(origin()) :: term()
  defp buffer_key(origin) do
    {:diff_view, origin.git_root, origin.rel_path, origin.section, origin.source_buffer}
  end

  @spec build(
          origin(),
          String.t() | :error,
          contents(),
          non_neg_integer() | nil,
          layout(),
          pos_integer()
        ) :: {meta(), String.t(), [Decoration.t()]}
  defp build(origin, expected_target, {base, current} = contents, version, layout, width) do
    base_lines = split_lines(base || "")
    current_lines = split_lines(current || "")
    changes = Diff.diff_lines(base_lines, current_lines)

    base_meta = %{
      origin: origin,
      expected_target: expected_target,
      layout: layout,
      pane_width: width,
      contents: contents,
      base_lines: base_lines,
      current_lines: current_lines,
      changes: changes,
      spans: {},
      source_version: version
    }

    project(base_meta, layout, width)
  end

  @spec project(meta(), layout(), pos_integer()) :: {meta(), String.t(), [Decoration.t()]}
  defp project(meta, layout, width) do
    result =
      case layout do
        :unified ->
          CoreDiffView.build_from_hunks(meta.base_lines, meta.current_lines, meta.changes)

        :side_by_side ->
          CoreDiffView.build_side_by_side_from_hunks(
            meta.base_lines,
            meta.current_lines,
            meta.changes,
            width
          )
      end

    spans = index_spans(result.line_metadata, result.hunk_lines, meta.changes, 0, nil, [])
    decorations = compile_decorations(result.line_metadata)

    projected = %{
      meta
      | layout: layout,
        pane_width: width,
        spans: spans
    }

    {projected, result.text, decorations}
  end

  @spec compile_decorations([CoreDiffView.line_meta()]) :: [Decoration.t()]
  defp compile_decorations(line_metadata) do
    line_metadata
    |> Enum.with_index()
    |> Enum.flat_map(fn {line_meta, row} -> line_decorations(line_meta, row) end)
  end

  @spec line_decorations(CoreDiffView.line_meta(), non_neg_integer()) :: [Decoration.t()]
  defp line_decorations(
         %{left_type: left, right_type: right, left_width: width} = meta,
         row
       ) do
    pane_decorations(left, row, 0, width, meta[:left_word_changes]) ++
      pane_decorations(right, row, width + 3, 9999, meta[:right_word_changes])
  end

  defp line_decorations(%{type: type, word_changes: words}, row) do
    pane_decorations(type, row, 0, 9999, words)
  end

  @spec pane_decorations(
          CoreDiffView.line_type() | CoreDiffView.pane_line_type(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          [Diff.char_range()] | nil
        ) :: [Decoration.t()]
  defp pane_decorations(type, row, first, last, words) when type in [:added, :removed] do
    {base_role, word_role} =
      case type do
        :added -> {:diff_added, :diff_added_word}
        :removed -> {:diff_removed, :diff_removed_word}
      end

    base = Decoration.highlight({row, first}, {row, last}, base_role, group: :diff, priority: 1)

    word_highlights =
      Enum.map(words || [], fn {from, to} ->
        Decoration.highlight(
          {row, first + from},
          {row, first + to},
          word_role,
          group: :diff_word,
          priority: 2
        )
      end)

    [base | word_highlights]
  end

  defp pane_decorations(:fold, row, first, last, _words) do
    [Decoration.highlight({row, first}, {row, last}, :fold, group: :diff, priority: 1)]
  end

  defp pane_decorations(_type, _row, _first, _last, _words), do: []

  @spec split_lines(String.t()) :: [String.t()]
  defp split_lines(""), do: []
  defp split_lines(text), do: String.split(text, "\n")

  @spec index_spans(
          [CoreDiffView.line_meta()],
          [non_neg_integer()],
          [Diff.hunk()],
          non_neg_integer(),
          non_neg_integer() | nil,
          [span()]
        ) :: tuple()
  defp index_spans(_lines, [], [], _row, _start, spans) do
    spans |> Enum.reverse() |> List.to_tuple()
  end

  defp index_spans([_line | lines], [row | ends], [change | changes], row, start, spans) do
    index_spans(lines, ends, changes, row + 1, nil, [{start || row, row, change} | spans])
  end

  defp index_spans([line | lines], ends, changes, row, start, spans) do
    start = if line.type in [:added, :removed], do: start || row, else: start
    index_spans(lines, ends, changes, row + 1, start, spans)
  end

  @spec to_target(meta(), non_neg_integer() | nil) :: target()
  defp to_target(meta, row) do
    %{
      origin: meta.origin,
      layout: meta.layout,
      contents: meta.contents,
      source_version: meta.source_version,
      hunk: hunk_at(meta.spans, row)
    }
  end

  @spec hunk_at(tuple(), non_neg_integer() | nil) :: hunk() | nil
  defp hunk_at(_spans, nil), do: nil

  defp hunk_at(spans, row) do
    case span_at(spans, row) do
      {index, {_first, _last, change}} ->
        %{index: index + 1, total: tuple_size(spans), change: change}

      nil ->
        nil
    end
  end

  @spec destination(tuple(), non_neg_integer(), :next | :previous) :: non_neg_integer() | nil
  defp destination(spans, row, :next) do
    spans |> first_after(row, 0, tuple_size(spans)) |> start_at(spans)
  end

  defp destination(spans, row, :previous) do
    index = first_after(spans, row - 1, 0, tuple_size(spans)) - 1
    start_at(index, spans)
  end

  @spec reproject_cursor(tuple(), tuple(), cursor()) :: cursor()
  defp reproject_cursor(old_spans, new_spans, {row, _col} = cursor) do
    case span_at(old_spans, row) do
      {index, {_first, _last, _change}} ->
        {first, _last, _change} = elem(new_spans, index)
        {first, 0}

      nil ->
        cursor
    end
  end

  @spec span_at(tuple(), non_neg_integer()) :: {non_neg_integer(), span()} | nil
  defp span_at(spans, row) do
    total = tuple_size(spans)
    index = last_at_or_after(spans, row, 0, total)

    if index < total do
      {first, _last, _change} = span = elem(spans, index)
      if first <= row, do: {index, span}
    end
  end

  @spec start_at(integer(), tuple()) :: non_neg_integer() | nil
  defp start_at(index, spans) when index >= 0 and index < tuple_size(spans) do
    {first, _last, _change} = elem(spans, index)
    first
  end

  defp start_at(_index, _spans), do: nil

  @spec first_after(tuple(), integer(), non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  defp first_after(_spans, _row, low, low), do: low

  defp first_after(spans, row, low, high) do
    mid = div(low + high, 2)
    {first, _last, _change} = elem(spans, mid)

    if first > row,
      do: first_after(spans, row, low, mid),
      else: first_after(spans, row, mid + 1, high)
  end

  @spec last_at_or_after(tuple(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          non_neg_integer()
  defp last_at_or_after(_spans, _row, low, low), do: low

  defp last_at_or_after(spans, row, low, high) do
    mid = div(low + high, 2)
    {_first, last, _change} = elem(spans, mid)

    if last >= row,
      do: last_at_or_after(spans, row, low, mid),
      else: last_at_or_after(spans, row, mid + 1, high)
  end

  @spec fetch_meta(state(), pid()) :: {:ok, meta()} | {:error, :not_diff_view}
  defp fetch_meta(state, diff_buffer) do
    case VirtualBuffer.get_meta(state, diff_buffer) do
      {:ok, %{origin: _, contents: _, spans: _} = meta} -> {:ok, meta}
      _other -> {:error, :not_diff_view}
    end
  end

  @spec admit_source(origin(), String.t() | :error, binary() | nil) ::
          {:ok, non_neg_integer() | nil} | {:error, :stale_source}
  defp admit_source(%{source_buffer: nil}, _expected_target, _current), do: {:ok, nil}

  defp admit_source(%{source_buffer: source, section: :staged}, expected_target, _current) do
    with {:ok, path, _version} <- source_identity(source),
         :ok <- match_source_path(expected_target, path) do
      {:ok, nil}
    end
  end

  defp admit_source(%{source_buffer: source}, expected_target, current) do
    with {:ok, path, ^current, version} <- source_text(source),
         :ok <- match_source_path(expected_target, path) do
      {:ok, version}
    else
      _stale -> {:error, :stale_source}
    end
  end

  @spec source_current?(meta()) :: boolean()
  defp source_current?(%{origin: %{source_buffer: nil}}), do: true

  defp source_current?(%{
         origin: %{source_buffer: source},
         expected_target: expected_target,
         source_version: expected_version
       }) do
    case source_identity(source) do
      {:ok, path, version} when is_nil(expected_version) or version == expected_version ->
        match_source_path(expected_target, path) == :ok

      _stale ->
        false
    end
  end

  @spec expected_source_target(origin()) :: String.t() | :error
  defp expected_source_target(origin) do
    origin.rel_path
    |> Path.expand(origin.git_root)
    |> real_target()
  end

  @spec match_source_path(String.t() | :error, String.t()) :: :ok | {:error, :stale_source}
  defp match_source_path(expected_target, path) when is_binary(expected_target) do
    if real_target(path) == expected_target,
      do: :ok,
      else: {:error, :stale_source}
  end

  defp match_source_path(_expected_target, _path), do: {:error, :stale_source}

  @spec real_target(String.t()) :: String.t() | :error
  defp real_target(path) do
    resolve_path(Path.expand(path), 0)
  end

  @spec resolve_path(String.t(), non_neg_integer()) :: String.t() | :error
  defp resolve_path(_path, depth) when depth >= @max_symlink_depth, do: :error

  defp resolve_path(path, depth) do
    path
    |> Path.split()
    |> resolve_components([], depth)
  end

  @spec resolve_components([String.t()], [String.t()], non_neg_integer()) :: String.t() | :error
  defp resolve_components([], acc, _depth), do: Path.join(Enum.reverse(acc))

  defp resolve_components([part | rest], acc, depth) do
    current =
      case acc do
        [] -> part
        _ -> Path.join(Enum.reverse([part | acc]))
      end

    case File.lstat(current) do
      {:ok, %File.Stat{type: :symlink}} ->
        case File.read_link(current) do
          {:ok, target} ->
            expanded =
              case Path.type(target) do
                :absolute -> target
                _relative -> Path.expand(target, Path.dirname(current))
              end

            next = if rest == [], do: expanded, else: Path.join([expanded | rest])
            resolve_path(Path.expand(next), depth + 1)

          {:error, _reason} ->
            :error
        end

      _other ->
        resolve_components(rest, [part | acc], depth)
    end
  end

  @spec source_identity(pid()) :: {:ok, String.t(), non_neg_integer()} | {:error, :stale_source}
  defp source_identity(source) do
    case Buffer.file_path(source) do
      path when is_binary(path) ->
        {_text, version} = Buffer.content_with_version(source)
        {:ok, path, version}

      nil ->
        {:error, :stale_source}
    end
  catch
    :exit, _reason -> {:error, :stale_source}
  end

  @spec source_text(pid()) ::
          {:ok, String.t(), String.t(), non_neg_integer()} | {:error, :stale_source}
  defp source_text(source) do
    {text, version} = Buffer.content_with_version(source)

    case source_identity(source) do
      {:ok, path, ^version} -> {:ok, path, text, version}
      _stale -> {:error, :stale_source}
    end
  catch
    :exit, _reason -> {:error, :stale_source}
  end

  @spec diff_cursor(pid()) :: {:ok, cursor()} | {:error, :closed_diff_view}
  defp diff_cursor(diff_buffer) do
    {:ok, Buffer.cursor(diff_buffer)}
  catch
    :exit, _reason -> {:error, :closed_diff_view}
  end

  @spec move_cursor(state(), pid(), non_neg_integer()) :: change_result()
  defp move_cursor(state, diff_buffer, row) do
    :ok = Buffer.move_to(diff_buffer, {row, 0})
    {:ok, state}
  catch
    :exit, _reason -> {:error, :closed_diff_view}
  end

  @spec supported_layout(state(), layout()) :: :ok | {:error, :unsupported_layout}
  defp supported_layout(_state, :unified), do: :ok

  defp supported_layout(state, :side_by_side) do
    if EditorAPI.gui?(state), do: :ok, else: {:error, :unsupported_layout}
  end

  @spec pane_width(state()) :: pos_integer()
  defp pane_width(state) do
    cols = EditorAPI.viewport_cols(state)
    if cols > 20, do: max(div(cols - 5, 2), 20), else: 80
  end
end
