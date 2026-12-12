defmodule FreechatWeb.ErrorHTML do
  @moduledoc """
  Renders HTML error pages.
  """

  use FreechatWeb, :html

  def render(template, _assigns) do
    Phoenix.Controller.status_message_from_template(template)
  end
end
