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

  @doc "Lets older Minga hosts keep supplying the bracket keys without changing the cached package."
  @spec for_host([Minga.Extension.keybind_spec()]) :: [Minga.Extension.keybind_spec()]
  def for_host(bindings) do
    if Code.ensure_loaded?(Minga.Keymap.Active) and
         not function_exported?(Minga.Keymap.Active, :leader_trie, 2) do
      Enum.reject(bindings, &bracket_binding?/1)
    else
      bindings
    end
  end

  @spec bracket_binding?(Minga.Extension.keybind_spec()) :: boolean()
  defp bracket_binding?({{:editor, :normal}, <<key, ?\s, _::binary>>, _, _, _}),
    do: key in [?[, ?]]

  defp bracket_binding?(_binding), do: false
end
