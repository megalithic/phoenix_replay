defmodule PhoenixReplay.Test.RaisingSanitizer do
  @moduledoc """
  Sanitizer that fails as a broken custom sanitizer would: it raises on a
  count of 2 or a fresh `PhoenixReplay.Test.Live.Form`, throws on a count of
  -1 and exits on a flash.
  """

  @behaviour PhoenixReplay.Sanitizer

  alias PhoenixReplay.Sanitizer.Default

  @impl true
  def sanitize_assigns(%{count: 2}), do: raise("broken sanitizer")
  def sanitize_assigns(%{name: "", password: ""}), do: raise("broken sanitizer")
  def sanitize_assigns(%{count: -1}), do: throw(:broken_sanitizer)
  def sanitize_assigns(%{flash: flash}) when flash != %{}, do: exit(:broken_sanitizer)
  def sanitize_assigns(assigns), do: Default.sanitize_assigns(assigns)

  @impl true
  def sanitize_params(%{"count" => "2"}), do: raise("broken sanitizer")
  def sanitize_params(params), do: Default.sanitize_params(params)
end
