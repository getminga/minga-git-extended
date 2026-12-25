defmodule MingaGitExtended.CommandsCommitTest do
  use ExUnit.Case, async: false

  alias Minga.Buffer
  alias Minga.Extension.CallbackInvoker
  alias Minga.Extension.CodeLease
  alias Minga.Git.Stub
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Extension.AsyncJob
  alias MingaEditor.MinibufferData
  alias MingaEditor.PromptUI
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaGitExtended.Commands
  alias MingaGitExtended.StatusSidebar
  alias MingaGitExtended.UI.Prompt.GitCommit

  @source {:extension, :minga_git_extended}
  @timeout 2_000
  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    events_registry = :"#{__MODULE__}.Events.#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: events_registry})
    task_supervisor = start_supervised!(Task.Supervisor)
    scheduler = start_supervised!({EffectScheduler, task_supervisor: task_supervisor})
    :ok = EffectScheduler.attach(scheduler, self())
    StatusSidebar.reset_cache()

    state = TestHelpers.base_state(events_registry: events_registry, effect_scheduler: scheduler)
    :ok = CodeLease.activate_source(@source, [Commands, StatusSidebar, GitCommit])

    on_exit(fn ->
      StatusSidebar.reset_cache()
      {:ok, token} = CodeLease.quiesce_source(@source)
      :ok = CodeLease.complete_unload(token)
    end)

    path = Path.join(root, "current.txt")
    File.write!(path, "tracked text\n")
    :ok = Buffer.open(state.workspace.buffers.active, path)
    on_exit(fn -> Stub.clear(path) end)

    %{state: state, scheduler: scheduler, path: path}
  end

  test "commit and amend resolve the repository off the editor process and open prompts", ctx do
    :ok = Stub.set_root(ctx.path, ctx.tmp_dir)

    commit_state = run_command(ctx.state, ctx.scheduler, :git_commit_open)
    assert PromptUI.open?(commit_state)
    assert MinibufferData.from_state(commit_state).prompt == "Commit message: "

    amend_state = run_command(ctx.state, ctx.scheduler, :git_amend_open)
    assert PromptUI.open?(amend_state)
    assert MinibufferData.from_state(amend_state).prompt == "Amend message: "
  end

  test "commit and amend identify a file outside any repository", ctx do
    for command <- [:git_commit_open, :git_amend_open] do
      result = run_command(ctx.state, ctx.scheduler, command)
      assert NoticeWorkflow.message(result) == "Not in a git repository"
      refute PromptUI.open?(result)
    end
  end

  defp run_command(state, scheduler, command) do
    case CallbackInvoker.invoke(@source, Commands, :execute, [state, command], :command) do
      {:ok, {:schedule, next_state, job}} ->
        next_state = AsyncJob.submit(next_state, @source, job)

        assert_receive {:effect_lifecycle, %Outcome{value: :running} = running}, @timeout
        {started, _outcome} = AsyncJob.apply(next_state, running)

        assert_receive {:effect_result, ^scheduler, %Outcome{} = outcome}, @timeout
        assert :ok = EffectScheduler.claim(scheduler, outcome)
        {finished, terminal} = AsyncJob.apply(started, outcome)
        EffectScheduler.finalize(scheduler, terminal)
        _ordered = EffectScheduler.stats(scheduler)
        finished

      {:ok, next_state} ->
        next_state
    end
  end
end
