defmodule PhoenixReplay.Test.RaisingSanitizer do
  @moduledoc "Sanitizer that raises on assigns or params holding a count of 2, as a broken custom sanitizer would."

  @behaviour PhoenixReplay.Sanitizer

  alias PhoenixReplay.Sanitizer.Default

  @impl true
  def sanitize_assigns(%{count: 2}), do: raise("broken sanitizer")
  def sanitize_assigns(assigns), do: Default.sanitize_assigns(assigns)

  @impl true
  def sanitize_params(%{"count" => "2"}), do: raise("broken sanitizer")
  def sanitize_params(params), do: Default.sanitize_params(params)
end
