defmodule FreechatWeb.Params do
  @moduledoc """
  Shared request and LiveView event parameter validation helpers.
  """

  @doc """
  Recursively verifies that all binary keys, values, and list elements in `value`
  are valid UTF-8 strings. Non-binary scalar values are treated as valid.
  """
  @spec valid_utf8?(term()) :: boolean()
  def valid_utf8?(value) when is_binary(value), do: String.valid?(value)

  def valid_utf8?(value) when is_map(value) do
    Enum.all?(value, fn {k, v} -> valid_utf8?(k) and valid_utf8?(v) end)
  end

  def valid_utf8?(value) when is_list(value) do
    Enum.all?(value, &valid_utf8?/1)
  end

  def valid_utf8?(_value), do: true
end
