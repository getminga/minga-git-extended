defmodule MingaGitExtended.HostKeybindings do
  @moduledoc false

  defmacro __before_compile__(_env) do
    quote do
      defoverridable __keybind_schema__: 0

      def __keybind_schema__ do
        MingaGitExtended.HostKeybindings.for_host(super())
      end
    end
  end

  @host_sdk Minga.Extension.Sdk

  @doc "Admits only the packaged key bindings the running host supports."
  @spec for_host([Minga.Extension.keybind_spec()]) :: [Minga.Extension.keybind_spec()]
  def for_host(bindings) do
    legacy_brackets? =
      Code.ensure_loaded?(Minga.Keymap.Active) and
        not function_exported?(Minga.Keymap.Active, :leader_trie, 2)

    focused_shortcuts? = focused_shortcuts?()

    if legacy_brackets? or not focused_shortcuts? do
      Enum.reject(bindings, fn binding ->
        (legacy_brackets? and bracket_binding?(binding)) or
          (not focused_shortcuts? and status_shortcut?(binding))
      end)
    else
      bindings
    end
  end

  @spec focused_shortcuts?() :: boolean()
  defp focused_shortcuts? do
    Code.ensure_loaded?(@host_sdk) and
      function_exported?(@host_sdk, :version, 0) and
      Version.match?(apply(@host_sdk, :version, []), "~> 0.3.0")
  end

  @spec status_shortcut?(Minga.Extension.keybind_spec()) :: boolean()
  defp status_shortcut?({{{:sidebar, "source_control"}, :normal}, _, command, _, _}),
    do: command in [:git_status_close, :git_status_refresh]

  defp status_shortcut?(_binding), do: false

  @spec bracket_binding?(Minga.Extension.keybind_spec()) :: boolean()
  defp bracket_binding?({{:editor, :normal}, <<key, ?\s, _::binary>>, _, _, _}),
    do: key in [?[, ?]]

  defp bracket_binding?(_binding), do: false
end
