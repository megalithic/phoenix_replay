defmodule PhoenixReplay.Web.Live.ReplayComponent do
  @moduledoc """
  Stands in for a recorded LiveComponent in the replay frame.

  `PhoenixReplay.Web.Rendering.rewrite/2` puts it in place of each component,
  so the frame renders the original module's template with the assigns the
  parent passes merged with the assigns recorded for that component, and
  its recorded streams and uploads; a stream or upload the recording lacks
  renders empty. Slots always come from the parent: recordings store their
  render functions only as `PhoenixReplay.Recording.Runtime` structs. The
  frame refreshes it with `send_update/3` after every seek. Events from the
  recorded template are ignored.
  """

  use Phoenix.LiveComponent

  alias PhoenixReplay.Web.Rendering

  @replay_keys [:__replay_module__, :__replay_id__, :__replay_states__]

  @doc "Assigns that route a component through this replay component."
  @spec replay_assigns(module(), term(), Rendering.states()) :: map()
  def replay_assigns(module, id, states) do
    %{__replay_module__: module, __replay_id__: id, __replay_states__: states}
  end

  @impl true
  def update(assigns, socket) do
    replay = Map.merge(Map.take(socket.assigns, @replay_keys), Map.take(assigns, @replay_keys))
    %{__replay_module__: module, __replay_id__: id, __replay_states__: states} = replay

    passed =
      assigns
      |> Map.drop(@replay_keys)
      |> Map.reject(fn {key, value} -> key == :id and value == {module, id} end)

    recorded = states |> Map.get({module, id}, %{}) |> Map.reject(&slot?/1)

    {:ok,
     socket
     |> assign(replay)
     |> assign(passed |> Map.merge(recorded) |> Rendering.assignable())
     |> Rendering.put_streams_and_uploads(recorded)}
  end

  defp slot?({_key, [%{__slot__: _} | _]}), do: true
  defp slot?(_assign), do: false

  @impl true
  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl true
  def render(%{__replay_module__: module} = assigns) do
    {assigns, check} = Rendering.fill_streams_and_uploads(module, assigns)

    case Rendering.check_error(check) do
      nil ->
        assigns |> module.render() |> Rendering.rewrite(assigns.__replay_states__)

      message ->
        assigns = assign(assigns, :message, message)

        ~H"""
        <div
          data-replay-error
          style="padding: 0.5rem; color: #737373; border: 1px dashed #d4d4d4;"
        >
          Replay could not redraw {inspect(@__replay_module__)} here: {@message}. The replay
          drew this box, not the recorded page.
        </div>
        """
    end
  end
end
