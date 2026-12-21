defmodule Freechat.UUID do
  @moduledoc """
  Strict canonical 36-byte UUID string validation helper.

  Rejects raw 16-byte binaries that `Ecto.UUID.cast/1` otherwise accepts as valid UUIDs.
  """

  @doc """
  Casts a canonical 36-byte UUID string (e.g. `"550e8400-e29b-41d4-a716-446655440000"`).

  Returns `:error` for raw 16-byte binaries, malformed strings, or non-binary terms.
  """
  @spec cast(term()) :: {:ok, Ecto.UUID.t()} | :error
  def cast(<<_::binary-size(36)>> = id), do: Ecto.UUID.cast(id)
  def cast(_), do: :error
end
