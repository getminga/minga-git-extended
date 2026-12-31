defmodule MingaGitExtended.FocusedStatusShortcutsAdmissionTest do
  # The host compiles and loads GitExtended from its path in a separate Mix invocation.
  use ExUnit.Case, async: false
  use Minga.Test.EditorCase

  alias Minga.Command.Registry, as: CommandRegistry
  alias Minga.Editing
  alias Minga.Extension.{ArtifactAdmission, CodeLease, Publication, Registry, Sdk}
  alias Minga.Extension.Supervisor, as: ExtensionSupervisor
  alias Minga.Git.{StatusEntry, Stub}
  alias Minga.Keymap.{Active, Bindings, KeyParser}
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Frontend.Capabilities

  @extension :minga_git_extended
  @source {:extension, @extension}
  @sidebar "source_control"
  @scope {{:sidebar, @sidebar}, :normal}
  @fixture_branch "shortcut-fixture"
  @clean_status "#{@fixture_branch} · Clean"
  @root Path.expand("..", __DIR__)
  @action_mfa {MingaGitExtended.StatusSidebar, :handle_action, 3}
  @snapshot_mfa {Sidebar, :publish_snapshot, 3}

  @tag :tmp_dir
  test "the admitted Git Status sidebar refreshes and closes once on each physical key", %{
    tmp_dir: root
  } do
    assert :code.which(MingaGitExtended) == :non_existing
    sdk_version = Sdk.version()
    assert requirement = Sdk.read_mix_exs_requirement(@root)
    assert :ok = Sdk.check_requirement(@extension, requirement)
    IO.puts("Actual Minga SDK: #{sdk_version}")

    commands = start_supervised!({CommandRegistry, name: Module.concat(__MODULE__, Commands)})
    keymap = start_supervised!({Active, name: nil})
    registry = start_supervised!({Registry, name: Module.concat(__MODULE__, Registry)})

    supervisor =
      start_supervised!({ExtensionSupervisor, name: Module.concat(__MODULE__, Extensions)})

    code_lease = start_supervised!({CodeLease, name: nil})
    admission = start_supervised!({ArtifactAdmission, name: nil})

    file = Path.join(root, "changes.txt")
    File.write!(file, "document\n")
    Stub.set_root(root, root)
    Stub.set_branch(root, @fixture_branch)
    Stub.set_status(root, [])
    on_exit(fn -> Stub.clear(root) end)

    ctx =
      start_editor("document\n",
        file_path: file,
        command_registry: commands,
        keymap_server: keymap,
        capabilities: Capabilities.for_backend(:native_gui)
      )

    host = editor_state(ctx).extension_surfaces.panel_publication
    assert Publication.attached_editor(host) == ctx.editor
    assert :ok = Registry.register(registry, @extension, @root, [])
    assert {:ok, %{source: {:path, @root}} = declaration} = Registry.get(registry, @extension)

    assert {:ok, _runtime} =
             ExtensionSupervisor.start_extension(supervisor, registry, @extension, declaration,
               command_registry: commands,
               keymap: keymap,
               publication_owner: host,
               code_lease: code_lease,
               artifact_admission: admission
             )

    assert {:ok, modules} = ArtifactAdmission.source_modules(@source, server: admission)
    assert MingaGitExtended in modules
    actions = assert_admitted_shortcuts(sdk_version)
    assert {:ok, keys} = KeyParser.parse("g g")

    assert {:command, :git_status_toggle, _} =
             Bindings.lookup_sequence(Active.leader_trie(keymap), keys)

    opened = send_keys_sync(ctx, "<Space>gg")
    assert %{id: @sidebar, visible?: true, focused?: true} = Sidebar.active_in_editor(opened)
    assert_refresh_offered(await_snapshot(ctx, :empty, @clean_status))

    entries = [%StatusEntry{path: "changes.txt", status: :modified, staged: false}]

    with_action_trace(ctx.editor, fn ->
      Stub.set_status(root, entries)
      assert_one_key_action(ctx, ?r, actions.refresh)
      ready = await_snapshot(ctx, :ready)
      assert_refresh_offered(ready)
      assert Enum.any?(ready.rows, &match?(%{id: "unstaged:changes.txt"}, &1))
      assert_loading_offered(ctx.editor)

      Stub.set_status_error(root, "could not read index")
      assert_one_key_action(ctx, ?r, actions.refresh)
      assert_refresh_offered(await_snapshot(ctx, :error))

      assert_one_key_action(ctx, ?q, actions.close)
      assert %{visible?: false, focused?: false} = Sidebar.get(host, @sidebar)
      refute match?(%{id: @sidebar}, Sidebar.active_in_editor(editor_state(ctx)))
    end)

    Stub.set_status(root, entries)
    reopened = send_keys_sync(ctx, "<Space>gg")
    assert %{id: @sidebar, visible?: true, focused?: true} = Sidebar.active_in_editor(reopened)
    assert_refresh_offered(await_snapshot(ctx, :ready))

    if sdk_version == "0.3.0", do: assert_user_unbind_does_not_restore_raw(ctx, keymap, root)
  end

  defp assert_user_unbind_does_not_restore_raw(ctx, keymap, root) do
    assert :ok = Active.unbind(keymap, @scope, "q")
    editor = ctx.editor

    with_action_trace(editor, fn ->
      after_q = send_key_sync(ctx, ?q)
      await_traces(editor)

      refute_received {:trace, ^editor, :call,
                       {MingaGitExtended.StatusSidebar, :handle_action, _}}

      assert %{id: @sidebar, visible?: true, focused?: true} = Sidebar.active_in_editor(after_q)
      assert %{pending: :macro_register} = MingaEditor.Editing.mode_state(after_q)

      cancelled = send_key_sync(ctx, 27)
      refute Editing.owns_next_key?(cancelled)
      assert %{id: @sidebar, visible?: true, focused?: true} = Sidebar.active_in_editor(cancelled)

      Stub.set_status(root, [])
      assert_one_key_action(ctx, ?r, "refresh")
      assert_refresh_offered(await_snapshot(ctx, :empty, @clean_status))
    end)
  end

  defp assert_admitted_shortcuts(sdk_version) do
    schema = apply(MingaGitExtended, :__keybind_schema__, [])
    focused = Enum.filter(schema, &match?({{{:sidebar, @sidebar}, :normal}, _, _, _, _}, &1))

    case sdk_version do
      "0.2.2" ->
        assert focused == []
        %{refresh: "key", close: "key"}

      "0.3.0" ->
        admitted =
          focused
          |> Enum.map(fn {_, key, _, _, opts} -> {key, opts[:sidebar_action]} end)
          |> Enum.sort()

        assert admitted == [{"q", "close"}, {"r", "refresh"}]
        %{refresh: "refresh", close: "close"}

      other ->
        flunk("This witness expects Minga SDK 0.2.2 or 0.3.0; host reported #{other}")
    end
  end

  defp await_snapshot(ctx, status, expected_message \\ nil) do
    state =
      wait_until(
        ctx,
        fn state ->
          case state.extension_surfaces.displayed_sidebar_offer do
            %{slot: %{value: %{id: @sidebar, snapshot: %{status: ^status, message: message}}}} ->
              is_nil(expected_message) or message == expected_message

            _pending ->
              false
          end
        end,
        message: "Git Status did not acknowledge its #{status} frame #{inspect(expected_message)}"
      )

    state.extension_surfaces.displayed_sidebar_offer.slot.value.snapshot
  end

  defp assert_refresh_offered(snapshot),
    do: assert(Enum.any?(snapshot.controls, &match?(%{action_id: "refresh", flags: 0}, &1)))

  defp with_action_trace(editor, work) do
    session = :trace.session_create(__MODULE__, self(), [])

    try do
      assert 1 = :trace.function(session, @action_mfa, true, [:global])
      assert 1 = :trace.function(session, @snapshot_mfa, true, [:global])
      assert 1 = :trace.process(session, editor, true, [:call])
      work.()
    after
      :trace.session_destroy(session)
    end
  end

  defp assert_loading_offered(editor) do
    await_traces(editor)

    assert_received {:trace, ^editor, :call,
                     {Sidebar, :publish_snapshot,
                      [@source, @sidebar, %{status: :loading} = loading]}}

    assert_refresh_offered(loading)
  end

  defp await_traces(editor) do
    ref = :erlang.trace_delivered(editor)
    assert_receive {:trace_delivered, ^editor, ^ref}
  end

  defp assert_one_key_action(%{editor: editor} = ctx, key, action) do
    send_key_sync(ctx, key)
    await_traces(editor)

    assert_received {:trace, ^editor, :call,
                     {MingaGitExtended.StatusSidebar, :handle_action, [_, ^action, context]}}

    if action == "key", do: assert(%{codepoint: ^key, modifiers: 0} = context)

    refute_received {:trace, ^editor, :call, {MingaGitExtended.StatusSidebar, :handle_action, _}}
  end
end
