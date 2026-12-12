defmodule Freechat.Accounts.Scope do
  @moduledoc """
  Authenticated caller scope shared across Phoenix LiveView and SSH TUI sessions.
  """

  alias Freechat.Accounts.User

  defstruct user: nil

  @type t :: %__MODULE__{user: User.t() | nil}

  @doc """
  Builds a `%Scope{}` for the given user, or `nil` for an anonymous scope.
  """
  @spec for_user(User.t() | nil) :: t()
  def for_user(%User{} = user), do: %__MODULE__{user: user}
  def for_user(nil), do: %__MODULE__{user: nil}
end
