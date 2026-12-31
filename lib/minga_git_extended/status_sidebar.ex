defmodule MingaGitExtended.StatusSidebar do
  @moduledoc """
  Generic left-rail sidebar contribution for Git status backed by `MingaEditor.Extension.Sidebar` and `Snapshot`.

  Owns registration, visibility/focus toggling, snapshot construction, badge updates, and `surface_action` handling for the extension's `"source_control"` sidebar. All Git reads and mutations run off the editor process via a single `MingaEditor.Extension.AsyncJob` key (`:status_sidebar`) guarded by a monotonic target token.
  """

  @behaviour MingaEditor.Extension.AsyncJob.Handler

  alias Minga.Git
  alias Minga.Git.StatusEntry
  alias MingaEditor.Extension.AsyncJob
  alias MingaEditor.Extension.EditorAPI
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Extension.Sidebar.Snapshot
  alias MingaGitExtended.DiffActions
  alias MingaGitExtended.UI.Prompt.GitCommit

  @source {:extension, :minga_git_extended}
  @sidebar_id "source_control"
  @semantic_kind "source_control"
  @display_name "Git Status"
  @description "Repository changes"
  @priority 20
  @preferred_width 30
  @icon "point.3.filled.connected.trianglepath.dotted"
  @job_key :status_sidebar
  @cache_key {__MODULE__, :cache}

  @type section :: :conflict | :staged | :unstaged | :untracked
  @type commit_target :: {:ok, String.t(), String.t() | nil} | :not_git | :pending
  @type origin_target :: {String.t() | nil, String.t() | nil}
  @type command_result :: EditorAPI.state() | {:schedule, EditorAPI.state(), AsyncJob.t()}

  @typep mutation_op :: {:stage, String.t()} | {:unstage, String.t()} | :stage_all | :unstage_all
  @typep job_args ::
           {:refresh, pos_integer(), origin_target()}
           | {:mutate, pos_integer(), String.t(), mutation_op()}
           | {:prepare_commit, GitCommit.variant(), origin_target()}
  @typep repo_data :: {String.t() | nil, non_neg_integer(), non_neg_integer(), [StatusEntry.t()]}
  @typep cache_entry :: %{
           token: pos_integer() | nil,
           root: String.t() | nil,
           last_commit_message: String.t() | nil | :unknown,
           origin: origin_target() | nil,
           loading?: boolean()
         }

  @doc "Returns the extension sidebar id."
  @spec id() :: String.t()
  def id, do: @sidebar_id

  @doc "Returns the extension contribution source."
  @spec source() :: Sidebar.source()
  def source, do: @source

  @doc "Returns the single AsyncJob key used for sidebar refresh and mutation jobs."
  @spec job_key() :: atom()
  def job_key, do: @job_key

  @doc "Clears the cached sidebar binding (primarily for test isolation)."
  @spec reset_cache() :: :ok
  def reset_cache do
    clear_cache()
  end

  @doc "Registers the generic Git status sidebar for this extension."
  @spec register() :: :ok | {:error, term()}
  def register do
    Sidebar.register(@source, %{
      id: @sidebar_id,
      display_name: @display_name,
      description: @description,
      placement: :left,
      priority: @priority,
      preferred_width: @preferred_width,
      visible?: false,
      focused?: false,
      semantic_kind: @semantic_kind,
      icon: @icon,
      action_handler: {__MODULE__, :handle_action},
      notify_on_close?: true,
      badge_count: 0,
      snapshot:
        Snapshot.new(
          status: :empty,
          message: "Open a repository to view status",
          controls: [refresh_control()]
        )
    })
  end

  @doc "Toggles the sidebar open/focused or closes it when it is already visible and focused."
  @spec toggle(EditorAPI.state()) :: command_result()
  def toggle(state) do
    case Sidebar.state(@source, @sidebar_id) do
      {:ok, %{visible?: true, focused?: true}} ->
        close(state)

      {:ok, _state} ->
        open(state)

      :error ->
        EditorAPI.notice(state, "Git status sidebar is not available")
    end
  end

  @doc "Opens and focuses the sidebar and schedules a repository status refresh."
  @spec open(EditorAPI.state()) :: command_result()
  def open(state) do
    case Sidebar.focus(@source, @sidebar_id) do
      :ok ->
        refresh(state)

      {:error, _reason} ->
        EditorAPI.notice(state, "Git status sidebar is not available")
    end
  end

  @doc "Hides and unfocuses the sidebar and cancels any pending sidebar job."
  @spec close(EditorAPI.state()) :: EditorAPI.state()
  def close(state) do
    clear_cache()
    _ = AsyncJob.cancel(state, @job_key)
    _ = Sidebar.set_visible(@source, @sidebar_id, false)
    _ = Sidebar.set_focused(@source, @sidebar_id, false)
    state
  end

  @doc "Schedules a refresh of the cached snapshot and badge count without blocking the editor process."
  @spec refresh(EditorAPI.state()) :: command_result()
  def refresh(state) do
    {active_path, project_root} = origin = origin_target(state)

    if is_nil(active_path) and is_nil(project_root) do
      clear_cache()
      publish_not_git()
      state
    else
      token = next_token()

      propose_job(state, {:refresh, token, origin},
        key: @job_key,
        scope: :active_path_or_workspace,
        policy: :single_flight,
        timeout_ms: 12_000,
        busy_message: "A Git status operation is already running"
      )
    end
  end

  @doc """
  Returns the cached repository root and last commit message if it matches the active origin.

  Returns `:pending` when no matching cached snapshot is available so callers can resolve it via `propose_commit_prompt/2` off the editor process.
  """
  @spec prepare_commit(EditorAPI.state()) :: {EditorAPI.state(), commit_target()}
  def prepare_commit(state) do
    origin = origin_target(state)

    case {origin, get_cache()} do
      {{nil, nil}, _cache} ->
        {state, :not_git}

      {^origin, %{root: root, last_commit_message: last_message, origin: ^origin}}
      when is_binary(root) and last_message != :unknown ->
        {state, {:ok, root, last_message}}

      _miss ->
        {state, :pending}
    end
  end

  @doc "Schedules resolving the commit target off the editor process before opening the commit or amend prompt."
  @spec propose_commit_prompt(EditorAPI.state(), GitCommit.variant()) :: command_result()
  def propose_commit_prompt(state, variant) when variant in [:commit, :amend] do
    origin = origin_target(state)

    propose_job(state, {:prepare_commit, variant, origin},
      key: :commit_prompt_target,
      scope: :active_path_or_workspace,
      policy: :single_flight,
      timeout_ms: 12_000,
      busy_message: "Resolving repository for commit prompt"
    )
  end

  @doc "Handles semantic actions routed from the host `StructuredList` sidebar surface."
  @spec handle_action(EditorAPI.state(), String.t(), map()) :: command_result()
  def handle_action(state, "toggle", _context), do: toggle(state)
  def handle_action(state, "activate", _context), do: open(state)

  def handle_action(state, "close", _context) do
    clear_cache()
    _ = AsyncJob.cancel(state, @job_key)
    state
  end

  def handle_action(state, "refresh", _context), do: refresh(state)

  def handle_action(state, "open_diff", %{item_id: item_id}) when is_binary(item_id),
    do: open_entry_diff(state, item_id)

  def handle_action(state, "open_file", %{item_id: item_id}) when is_binary(item_id),
    do: open_entry_file(state, item_id)

  def handle_action(state, "stage", %{item_id: item_id}) when is_binary(item_id),
    do: propose_entry_mutation(state, item_id, :stage)

  def handle_action(state, "unstage", %{item_id: item_id}) when is_binary(item_id),
    do: propose_entry_mutation(state, item_id, :unstage)

  def handle_action(state, "stage_all", _context), do: propose_all_mutation(state, :stage_all)
  def handle_action(state, "unstage_all", _context), do: propose_all_mutation(state, :unstage_all)

  def handle_action(state, "key", %{codepoint: ?q, modifiers: 0}), do: close(state)
  def handle_action(state, "key", %{codepoint: ?r, modifiers: 0}), do: refresh(state)
  def handle_action(state, _action, _context), do: state

  @impl true
  @spec run(job_args()) ::
          {:ok,
           :not_git
           | {:repo_snapshot, String.t(), String.t() | nil, repo_data()}
           | {:repo_error, String.t(), String.t()}
           | {:commit_target, String.t(), String.t() | nil}}
          | {:error, String.t()}
  def run({:refresh, _token, {active_path, project_root}}) do
    case resolve_root(active_path, project_root) do
      :not_git ->
        {:ok, :not_git}

      {:ok, root} ->
        {:ok, fetch_repo_snapshot(root)}
    end
  end

  def run({:mutate, _token, root, op}) do
    case perform_mutation(root, op) do
      :ok ->
        Git.refresh_status(root)
        {:ok, fetch_repo_snapshot(root)}

      {:error, reason} ->
        {:error, "#{mutation_label(op)} failed: #{reason}"}
    end
  end

  def run({:prepare_commit, _variant, {active_path, project_root}}) do
    case resolve_root(active_path, project_root) do
      :not_git ->
        {:ok, :not_git}

      {:ok, root} ->
        {:ok, {:commit_target, root, fetch_last_commit_message(root)}}
    end
  end

  @impl true
  @spec on_start(EditorAPI.state(), job_args()) :: EditorAPI.state()
  def on_start(state, {:refresh, token, origin}) do
    if sidebar_visible?() do
      put_cache(%{
        token: token,
        root: nil,
        last_commit_message: :unknown,
        origin: origin,
        loading?: true
      })

      _ =
        Sidebar.publish_snapshot(
          @source,
          @sidebar_id,
          Snapshot.new(
            status: :loading,
            message: "Loading Git status…",
            controls: [refresh_control()]
          )
        )
    end

    state
  end

  def on_start(state, {:mutate, token, root, _op}) do
    case get_cache() do
      %{} = entry ->
        put_cache(%{entry | token: token, root: root, loading?: false})

      nil ->
        put_cache(%{
          token: token,
          root: root,
          last_commit_message: :unknown,
          origin: origin_target(state),
          loading?: false
        })
    end

    state
  end

  def on_start(state, _args), do: state

  @impl true
  @spec on_result(EditorAPI.state(), AsyncJob.Handler.outcome(), job_args()) :: EditorAPI.state()
  def on_result(state, {:completed, :not_git}, {:prepare_commit, _variant, origin}) do
    if origin_target(state) == origin do
      EditorAPI.notice(state, "Not in a git repository")
    else
      state
    end
  end

  def on_result(
        state,
        {:completed, {:commit_target, root, last_message}},
        {:prepare_commit, variant, origin}
      ) do
    if origin_target(state) == origin do
      default = if variant == :amend, do: last_message || "", else: ""
      GitCommit.open(state, root, variant, default)
    else
      state
    end
  end

  def on_result(state, {:failed, reason}, {:prepare_commit, _variant, _origin}) do
    message = if is_binary(reason), do: reason, else: inspect(reason)
    EditorAPI.notice(state, "Could not open Git prompt: #{message}")
  end

  def on_result(state, {:canceled, _reason}, {:prepare_commit, _variant, _origin}), do: state

  def on_result(state, {:completed, :not_git}, {:refresh, token, origin}) do
    if accept_refresh?(state, token, origin) do
      clear_cache()
      publish_not_git()
    end

    state
  end

  def on_result(
        state,
        {:completed, {:repo_snapshot, root, last_message, {branch, ahead, behind, entries}}},
        {:refresh, token, origin}
      ) do
    if accept_refresh?(state, token, origin) do
      put_cache(%{
        token: token,
        root: root,
        last_commit_message: last_message,
        origin: origin,
        loading?: false
      })

      _ =
        Sidebar.publish_snapshot(
          @source,
          @sidebar_id,
          build_snapshot(root, branch, ahead, behind, entries)
        )

      _ = Sidebar.set_badge_count(@source, @sidebar_id, length(entries))
    end

    state
  end

  def on_result(
        state,
        {:completed, {:repo_snapshot, root, last_message, {branch, ahead, behind, entries}}},
        {:mutate, token, root, _op}
      ) do
    if accept_mutation?(token, root) do
      origin =
        case get_cache() do
          %{origin: cached_origin} -> cached_origin
          nil -> origin_target(state)
        end

      put_cache(%{
        token: token,
        root: root,
        last_commit_message: last_message,
        origin: origin,
        loading?: false
      })

      _ =
        Sidebar.publish_snapshot(
          @source,
          @sidebar_id,
          build_snapshot(root, branch, ahead, behind, entries)
        )

      _ = Sidebar.set_badge_count(@source, @sidebar_id, length(entries))
    end

    state
  end

  def on_result(state, {:completed, {:repo_error, root, reason}}, {:refresh, token, origin}) do
    if accept_refresh?(state, token, origin) do
      put_cache(%{
        token: token,
        root: root,
        last_commit_message: :unknown,
        origin: origin,
        loading?: false
      })

      publish_error(reason)
      EditorAPI.notice(state, "Git status failed: #{reason}")
    else
      state
    end
  end

  def on_result(state, {:completed, {:repo_error, root, reason}}, {:mutate, token, root, _op}) do
    if accept_mutation?(token, root) do
      clear_loading(token)
      publish_error(reason)
      EditorAPI.notice(state, "Git status failed: #{reason}")
    else
      state
    end
  end

  def on_result(state, {:failed, reason}, {:refresh, token, origin}) do
    if accept_refresh?(state, token, origin) do
      clear_loading(token)
      message = if is_binary(reason), do: reason, else: "Git status failed: #{inspect(reason)}"
      publish_error(message)
      EditorAPI.notice(state, message)
    else
      state
    end
  end

  def on_result(state, {:failed, reason}, {:mutate, token, root, _op}) do
    if accept_mutation?(token, root) do
      clear_loading(token)
      message = if is_binary(reason), do: reason, else: "Git status failed: #{inspect(reason)}"
      EditorAPI.notice(state, message)
    else
      state
    end
  end

  def on_result(state, {:canceled, _reason}, {:refresh, token, _origin}) do
    clear_loading(token)
    state
  end

  def on_result(state, {:canceled, _reason}, {:mutate, token, _root, _op}) do
    clear_loading(token)
    state
  end

  def on_result(state, _outcome, _args), do: state

  @impl true
  @spec on_stale(EditorAPI.state(), atom(), job_args()) :: EditorAPI.state()
  def on_stale(state, _reason, {:refresh, token, _origin}) do
    clear_stuck_loading(token)
    state
  end

  def on_stale(state, _reason, {:mutate, token, _root, _op}) do
    clear_stuck_loading(token)
    state
  end

  def on_stale(state, _reason, _args), do: state

  @doc "Builds a `Snapshot` struct from repository branch, ahead/behind, and status entries."
  @spec build_snapshot(String.t(), String.t() | nil, non_neg_integer(), non_neg_integer(), [
          StatusEntry.t()
        ]) :: Snapshot.t()
  def build_snapshot(_root, branch, ahead, behind, entries) do
    message = branch_summary(branch, ahead, behind)
    controls = header_controls()

    if entries == [] do
      Snapshot.new(
        status: :empty,
        message: if(message == "", do: "Working tree clean", else: "#{message} · Clean"),
        controls: controls,
        rows: []
      )
    else
      Snapshot.new(
        status: :ready,
        message: message,
        controls: controls,
        rows: grouped_rows(entries)
      )
    end
  end

  @spec parse_item_id(String.t()) :: {:ok, {section(), String.t()}} | :error
  def parse_item_id(item_id) when is_binary(item_id) do
    case String.split(item_id, ":", parts: 2) do
      ["conflict", path] when path != "" -> {:ok, {:conflict, path}}
      ["staged", path] when path != "" -> {:ok, {:staged, path}}
      ["unstaged", path] when path != "" -> {:ok, {:unstaged, path}}
      ["untracked", path] when path != "" -> {:ok, {:untracked, path}}
      _other -> :error
    end
  end

  @spec origin_target(EditorAPI.state()) :: origin_target()
  defp origin_target(state) do
    {EditorAPI.active_path(state), EditorAPI.project_root(state)}
  end

  @spec resolve_root(String.t() | nil, String.t() | nil) :: {:ok, String.t()} | :not_git
  defp resolve_root(active_path, project_root) do
    case Git.root_for(active_path) do
      {:ok, _root} = result -> result
      :not_git -> Git.root_for(project_root)
    end
  end

  @spec accept_refresh?(EditorAPI.state(), pos_integer(), origin_target()) :: boolean()
  defp accept_refresh?(state, token, origin) do
    sidebar_visible?() and match?(%{token: ^token}, get_cache()) and
      origin_target(state) == origin
  end

  @spec accept_mutation?(pos_integer(), String.t()) :: boolean()
  defp accept_mutation?(token, root) do
    sidebar_visible?() and match?(%{token: ^token, root: ^root}, get_cache())
  end

  @spec sidebar_visible?() :: boolean()
  defp sidebar_visible? do
    match?({:ok, %{visible?: true}}, Sidebar.state(@source, @sidebar_id))
  end

  @spec clear_loading(pos_integer()) :: :ok
  defp clear_loading(token) do
    case get_cache() do
      %{token: ^token} = entry -> put_cache(%{entry | loading?: false})
      _other -> :ok
    end
  end

  @spec clear_stuck_loading(pos_integer()) :: :ok
  defp clear_stuck_loading(token) do
    case get_cache() do
      %{token: ^token, loading?: true} = entry ->
        put_cache(%{entry | loading?: false})

        if sidebar_visible?() do
          _ =
            Sidebar.publish_snapshot(
              @source,
              @sidebar_id,
              Snapshot.new(
                status: :empty,
                message: "Context changed; refresh to view status",
                rows: [],
                controls: header_controls()
              )
            )
        end

        :ok

      _other ->
        :ok
    end
  end

  @spec publish_not_git() :: :ok
  defp publish_not_git do
    _ =
      Sidebar.publish_snapshot(
        @source,
        @sidebar_id,
        Snapshot.new(
          status: :empty,
          message: "Not in a git repository",
          controls: [refresh_control()]
        )
      )

    _ = Sidebar.set_badge_count(@source, @sidebar_id, 0)
    :ok
  end

  @spec publish_error(String.t()) :: :ok
  defp publish_error(reason) do
    _ =
      Sidebar.publish_snapshot(
        @source,
        @sidebar_id,
        Snapshot.new(
          status: :error,
          message: "Git status failed: #{reason}",
          rows: [],
          controls: header_controls()
        )
      )

    _ = Sidebar.set_badge_count(@source, @sidebar_id, nil)
    :ok
  end

  @spec fetch_repo_snapshot(String.t()) ::
          {:repo_snapshot, String.t(), String.t() | nil, repo_data()}
          | {:repo_error, String.t(), String.t()}
  defp fetch_repo_snapshot(root) do
    branch =
      case Git.current_branch(root) do
        {:ok, name} -> name
        :error -> nil
      end

    {ahead, behind} =
      case Git.ahead_behind(root) do
        {:ok, a, b} -> {a, b}
        :error -> {0, 0}
      end

    last_message = fetch_last_commit_message(root)

    case Git.status(root, untracked_mode: :all) do
      {:ok, entries} -> {:repo_snapshot, root, last_message, {branch, ahead, behind, entries}}
      {:error, reason} -> {:repo_error, root, reason}
    end
  end

  @spec fetch_last_commit_message(String.t()) :: String.t() | nil
  defp fetch_last_commit_message(root) do
    case Git.last_commit_message(root) do
      {:ok, message} -> message
      :error -> nil
    end
  end

  @spec perform_mutation(String.t(), mutation_op()) :: :ok | {:error, String.t()}
  defp perform_mutation(root, {:stage, rel_path}), do: Git.stage(root, rel_path)
  defp perform_mutation(root, {:unstage, rel_path}), do: Git.unstage(root, rel_path)
  defp perform_mutation(root, :stage_all), do: Git.stage(root, ".")
  defp perform_mutation(root, :unstage_all), do: Git.unstage_all(root)

  @spec mutation_label(mutation_op()) :: String.t()
  defp mutation_label({:stage, _rel_path}), do: "Stage"
  defp mutation_label({:unstage, _rel_path}), do: "Unstage"
  defp mutation_label(:stage_all), do: "Stage all"
  defp mutation_label(:unstage_all), do: "Unstage all"

  @spec propose_job(EditorAPI.state(), job_args(), [AsyncJob.propose_opt()]) :: command_result()
  defp propose_job(state, args, opts) do
    case AsyncJob.propose(state, __MODULE__, args, opts) do
      {:ok, job} ->
        {:schedule, state, job}

      {:error, reason} ->
        EditorAPI.notice(state, "Git status job not scheduled: #{inspect(reason)}")
    end
  end

  @spec open_entry_diff(EditorAPI.state(), String.t()) :: command_result()
  defp open_entry_diff(state, item_id) do
    with {:ok, root} <- bound_root(),
         {:ok, {section, rel_path}} <- parse_item_id(item_id) do
      status = if section == :conflict, do: :conflict, else: :modified
      staged? = section == :staged
      abs_path = Path.join(root, rel_path)
      DiffActions.propose_status(state, root, {rel_path, abs_path, status, staged?})
    else
      :no_root -> EditorAPI.notice(state, "Git status snapshot is unavailable; refresh first")
      :error -> state
    end
  end

  @spec open_entry_file(EditorAPI.state(), String.t()) :: EditorAPI.state()
  defp open_entry_file(state, item_id) do
    with {:ok, root} <- bound_root(),
         {:ok, {_section, rel_path}} <- parse_item_id(item_id) do
      EditorAPI.open_file(state, Path.join(root, rel_path))
    else
      :no_root -> EditorAPI.notice(state, "Git status snapshot is unavailable; refresh first")
      :error -> state
    end
  end

  @spec propose_entry_mutation(EditorAPI.state(), String.t(), :stage | :unstage) ::
          command_result()
  defp propose_entry_mutation(state, item_id, action) do
    with {:ok, root} <- bound_root(),
         {:ok, {_section, rel_path}} <- parse_item_id(item_id) do
      schedule_mutation(state, root, {action, rel_path})
    else
      :no_root -> EditorAPI.notice(state, "Git status snapshot is unavailable; refresh first")
      :error -> state
    end
  end

  @spec propose_all_mutation(EditorAPI.state(), :stage_all | :unstage_all) :: command_result()
  defp propose_all_mutation(state, op) do
    case bound_root() do
      {:ok, root} -> schedule_mutation(state, root, op)
      :no_root -> EditorAPI.notice(state, "Git status snapshot is unavailable; refresh first")
    end
  end

  @spec schedule_mutation(EditorAPI.state(), String.t(), mutation_op()) :: command_result()
  defp schedule_mutation(state, root, op) do
    token = next_token()

    propose_job(state, {:mutate, token, root, op},
      key: @job_key,
      scope: :active_path_or_workspace,
      policy: :single_flight,
      timeout_ms: 15_000,
      activity: :git_syncing,
      busy_message: "A Git status operation is already running"
    )
  end

  @spec bound_root() :: {:ok, String.t()} | :no_root
  defp bound_root do
    case get_cache() do
      %{root: root} when is_binary(root) -> {:ok, root}
      _other -> :no_root
    end
  end

  @spec next_token() :: pos_integer()
  defp next_token, do: System.unique_integer([:monotonic, :positive])

  @spec get_cache() :: cache_entry() | nil
  defp get_cache, do: Process.get(@cache_key)

  @spec put_cache(cache_entry()) :: :ok
  defp put_cache(entry) do
    Process.put(@cache_key, entry)
    :ok
  end

  @spec clear_cache() :: :ok
  defp clear_cache do
    Process.delete(@cache_key)
    :ok
  end

  @spec refresh_control() :: Snapshot.control()
  defp refresh_control do
    Snapshot.control(
      kind: :toolbar,
      label: "Refresh",
      action_id: "refresh",
      accessibility_label: "Refresh Git status"
    )
  end

  @spec header_controls() :: [Snapshot.control()]
  defp header_controls do
    [
      refresh_control(),
      Snapshot.control(
        kind: :toolbar,
        label: "Stage All",
        action_id: "stage_all",
        accessibility_label: "Stage all changes"
      ),
      Snapshot.control(
        kind: :toolbar,
        label: "Unstage All",
        action_id: "unstage_all",
        accessibility_label: "Unstage all changes"
      )
    ]
  end

  @spec grouped_rows([StatusEntry.t()]) :: [Snapshot.row()]
  defp grouped_rows(entries) do
    buckets = Enum.group_by(entries, &entry_section/1)

    [
      {:conflict, "Conflicts"},
      {:staged, "Staged Changes"},
      {:unstaged, "Changes"},
      {:untracked, "Untracked"}
    ]
    |> Enum.flat_map(fn {section, heading} ->
      case Map.get(buckets, section, []) do
        [] ->
          []

        section_entries ->
          header = %{
            id: "section:#{section}",
            text: heading,
            badge: Integer.to_string(length(section_entries)),
            section_header?: true
          }

          [header | Enum.map(section_entries, &file_row(section, &1))]
      end
    end)
  end

  @spec entry_section(StatusEntry.t()) :: section()
  defp entry_section(%StatusEntry{status: :conflict}), do: :conflict
  defp entry_section(%StatusEntry{status: :untracked}), do: :untracked
  defp entry_section(%StatusEntry{staged: true}), do: :staged
  defp entry_section(%StatusEntry{}), do: :unstaged

  @spec file_row(section(), StatusEntry.t()) :: Snapshot.row()
  defp file_row(section, %StatusEntry{path: path, status: status}) do
    dir = Path.dirname(path)
    badge = status_badge(status)

    %{
      id: "#{section}:#{path}",
      text: Path.basename(path),
      subtitle: if(dir == ".", do: "", else: dir),
      meta: badge,
      badge: badge,
      git_status: status,
      indent: 1,
      actions: row_actions(section)
    }
  end

  @spec row_actions(section()) :: [Snapshot.control()]
  defp row_actions(:staged) do
    [
      Snapshot.control(
        kind: :row_action,
        label: "Diff",
        action_id: "open_diff",
        accessibility_label: "Open staged diff"
      ),
      Snapshot.control(
        kind: :row_action,
        label: "Unstage",
        action_id: "unstage",
        accessibility_label: "Unstage file"
      )
    ]
  end

  defp row_actions(:conflict) do
    [
      Snapshot.control(
        kind: :row_action,
        label: "Diff",
        action_id: "open_diff",
        accessibility_label: "Open conflict diff"
      ),
      Snapshot.control(
        kind: :row_action,
        label: "Open",
        action_id: "open_file",
        accessibility_label: "Open file"
      )
    ]
  end

  defp row_actions(_section) do
    [
      Snapshot.control(
        kind: :row_action,
        label: "Diff",
        action_id: "open_diff",
        accessibility_label: "Open diff"
      ),
      Snapshot.control(
        kind: :row_action,
        label: "Stage",
        action_id: "stage",
        accessibility_label: "Stage file"
      )
    ]
  end

  @spec branch_summary(String.t() | nil, non_neg_integer(), non_neg_integer()) :: String.t()
  defp branch_summary(nil, _ahead, _behind), do: ""

  defp branch_summary(branch, ahead, behind) do
    parts = [branch]
    parts = if ahead > 0, do: parts ++ ["↑#{ahead}"], else: parts
    parts = if behind > 0, do: parts ++ ["↓#{behind}"], else: parts
    Enum.join(parts, " ")
  end

  @spec status_badge(atom()) :: String.t()
  defp status_badge(:modified), do: "M"
  defp status_badge(:added), do: "A"
  defp status_badge(:deleted), do: "D"
  defp status_badge(:untracked), do: "?"
  defp status_badge(:renamed), do: "R"
  defp status_badge(:copied), do: "C"
  defp status_badge(:conflict), do: "!"
  defp status_badge(_status), do: ""
end
