defmodule MingaGitExtended.Input.StatusDiffOpenTest do
  @moduledoc "Tests status sidebar async actions and diff opening for staged, deleted, and conflicted entries."
  # Registers extension callbacks and switches the shared Git backend for the real conflict fixture.
  use ExUnit.Case, async: false

  alias Minga.Buffer
  alias Minga.Extension.ArtifactAdmission
  alias Minga.Extension.CallbackRegistry
  alias Minga.Extension.CodeLease
  alias Minga.Extension.InvocationContext
  alias Minga.Extension.Publication
  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.StructuredListEncoder
  alias Minga.Git
  alias Minga.Git.Stub, as: GitStub
  alias Minga.Project.FileTree
  alias Minga.Protocol.Opcodes
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Extension.AsyncJob
  alias MingaEditor.Extension.PanelOffers
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Extension.Sidebar.View
  alias MingaEditor.Frontend.Manager
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.RenderModel.UI.StructuredListBuilder
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.ExtensionSurfaces
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaGitExtended.Commands
  alias MingaGitExtended.DiffActions
  alias MingaGitExtended.DiffView
  alias MingaGitExtended.StatusSidebar

  @source {:extension, :minga_git_extended}
  @effect_timeout 1_000
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    {:ok, host} = Publication.host(start_supervised!({Publication, name: nil}))
    :ok = Publication.attach(host, self())
    origin = register_callbacks(host)

    task_supervisor =
      start_supervised!(Supervisor.child_spec({Task.Supervisor, []}, id: make_ref()))

    scheduler =
      start_supervised!(
        Supervisor.child_spec(
          {EffectScheduler, task_supervisor: task_supervisor, observer: self()},
          id: make_ref()
        )
      )

    :ok = EffectScheduler.attach(scheduler, self())
    StatusSidebar.reset_cache()
    :ok = InvocationContext.with_publication(@source, origin, &StatusSidebar.register/0)

    on_exit(fn ->
      StatusSidebar.reset_cache()
      GitStub.clear(dir)
    end)

    {:ok, git_root: dir, scheduler: scheduler, host: host}
  end

  test "surface_action open_diff opens staged and unstaged diffs asynchronously for distinct section rows",
       %{git_root: git_root, scheduler: scheduler} = context do
    rel_path = "both.txt"
    File.write!(Path.join(git_root, rel_path), "worktree\n")
    GitStub.set_root(git_root, git_root)
    GitStub.set_head(git_root, rel_path, "head\n")
    GitStub.set_staged(git_root, rel_path, "staged\n")

    staged_entry = %Git.StatusEntry{path: rel_path, status: :modified, staged: true}
    changed_entry = %Git.StatusEntry{path: rel_path, status: :modified, staged: false}
    GitStub.set_status(git_root, [staged_entry, changed_entry])

    state = open_sidebar_and_refresh(state_for_repo(context, git_root), scheduler)

    assert {:ok, %{visible?: true, focused?: true, badge_count: 2}} = sidebar_state(state)
    connection = sidebar_connection()
    staged_pending = click_sidebar(connection, state, "open_diff", "staged:#{rel_path}")

    staged_state = apply_next_effect(staged_pending, scheduler, AsyncJob)
    staged_buf = staged_state.workspace.buffers.active
    assert Buffer.buffer_name(staged_buf) == "both.txt [diff:staged]"
    assert buffer_content(staged_buf) =~ "staged"
    refute buffer_content(staged_buf) =~ "worktree"

    changed_pending = click_sidebar(connection, staged_state, "open_diff", "unstaged:#{rel_path}")

    changed_state = apply_next_effect(changed_pending, scheduler, AsyncJob)
    changed_buf = changed_state.workspace.buffers.active
    assert Buffer.buffer_name(changed_buf) == "both.txt [diff:unstaged]"

    assert {:ok, %{contents: {"staged\n", "worktree\n"}}} =
             with_status(changed_state, fn ->
               DiffView.target(changed_state, changed_buf)
             end)
  end

  test "surface_action stage and unstage mutate via AsyncJob and refresh the snapshot",
       %{git_root: git_root, scheduler: scheduler} = context do
    rel_path = "file.txt"
    file = Path.join(git_root, rel_path)
    previous_backend = Application.fetch_env!(:minga, :git_module)
    Application.put_env(:minga, :git_module, Minga.Git.System)
    on_exit(fn -> Application.put_env(:minga, :git_module, previous_backend) end)

    assert {_, 0} = git(git_root, ["init", "--initial-branch=main", "--template="])
    File.write!(file, "initial\n")
    assert {_, 0} = git(git_root, ["add", "--", rel_path])
    assert {_, 0} = git(git_root, ["commit", "-m", "initial"])
    File.write!(file, "modified\n")

    state = open_sidebar_and_refresh(state_for_repo(context, git_root), scheduler)
    connection = sidebar_connection()
    stage_pending = click_sidebar(connection, state, "stage", "unstaged:#{rel_path}")
    staged_state = apply_next_effect(stage_pending, scheduler, AsyncJob)
    unstage_pending = click_sidebar(connection, staged_state, "unstage", "staged:#{rel_path}")

    unstaged_state = apply_next_effect(unstage_pending, scheduler, AsyncJob)
    unstaged_entry = sidebar_entry(unstaged_state)
    assert Enum.any?(unstaged_entry.snapshot.rows, &(&1.id == "unstaged:#{rel_path}"))
    refute Enum.any?(unstaged_entry.snapshot.rows, &(&1.id == "staged:#{rel_path}"))
  end

  test "surface_action close updates sidebar state so toggle reopens cleanly",
       %{git_root: git_root, scheduler: scheduler} = context do
    GitStub.set_root(git_root, git_root)
    GitStub.set_status(git_root, [])

    state = open_sidebar_and_refresh(state_for_repo(context, git_root), scheduler)
    assert {:ok, %{visible?: true, focused?: true}} = sidebar_state(state)

    closed = click_sidebar(sidebar_connection(), state, "close", nil)
    assert {:ok, %{visible?: false, focused?: false}} = sidebar_state(closed)

    reopened = open_sidebar_and_refresh(closed, scheduler)
    assert {:ok, %{visible?: true, focused?: true}} = sidebar_state(reopened)
  end

  test "on_stale clears a stuck loading snapshot", %{git_root: git_root} = context do
    GitStub.set_root(git_root, git_root)
    state = state_for_repo(context, git_root)

    {:schedule, next_state, refresh_job} =
      with_status(state, fn -> StatusSidebar.toggle(state) end)

    # Activate the token via on_start, as the scheduler does once admitted.
    started_state =
      with_status(next_state, fn ->
        StatusSidebar.on_start(next_state, refresh_job.args)
      end)

    assert sidebar_entry(started_state).snapshot.status == :loading

    state =
      with_status(started_state, fn ->
        StatusSidebar.on_stale(started_state, :scope_changed, refresh_job.args)
      end)

    snapshot = sidebar_entry(state).snapshot
    assert snapshot.status == :empty
    assert snapshot.message =~ "Context changed"
  end

  test "a rejected duplicate refresh under single_flight does not clobber the running job token",
       %{git_root: git_root, scheduler: scheduler} = context do
    GitStub.set_root(git_root, git_root)

    GitStub.set_status(git_root, [
      %Git.StatusEntry{path: "kept.txt", status: :modified, staged: false}
    ])

    state = state_for_repo(context, git_root)

    {:schedule, pending_state, first_job} =
      with_status(state, fn -> StatusSidebar.toggle(state) end)

    running_state = AsyncJob.submit(pending_state, @source, first_job)
    assert_receive {:effect_lifecycle, %Outcome{value: :running} = running}, @effect_timeout

    {:noreply, running_state} =
      MingaEditor.handle_info({:effect_lifecycle, running}, running_state)

    assert sidebar_entry(running_state).snapshot.status == :loading

    # Propose and submit a duplicate while the first job is still active.
    {:schedule, dup_state, dup_job} =
      with_status(running_state, fn -> StatusSidebar.refresh(running_state) end)

    rejected_state = AsyncJob.submit(dup_state, @source, dup_job)
    assert NoticeWorkflow.message(rejected_state) == "A Git status operation is already running"

    # The original job's completion must still be accepted and populate the snapshot.
    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %{effect: %{__struct__: AsyncJob}}} = outcome},
                   @effect_timeout

    {:noreply, done} =
      MingaEditor.handle_info({:effect_result, scheduler, outcome}, rejected_state)

    snapshot = sidebar_entry(done).snapshot
    assert snapshot.status == :ready
    assert Enum.any?(snapshot.rows, &(&1.id == "unstaged:kept.txt"))
  end

  test "refresh drops stale results when active file changes while project_root is set",
       %{git_root: git_root, scheduler: scheduler} = context do
    other_root = git_root <> "-other"
    File.mkdir_p!(other_root)
    first_file = Path.join(git_root, "a.txt")
    second_file = Path.join(other_root, "b.txt")
    File.write!(first_file, "a\n")
    File.write!(second_file, "b\n")
    GitStub.set_root(first_file, git_root)
    GitStub.set_root(second_file, other_root)

    GitStub.set_status(git_root, [
      %Git.StatusEntry{path: "a.txt", status: :modified, staged: false}
    ])

    on_exit(fn ->
      GitStub.clear(first_file)
      GitStub.clear(second_file)
      File.rm_rf!(other_root)
    end)

    first_buf =
      start_supervised!(
        Supervisor.child_spec({Buffer, file_path: first_file}, id: :first_repo_buf)
      )

    second_buf =
      start_supervised!(
        Supervisor.child_spec({Buffer, file_path: second_file}, id: :second_repo_buf)
      )

    state = state_for_repo(context, git_root)
    {state, _reg} = EditorState.register_buffer(state, first_buf, :open)

    {:schedule, pending_state, job} =
      with_status(state, fn -> StatusSidebar.toggle(state) end)

    pending_state = AsyncJob.submit(pending_state, @source, job)
    assert_receive {:effect_lifecycle, %Outcome{value: :running} = running}, @effect_timeout

    {:noreply, pending_state} =
      MingaEditor.handle_info({:effect_lifecycle, running}, pending_state)

    {switched_state, _reg} = EditorState.register_buffer(pending_state, second_buf, :open)

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %{effect: %{__struct__: AsyncJob}}} = outcome},
                   @effect_timeout

    {:noreply, after_result} =
      MingaEditor.handle_info({:effect_result, scheduler, outcome}, switched_state)

    # The stale refresh from repo A must not overwrite the sidebar after switching active file.
    assert sidebar_entry(after_result).snapshot.status == :loading
  end

  test "refresh and mutation share one AsyncJob key so a pre-mutation refresh cannot race",
       %{git_root: git_root, scheduler: scheduler} = context do
    GitStub.set_root(git_root, git_root)

    GitStub.set_status(git_root, [
      %Git.StatusEntry{path: "file.txt", status: :modified, staged: false}
    ])

    state = open_sidebar_and_refresh(state_for_repo(context, git_root), scheduler)

    {:schedule, _s1, stage_job} =
      with_status(state, fn ->
        StatusSidebar.handle_action(state, "stage", %{item_id: "unstaged:file.txt"})
      end)

    {:schedule, _s2, refresh_job} =
      with_status(state, fn -> StatusSidebar.refresh(state) end)

    assert refresh_job.key == StatusSidebar.job_key()
    assert stage_job.key == StatusSidebar.job_key()

    # Activate the newer refresh token via on_start, then deliver the superseded mutation result.
    _ =
      with_status(state, fn ->
        StatusSidebar.on_start(state, refresh_job.args)
      end)

    stale_outcome = {:completed, {:repo_snapshot, git_root, nil, {"main", 0, 0, []}}}

    state =
      with_status(state, fn ->
        StatusSidebar.on_result(state, stale_outcome, stage_job.args)
      end)

    assert sidebar_entry(state).snapshot.status == :loading
  end

  test "open_git_diff_for_path opens a deleted staged entry via AsyncJob",
       %{git_root: git_root, scheduler: scheduler} = context do
    rel_path = "deleted.txt"
    GitStub.set_head(git_root, rel_path, "removed\n")
    GitStub.set_staged(git_root, rel_path, :deleted)

    state = state_for_repo(context, git_root)
    abs_path = Path.join(git_root, rel_path)

    state =
      MingaEditor.Extension.EventWorkflow.dispatch(
        state,
        {:editor_action, :open_git_diff_for_path, {git_root, rel_path, abs_path, :deleted, true}}
      )
      |> receive_effect(scheduler)

    active_buf = state.workspace.buffers.active
    assert Buffer.buffer_name(active_buf) == "deleted.txt [diff:staged]"
    assert buffer_content(active_buf) =~ "removed"
    refute NoticeWorkflow.message(state) =~ "Could not read"
  end

  test "open_git_diff_for_path previews a conflicted entry without permitting staging",
       %{git_root: root, scheduler: scheduler} = context do
    path = "conflict.txt"
    file = Path.join(root, path)
    ours = "our version\n"
    previous_backend = Application.fetch_env!(:minga, :git_module)
    Application.put_env(:minga, :git_module, Minga.Git.System)
    on_exit(fn -> Application.put_env(:minga, :git_module, previous_backend) end)

    assert {_, 0} = git(root, ["init", "--initial-branch=main", "--template="])
    File.write!(file, "common ancestor\n")
    assert {_, 0} = git(root, ["add", "--", path])
    assert {_, 0} = git(root, ["commit", "-m", "ancestor"])
    assert {_, 0} = git(root, ["switch", "-c", "other"])
    File.write!(file, "their version\n")
    assert {_, 0} = git(root, ["commit", "-am", "other"])
    assert {_, 0} = git(root, ["switch", "main"])
    File.write!(file, ours)
    assert {_, 0} = git(root, ["commit", "-am", "ours"])
    assert {_, 1} = git(root, ["merge", "other"])
    assert {:error, reason} = Git.index_blob(root, path)
    assert reason =~ "unmerged"
    conflicted = File.read!(file)
    assert conflicted =~ "<<<<<<<"

    state =
      state_for_repo(context, root)
      |> MingaEditor.Extension.EventWorkflow.dispatch(
        {:editor_action, :open_git_diff_for_path, {root, path, file, :conflict, false}}
      )
      |> receive_effect(scheduler)

    view = state.workspace.buffers.active
    assert Buffer.buffer_name(view) == "conflict.txt [diff:conflict]"

    assert {:ok, %{origin: %{section: :conflict}, contents: {^ours, ^conflicted}}} =
             with_status(state, fn -> DiffView.target(state, view) end)

    File.write!(file, ours)
    assert {_, 0} = git(root, ["add", "--", path])
    File.write!(file, conflicted)

    blocked =
      with_status(state, fn -> Commands.execute(state, :git_stage_hunk) end)

    assert NoticeWorkflow.message(blocked) == "Cannot stage from a conflict diff view"
    assert {:ok, ^ours} = Git.index_blob(root, path)
    assert File.read!(file) == conflicted
  end

  defp open_sidebar_and_refresh(state, scheduler) do
    state = View.capture(state)

    case with_status(state, fn -> StatusSidebar.toggle(state) end) do
      {:schedule, next_state, job} ->
        next_state
        |> AsyncJob.submit(@source, job)
        |> apply_next_effect(scheduler, AsyncJob)

      next_state ->
        next_state
    end
  end

  defp git(root, args) do
    config = [
      "-c",
      "user.name=Minga Test",
      "-c",
      "user.email=minga@example.test",
      "-c",
      "commit.gpgsign=false",
      "-c",
      "core.hooksPath=/dev/null"
    ]

    System.cmd("git", ["-C", root] ++ config ++ args,
      env: [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "/dev/null"}],
      stderr_to_stdout: true
    )
  end

  defp register_callbacks(host) do
    modules = [Commands, DiffActions, DiffView, StatusSidebar]
    fingerprint = :crypto.hash(:sha256, Atom.to_string(Commands))
    admission = start_supervised!({ArtifactAdmission, name: nil})

    {:ok, claim} =
      ArtifactAdmission.claim_source_modules(@source, modules, fingerprint,
        server: admission,
        trusted_application: :minga_git_extended
      )

    :ok = ArtifactAdmission.commit_attempt(claim, server: admission)
    {:ok, origin} = CodeLease.prepare_publication(@source, modules, host)
    :ok = CodeLease.activate_source(@source, modules)

    :ok =
      CallbackRegistry.register_extension(:minga_git_extended, [{Commands, [:editor_action], []}],
        artifact_admission: admission
      )

    on_exit(fn ->
      :ok = CallbackRegistry.unregister_source(@source)
      {:ok, token} = CodeLease.quiesce_source(@source)
      :ok = Publication.retire(origin)
      :ok = CodeLease.complete_unload(token)
    end)

    origin
  end

  defp state_for_repo(%{host: host, scheduler: scheduler}, git_root) do
    tree = FileTreeState.begin_root_scan(%FileTreeState{}, FileTree.new(git_root), :project)

    %EditorState{
      effect_scheduler: scheduler,
      extension_surfaces: ExtensionSurfaces.new(panel_publication: host),
      frontend: %MingaEditor.State.Frontend{
        port_manager: self(),
        rendering: :disabled,
        backend: :gui
      },
      workspace: %MingaEditor.Session.State{file_tree: tree},
      interaction: %MingaEditor.State.Interaction{}
    }
  end

  defp with_status(state, fun) do
    {:ok, origin} = CodeLease.publication_origin(@source, Sidebar.table_for(state))

    Sidebar.with_editor_selection(state, fn ->
      InvocationContext.with_publication(@source, origin, fun)
    end)
  end

  defp sidebar_entry(state), do: Sidebar.get(Sidebar.table_for(state), StatusSidebar.id())

  defp sidebar_state(state) do
    with_status(View.capture(state), fn -> Sidebar.state(@source, StatusSidebar.id()) end)
  end

  defp sidebar_connection do
    endpoint = make_ref()

    manager =
      start_supervised!(
        {Manager,
         name: nil,
         renderer_path: "/nonexistent",
         port_mode: :connected,
         conn_epoch: 1,
         port_opener: fn _, _ -> endpoint end,
         port_commander: fn _, _, [:nosuspend] -> true end}
      )

    :ok = Manager.subscribe(manager)

    capabilities = <<0, 2, 1, 0, 0, 0, 1, 1, 64 * 1024 * 1024::32, 0::32, 0::32>>
    version = Opcodes.protocol_version()

    send(
      manager,
      {endpoint,
       {:data, <<0x03, 80::16, 24::16, 2, 20, capabilities::binary, version::16, 0::8, 1::32>>}}
    )

    assert_receive {:minga_input, {:ready, _, _, _, :new_connection}}
    {manager, endpoint}
  end

  defp click_sidebar({manager, endpoint} = connection, state, action, item_id) do
    state = View.capture(state)
    {entry, target} = View.frame(state)
    state = acknowledge_sidebar(connection, state, entry, target)
    assert %{offer: offer, rows: rows} = state.extension_surfaces.displayed_sidebar_offer
    assert offer == entry.offer

    row =
      if item_id do
        index = Enum.find(0..(tuple_size(rows) - 1)//1, &(elem(elem(rows, &1), 0) == item_id))
        assert is_integer(index)
        index + 1
      else
        0
      end

    packet =
      <<Opcodes.gui_action(), 0x89, 7, offer::64, byte_size(action), action::binary, row::64>>

    send(manager, {endpoint, {:data, packet}})
    assert_receive {:minga_input, {:gui_action, _action}} = event
    {:noreply, state} = MingaEditor.handle_info(event, state)
    state
  end

  # The Manager broadcasts a binding only when it changes. Input on an unchanged
  # snapshot still names the exact binding delivered by the previous ACK.
  defp acknowledge_sidebar(
         _connection,
         %{extension_surfaces: %{displayed_sidebar_offer: target}} = state,
         _entry,
         target
       )
       when not is_nil(target),
       do: state

  defp acknowledge_sidebar({manager, endpoint}, state, entry, target) do
    model = StructuredListBuilder.build_extension_sidebar(entry)
    {encoded, _cache} = StructuredListEncoder.encode(model, Caches.new())
    binding = PanelOffers.frame_binding(state, target)
    seq = System.unique_integer([:positive, :monotonic])
    generation = 1

    assert :accepted =
             Manager.send_render_commands(
               manager,
               [
                 Protocol.encode_begin_frame(seq, 0, generation),
                 encoded,
                 Protocol.encode_commit_frame(seq)
               ],
               binding
             )

    send(manager, {endpoint, {:data, <<0x0A, generation::32, seq::32>>}})
    assert_receive {:extension_panel_frame_applied, ^binding} = ack
    assert_receive {:minga_input, {:frame_applied, ^generation, ^seq}}
    {:noreply, state} = MingaEditor.handle_info(ack, state)
    state
  end

  defp receive_effect(state, scheduler) do
    state
    |> apply_next_effect(scheduler, MingaEditor.Extension.EventEffect)
    |> apply_next_effect(scheduler, AsyncJob)
  end

  defp apply_next_effect(state, scheduler, effect) do
    assert_receive {:effect_lifecycle, %Outcome{value: :running} = running}, @effect_timeout
    {:noreply, state} = MingaEditor.handle_info({:effect_lifecycle, running}, state)

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %{effect: %{__struct__: ^effect}}} = outcome},
                   @effect_timeout

    {:noreply, state} = MingaEditor.handle_info({:effect_result, scheduler, outcome}, state)
    state
  end

  defp buffer_content(buf) do
    {content, _cursor} = Buffer.content_and_cursor(buf)
    content
  end
end
