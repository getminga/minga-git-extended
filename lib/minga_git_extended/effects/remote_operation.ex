defmodule MingaGitExtended.Effects.RemoteOperation do
  @moduledoc "Runs a remote Git action against the repository captured by its command or retry."
  @behaviour MingaEditor.Extension.AsyncJob.Handler

  alias Minga.Git
  alias MingaEditor.Extension.AsyncJob
  alias MingaEditor.Extension.EditorAPI
  alias MingaEditor.Extension.Notification

  @notification_id :remote_feedback
  @auto_dismiss_ms 3_000

  @type operation :: :push | :pull | :fetch | :pull_and_retry
  @typep args :: {String.t(), operation(), module()}
  @typep command_result :: EditorAPI.state() | {:schedule, EditorAPI.state(), AsyncJob.t()}

  @doc "Returns the local notification id used for remote operation feedback."
  @spec notification_id() :: atom()
  def notification_id, do: @notification_id

  @spec propose(EditorAPI.state(), String.t(), operation(), module()) :: command_result()
  def propose(state, root, operation, git \\ Git) do
    case AsyncJob.propose(state, __MODULE__, {root, operation, git},
           key: :remote,
           scope: :workspace,
           timeout_ms: 120_000,
           activity: :git_syncing,
           busy_message: "A repository job is already running"
         ) do
      {:ok, job} ->
        {:schedule, state, job}

      {:error, reason} ->
        EditorAPI.notice(state, "Git operation not scheduled: #{inspect(reason)}")
    end
  end

  @impl true
  @spec run(args()) :: {:ok, :ok} | {:error, term()}
  def run({root, operation, git}) do
    case perform(root, operation, git) do
      :ok -> {:ok, :ok}
      {:error, _reason} = error -> error
    end
  after
    git.refresh_status(root)
  end

  @impl true
  @spec on_start(EditorAPI.state(), args()) :: EditorAPI.state()
  def on_start(state, {_root, operation, _git}) do
    state
    |> Notification.dismiss(@notification_id)
    |> EditorAPI.notice(progress_message(operation))
  end

  @impl true
  @spec on_result(EditorAPI.state(), AsyncJob.Handler.outcome(), args()) :: EditorAPI.state()
  def on_result(state, {:completed, :ok}, {_root, operation, _git}) do
    Notification.publish(state, success_message(operation),
      id: @notification_id,
      level: :success,
      auto_dismiss_ms: @auto_dismiss_ms,
      notice?: true
    )
  end

  def on_result(state, {:failed, :timeout}, {root, operation, git}) do
    git.refresh_status(root)

    Notification.publish(state, "#{operation_name(operation)} timed out",
      id: @notification_id,
      level: :error,
      notice?: true
    )
  end

  def on_result(state, {:failed, reason}, {root, operation, git}) do
    message = "#{operation_name(operation)} failed: #{format_reason(reason)}"
    actions = retry_actions(state, root, operation, reason, git)

    Notification.publish(state, message,
      id: @notification_id,
      level: :error,
      actions: actions,
      notice?: true
    )
  end

  def on_result(state, {:canceled, _reason}, {root, _operation, git}) do
    git.refresh_status(root)

    Notification.publish(state, "Git operation canceled",
      id: @notification_id,
      level: :error,
      notice?: true
    )
  end

  @spec perform(String.t(), operation(), module()) :: :ok | {:error, term()}
  defp perform(root, :push, git), do: git.push(root)
  defp perform(root, :pull, git), do: git.pull(root)
  defp perform(root, :fetch, git), do: git.fetch_remotes(root)

  defp perform(root, :pull_and_retry, git) do
    case git.pull(root) do
      :ok -> git.push(root)
      {:error, reason} -> {:error, "pull failed: #{format_reason(reason)}"}
    end
  end

  @spec retry_actions(EditorAPI.state(), String.t(), operation(), term(), module()) :: [
          Notification.action_spec()
        ]
  defp retry_actions(state, root, :push, reason, git) when is_binary(reason) do
    if String.contains?(String.downcase(reason), [
         "non-fast-forward",
         "fetch first",
         "remote contains work",
         "tip of your current branch is behind"
       ]) do
      case AsyncJob.propose(state, __MODULE__, {root, :pull_and_retry, git},
             key: :remote,
             scope: :workspace,
             timeout_ms: 120_000,
             activity: :git_syncing,
             busy_message: "A repository job is already running"
           ) do
        {:ok, job} ->
          [
            %{
              id: "pull_and_retry",
              label: "Pull and retry",
              letter: "r",
              dispatch: {:job, job}
            }
          ]

        {:error, _reason} ->
          []
      end
    else
      []
    end
  end

  defp retry_actions(_state, _root, _operation, _reason, _git), do: []

  @spec format_reason(term()) :: String.t()
  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)

  @spec progress_message(operation()) :: String.t()
  defp progress_message(:push), do: "Pushing…"
  defp progress_message(:pull), do: "Pulling…"
  defp progress_message(:fetch), do: "Fetching…"
  defp progress_message(:pull_and_retry), do: "Pulling and retrying…"

  @spec success_message(operation()) :: String.t()
  defp success_message(:push), do: "Pushed"
  defp success_message(:pull), do: "Pulled"
  defp success_message(:fetch), do: "Fetched"
  defp success_message(:pull_and_retry), do: "Pushed"

  @spec operation_name(operation()) :: String.t()
  defp operation_name(:push), do: "Push"
  defp operation_name(:pull), do: "Pull"
  defp operation_name(:fetch), do: "Fetch"
  defp operation_name(:pull_and_retry), do: "Pull and retry"
end
