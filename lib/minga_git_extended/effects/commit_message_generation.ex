defmodule MingaGitExtended.Effects.CommitMessageGeneration do
  @moduledoc "Generates a commit message from the staged diff of the captured repository."
  @behaviour MingaEditor.Extension.AsyncJob.Handler

  alias Minga.Git
  alias MingaEditor.Extension.AsyncJob
  alias MingaEditor.Extension.EditorAPI
  alias MingaGitExtended.Git.CommitMessageGenerator
  alias MingaGitExtended.UI.Prompt.GitCommit

  @typep dependencies :: {module(), module()}
  @typep origin_target :: {String.t() | nil, String.t() | nil}
  @typep job_args :: {String.t(), dependencies(), origin_target()}
  @type command_result :: EditorAPI.state() | {:schedule, EditorAPI.state(), AsyncJob.t()}

  @spec propose(EditorAPI.state(), String.t(), dependencies()) :: command_result()
  def propose(state, root, dependencies \\ {Git, CommitMessageGenerator}) do
    origin = origin_target(state)

    case AsyncJob.propose(state, __MODULE__, {root, dependencies, origin},
           key: :commit_message,
           scope: :active_path_or_workspace,
           timeout_ms: 15_000,
           busy_message: "A repository job is already running"
         ) do
      {:ok, job} ->
        {:schedule, state, job}

      {:error, reason} ->
        EditorAPI.notice(state, "Commit message not scheduled: #{inspect(reason)}")
    end
  end

  @impl true
  @spec run(job_args()) :: {:ok, String.t()} | {:error, String.t()}
  def run({root, {git, generator}, _origin}) do
    case git.diff(root, staged: true) do
      {:ok, ""} -> {:error, "Nothing staged to generate a message for"}
      {:ok, diff} -> generator.generate(diff)
      {:error, reason} -> {:error, "Failed to read staged diff: #{reason}"}
    end
  end

  @impl true
  @spec on_start(EditorAPI.state(), job_args()) :: EditorAPI.state()
  def on_start(state, _args), do: EditorAPI.notice(state, "Generating commit message…")

  @impl true
  @spec on_result(EditorAPI.state(), AsyncJob.Handler.outcome(), job_args()) ::
          EditorAPI.state()
  def on_result(state, {:completed, message}, {root, _deps, origin}) when is_binary(message) do
    if origin_target(state) == origin do
      GitCommit.suggest(state, root, message)
    else
      EditorAPI.notice(state, "Commit message result ignored after repository changed")
    end
  end

  def on_result(state, {:failed, :timeout}, _args),
    do: EditorAPI.notice(state, "Commit message generation timed out")

  def on_result(state, {:failed, reason}, _args) when is_binary(reason),
    do: EditorAPI.notice(state, reason)

  def on_result(state, {:failed, reason}, _args),
    do: EditorAPI.notice(state, "Commit message generation failed: #{inspect(reason)}")

  def on_result(state, {:canceled, _reason}, _args),
    do: EditorAPI.notice(state, "Commit message generation canceled")

  @impl true
  @spec on_stale(EditorAPI.state(), atom(), job_args()) :: EditorAPI.state()
  def on_stale(state, :scope_changed, _args),
    do: EditorAPI.notice(state, "Commit message result ignored after repository changed")

  def on_stale(state, _reason, _args), do: state

  @spec origin_target(EditorAPI.state()) :: origin_target()
  defp origin_target(state) do
    {EditorAPI.active_path(state), EditorAPI.project_root(state)}
  end
end
