defmodule PhoenixReplay.Web.Live.FrameTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest

  alias PhoenixReplay.Recording.{Event, Runtime, Timeline}
  alias PhoenixReplay.Storage
  alias PhoenixReplay.Test.{Fixtures, Sessions}
  alias PhoenixReplay.Web.Player.Channel

  @endpoint PhoenixReplay.Test.Endpoint

  setup context do
    on_exit(fn -> Storage.clear(Fixtures.storage()) end)
    Sessions.setup_sessions(context)
  end

  defp save(recording) do
    Storage.save(Fixtures.storage(), recording)
    recording
  end

  defp seek(channel, index) do
    Channel.seek(channel, index)
  end

  defmodule ChangesetForm do
    use Phoenix.Component

    def render(assigns) do
      ~H"""
      <.form for={@form} id="changeset-form">
        <input
          name={@form[:email].name}
          value={@form[:email].value}
          {Phoenix.HTML.Form.input_validations(@form, :email)}
        />
        <p :for={{message, _opts} <- @form[:email].errors}>{message}</p>
      </.form>
      """
    end
  end

  test "replays a stored form whose changeset validated a regex" do
    regex = ~r/@example\.com$/i

    changeset =
      {%{email: nil}, %{email: :string}}
      |> Ecto.Changeset.cast(%{"email" => "other@elsewhere.com"}, [:email])
      |> Ecto.Changeset.validate_required([:email])
      |> Ecto.Changeset.validate_length(:email, min: 5, max: 80)
      |> Ecto.Changeset.validate_format(:email, regex)

    form = Phoenix.Component.to_form(changeset, as: :user, action: :validate)

    recording = %{
      Fixtures.counter_recording(id: "regex-form", clicks: 0)
      | view: ChangesetForm,
        events: [
          %Event{at: 0, type: :render, data: %{assigns: %{form: form, worker: self()}}}
        ]
    }

    save(recording)
    assert {:ok, stored} = Storage.fetch(Fixtures.storage(), recording.id)
    [%{data: %{assigns: %{form: stored_form, worker: worker}}}] = stored.events
    assert stored_form.impl == Phoenix.HTML.FormData.Ecto.Changeset

    assert [email: {:format, stored_regex}, email: {:length, _opts}] =
             stored_form.source.validations

    assert stored_regex == %{regex | re_pattern: nil}
    assert inspect(stored_regex) == inspect(regex)
    assert worker == %Runtime{kind: :pid, inspect: inspect(self())}

    {:ok, _view, html} = live(build_conn(), "/replay/regex-form/frame")
    assert html =~ ~s(name="user[email]")
    assert html =~ ~s(value="other@elsewhere.com")
    assert html =~ "has invalid format"
    assert html =~ ~s(minlength="5")
    assert html =~ ~s(maxlength="80")
    assert html =~ " required"
    refute html =~ "Replay could not redraw"

    {:ok, player, _html} = live(build_conn(), "/replay/regex-form")
    player |> element(~s(button[role="tab"]), "State") |> render_click()
    assert has_element?(player, ~s([data-assign="worker"]), inspect(worker))
    assert has_element?(player, ~s([data-assign="form"]), "Phoenix.HTML.Form")
    refute render(player) =~ "Inspect.Error"

    output =
      ExUnit.CaptureIO.capture_io(fn ->
        Mix.Tasks.PhoenixReplay.Show.run(["regex-form", "--at", "0"])
      end)

    assert output =~ "worker: #{inspect(self())}"
    refute output =~ "PhoenixReplay.Recording.Runtime"
    assert output =~ "Phoenix.HTML.Form"
    assert output =~ "other@elsewhere.com"
    refute output =~ "#Inspect.Error"
  end

  test "replays client state through replay_render/1, back and forth" do
    save(%PhoenixReplay.Recording{
      id: "client",
      view: PhoenixReplay.Test.Live.ClientSearch,
      connected_at: 0,
      events: [
        %Event{at: 0, type: :mount, data: %{assigns: %{}}},
        # The live view renders without a query: the browser holds it.
        %Event{at: 5, type: :render, data: %{assigns: %{title: "Shop", query: nil}}},
        %Event{
          at: 300,
          type: :state,
          data: %{
            span: 200,
            entries: [[0, "search", %{"query" => "sh"}], [200, "search", %{"page" => 2}]]
          }
        },
        %Event{
          at: 400,
          type: :state,
          data: %{span: 0, entries: [[0, "search", %{"query" => "shoes"}]]}
        }
      ]
    })

    {:ok, view, html} = live(build_conn(), "/replay/client/frame?channel=c-state")
    assert html =~ "<h1>Shop</h1>"
    refute html =~ "value="

    # The entries land at 100, 300 and 400 ms: indexes 2, 3 and 4.
    seek("c-state", 2)
    assert render(view) =~ ~s(value="sh")
    refute render(view) =~ ~s(<span id="page">2</span>)

    seek("c-state", 4)
    html = render(view)
    assert html =~ ~s(value="shoes")
    assert html =~ ~s(<span id="page">2</span>)

    seek("c-state", 1)
    refute render(view) =~ "value="
  end

  test "hands the frame's script the form values recorded up to each position" do
    inputs = PhoenixReplay.Recording.State.inputs_key()

    recording = Fixtures.counter_recording(id: "typed", clicks: 1)

    typed = %Event{
      at: 3_000,
      type: :state,
      data: %{span: 0, entries: [[0, inputs, %{"#q" => %{"q" => "shoes"}}]]}
    }

    # The replay places state by its time, after the click at 1 s.
    save(%{recording | events: [typed | recording.events]})

    # Before anything was typed there is nothing to put back.
    {:ok, view, _html} = live(build_conn(), "/replay/typed/frame?channel=c-inputs")
    refute_push_event(view, "phx_replay:inputs", %{})

    seek("c-inputs", 4)
    render(view)
    assert_push_event(view, "phx_replay:inputs", %{values: %{"#q" => %{"q" => "shoes"}}})

    # Nothing new to put back: the frame's script is not told again.
    seek("c-inputs", 4)
    render(view)
    refute_push_event(view, "phx_replay:inputs", %{})

    seek("c-inputs", 1)
    render(view)
    assert_push_event(view, "phx_replay:inputs", %{values: values})
    assert values == %{}
  end

  defmodule Replay do
    @moduledoc false
    @behaviour PhoenixReplay.Replay

    @impl true
    def root_attributes(_view, assigns),
      do: %{"data-count" => assigns[:count], "data-none" => nil}
  end

  defp replay_with(module) do
    Application.put_env(:phoenix_replay, :replay, module)
    on_exit(fn -> Application.delete_env(:phoenix_replay, :replay) end)
  end

  test "migrates an older recording's assigns with the app's migrations" do
    # See PhoenixReplay.Test.ReplayMigrations.ClicksToCount.
    save(%PhoenixReplay.Recording{
      id: "renamed",
      view: PhoenixReplay.Test.Live.Counter,
      connected_at: System.system_time(:millisecond),
      events: [
        %Event{at: 0, type: :mount, data: %{assigns: %{}}},
        %Event{at: 5, type: :render, data: %{assigns: %{clicks: 7}}}
      ]
    })

    {:ok, view, _html} = live(build_conn(), "/replay/renamed/frame?channel=c-renamed")
    assert render(view) =~ ~s(<span id="count">7</span>)

    # Made after the migration, a recording is left as it is.
    save(%PhoenixReplay.Recording{
      id: "current",
      view: PhoenixReplay.Test.Live.Counter,
      connected_at: System.system_time(:millisecond),
      code: %{release: nil, modules: %{}, deps: %{}, migration: 20_261_007_120_000},
      events: [
        %Event{at: 0, type: :mount, data: %{assigns: %{}}},
        %Event{at: 5, type: :render, data: %{assigns: %{clicks: 7}}}
      ]
    })

    {:ok, view, _html} = live(build_conn(), "/replay/current/frame?channel=c-current")
    assert render(view) =~ ~s(<span id="count"></span>)
  end

  test "sends the app's root layout rendered with each moment's assigns, when it changes" do
    recording = save(Fixtures.counter_recording(id: "rooted", clicks: 1))

    {:ok, view, _html} = live(build_conn(), "/app/replay/rooted/frame?channel=c-root")

    assert_push_event(view, "phx_replay:root", %{
      layout: layout,
      attributes: %{"data-replay-frame" => "ready"}
    })

    assert layout =~ ~s(<html lang="en" data-count="0">)

    last = length(recording.events) - 1
    seek("c-root", last)
    render(view)
    assert_push_event(view, "phx_replay:root", %{layout: layout})
    assert layout =~ ~s(data-count="1")

    # Unchanged, the frame's script is not told again.
    seek("c-root", last)
    render(view)
    refute_push_event(view, "phx_replay:root", %{})
  end

  test "sends no layout for the dashboard's own, but the app's root attributes" do
    {:ok, view, _html} =
      live(build_conn(), "/replay/#{save(Fixtures.counter_recording(id: "plain")).id}/frame")

    assert_push_event(view, "phx_replay:root", %{
      layout: nil,
      attributes: %{"data-replay-frame" => "ready"}
    })

    replay_with(Replay)
    {:ok, view, _html} = live(build_conn(), "/replay/plain/frame?channel=c-plain")

    assert_push_event(view, "phx_replay:root", %{
      layout: nil,
      attributes: %{"data-count" => "0", "data-none" => nil, "data-replay-frame" => "ready"}
    })
  end

  test "starts at the moment t names, as the player's ?t= does" do
    save(Fixtures.counter_recording(id: "timed", clicks: 2))

    {:ok, _view, html} = live(build_conn(), "/replay/timed/frame?t=1500")
    assert html =~ ~s(<span id="count">1</span>)

    {:ok, _view, html} = live(build_conn(), "/replay/timed/frame?t=99999")
    assert html =~ ~s(<span id="count">2</span>)

    # Before the first render, or not a time: the first render.
    for t <- ["0", "soon"] do
      {:ok, _view, html} = live(build_conn(), "/replay/timed/frame?t=#{t}")
      assert html =~ ~s(<span id="count">0</span>)
    end
  end

  test "marks the replayed page ready, empty or failed" do
    save(Fixtures.counter_recording(id: "marked"))
    {:ok, view, _html} = live(build_conn(), "/replay/marked/frame")
    assert_push_event(view, "phx_replay:root", %{attributes: %{"data-replay-frame" => "ready"}})

    save(%{
      Fixtures.counter_recording(id: "unrenderable")
      | view: PhoenixReplay.Test.Live.Form,
        events: [%Event{at: 0, type: :render, data: %{assigns: %{name: nil}}}]
    })

    {:ok, view, html} = live(build_conn(), "/replay/unrenderable/frame")
    assert html =~ "Replay could not redraw"
    assert_push_event(view, "phx_replay:root", %{attributes: %{"data-replay-frame" => "error"}})

    recording = Fixtures.counter_recording(id: "running")
    :ok = PhoenixReplay.Session.Buffer.open(recording, self(), PhoenixReplay.Config.load())
    on_exit(fn -> PhoenixReplay.Session.Buffer.close("running") end)

    {:ok, view, _html} = live(build_conn(), "/replay/running/frame?channel=c-running")
    assert_push_event(view, "phx_replay:root", %{attributes: %{"data-replay-frame" => "empty"}})

    Channel.load("c-running", recording)
    render(view)
    assert_push_event(view, "phx_replay:root", %{attributes: %{"data-replay-frame" => "ready"}})
  end

  test "renders an assign the recording lacks as nil, and tells the player" do
    # As a session recorded before the template began to read @count.
    save(%PhoenixReplay.Recording{
      id: "older",
      view: PhoenixReplay.Test.Live.Counter,
      connected_at: System.system_time(:millisecond),
      events: [
        %Event{at: 0, type: :mount, data: %{assigns: %{}}},
        %Event{at: 5, type: :render, data: %{assigns: %{other: 1}}}
      ]
    })

    :ok = Channel.subscribe("c-older")
    {:ok, view, _html} = live(build_conn(), "/replay/older/frame?channel=c-older")

    assert_receive {Channel, {:unrecorded, [:count]}}
    html = render(view)
    refute html =~ "Replay could not redraw"
    assert html =~ ~s(<span id="count"></span>)

    # Moving on, it stays unrecorded: the player is not told otherwise.
    seek("c-older", 1)
    render(view)
    refute_receive {Channel, {:unrecorded, _keys}}
  end

  test "tells an export's stage when each position has rendered" do
    save(Fixtures.counter_recording(id: "staged", clicks: 1))

    {:ok, view, _html} = live(build_conn(), "/replay/staged/frame?channel=c-stage&stage=1")
    assert_push_event(view, "phx_replay:shown", %{index: 1})

    seek("c-stage", 3)
    render(view)
    assert_push_event(view, "phx_replay:shown", %{index: 3})

    # The player's frame is not told.
    {:ok, view, _html} = live(build_conn(), "/replay/staged/frame?channel=c-player")
    seek("c-player", 3)
    render(view)
    refute_push_event(view, "phx_replay:shown", %{})
  end

  test "renders the recorded view at each position" do
    save(Fixtures.counter_recording(id: "frame", clicks: 2))
    {:ok, view, html} = live(build_conn(), "/replay/frame/frame?channel=c1")

    assert html =~ ~s(<span id="count">0</span>)
    seek("c1", 5)
    assert render(view) =~ ~s(<span id="count">2</span>)
    seek("c1", 3)
    assert render(view) =~ ~s(<span id="count">1</span>)

    assert view |> element("button", "+") |> render_click() =~ ~s(<span id="count">1</span>)
  end

  test "loads the host stylesheet and the dashboard bundle" do
    save(Fixtures.counter_recording(id: "frame"))
    html = build_conn() |> get("/replay/frame/frame") |> html_response(200)

    assert html =~ ~s(href="/assets/css/app.css")
    # The replayed page is for looking at; see priv/ts/replay/frame.test.ts.
    assert html =~ ~r/<div [^>]*data-phx-main[^>]* inert[ >]/
    assert html =~ ~r|src="/replay/assets/phoenix_live_view-[0-9.]+\.js"|
    assert html =~ ~r|src="/replay/assets/dashboard-[0-9a-f]{8}\.js"|
  end

  test "replays flash messages and clears assigns missing later" do
    recording =
      save(%{
        Fixtures.counter_recording(id: "flash", clicks: 0)
        | events: [
            %Event{
              at: 0,
              type: :render,
              data: %{assigns: %{count: 1, flash: %{"info" => "Saved"}}}
            },
            %Event{at: 1, type: :mount, data: %{assigns: %{count: 2}}}
          ]
      })

    {:ok, view, html} = live(build_conn(), "/replay/#{recording.id}/frame?channel=c2")
    assert html =~ "Saved"

    seek("c2", 1)
    refute render(view) =~ "Saved"
  end

  test "shows a placeholder when the template cannot render" do
    save(%{
      Fixtures.counter_recording(id: "broken")
      | view: PhoenixReplay.Test.Live.Form,
        events: [
          %Event{at: 0, type: :render, data: %{assigns: %{name: "ok", password: ""}}},
          %Event{at: 1, type: :render, data: %{assigns: %{name: nil}}}
        ]
    })

    {:ok, view, html} = live(build_conn(), "/replay/broken/frame?channel=c3")
    assert html =~ "Hello OK"

    seek("c3", 1)
    html = render(view)
    assert html =~ "Replay could not redraw PhoenixReplay.Test.Live.Form"
    assert Process.alive?(view.pid)

    seek("c3", 0)
    assert render(view) =~ "Hello OK"
  end

  test "replays LiveComponent state", %{sessions: sessions} do
    {:ok, cart, _html, id} = Sessions.live(sessions, build_conn(), "/cart")
    for _ <- 1..3, do: cart |> element("#item-pear button") |> render_click()
    assert Sessions.stop(sessions, cart) == :persisted
    {:ok, recording} = Storage.fetch(Fixtures.storage(), id)

    quantities = fn html ->
      for item <- ~w(apple pear), into: %{} do
        [quantity] =
          html
          |> LazyHTML.from_fragment()
          |> LazyHTML.query("#item-#{item} .quantity")
          |> LazyHTML.text()
          |> List.wrap()

        {item, quantity}
      end
    end

    last = length(recording.events) - 1
    {:ok, view, _html} = live(build_conn(), "/replay/#{id}/frame?channel=c4")
    # The frame refreshes components with send_update/3, which it processes
    # after the seek; reading its state waits for that.
    replay_at = fn index ->
      seek("c4", index)
      :sys.get_state(view.pid)
      quantities.(render(view))
    end

    assert replay_at.(last) == %{"apple" => "0", "pear" => "3"}

    after_one_click =
      Enum.find_index(
        recording.events,
        &match?(%{type: :component, data: %{assigns: %{quantity: 1}}}, &1)
      )

    assert replay_at.(after_one_click) == %{"apple" => "0", "pear" => "1"}

    assert view |> element("#item-pear button") |> render_click() =~ "pear"
    assert quantities.(render(view)) == %{"apple" => "0", "pear" => "1"}
  end

  defp texts(html, selector) do
    html |> LazyHTML.from_fragment() |> LazyHTML.query(selector) |> Enum.map(&LazyHTML.text/1)
  end

  test "replays the rows of streams and the entries of uploads", %{sessions: sessions} do
    {:ok, staging, _html, id} = Sessions.live(sessions, build_conn(), "/streamed/staging")
    render_click(staging, "append", %{"name" => "beta"})
    render_click(staging, "prepend", %{"name" => "gamma"})
    render_click(staging, "rename", %{"id" => "alpha", "name" => "ALPHA"})
    render_click(staging, "remove", %{"id" => "beta"})

    for text <- ~w(one two three),
        do: staging |> element("#add-note") |> render_click(%{"text" => text})

    csv =
      file_input(staging, "#upload", :csv, [%{name: "staff.csv", content: "a", type: "text/csv"}])

    {:ok, _reply} = preflight_upload(csv)
    render_click(staging, "reset", %{"name" => "zeta"})
    staging |> element("#clear-notes") |> render_click()

    assert Sessions.stop(sessions, staging) == :persisted
    {:ok, recording} = Storage.fetch(Fixtures.storage(), id)

    # Where each event and what it caused end.
    ends =
      for {{%Event{type: :event}, index}, caused} <- Timeline.interactions(recording.events),
          do: index + length(caused)

    {:ok, view, html} = live(build_conn(), "/replay/#{id}/frame?channel=c-streams")
    assert texts(html, "#rows li") == ["alpha"]
    assert texts(html, ".entry") == []
    assert html =~ ~s(name="csv")
    assert html =~ ~s(name="photo")

    replay_at = fn index ->
      seek("c-streams", index)
      :sys.get_state(view.pid)
      html = render(view)
      {texts(html, "#rows li"), texts(html, "#note-list li"), texts(html, ".entry")}
    end

    assert [
             {~w(alpha beta), [], []},
             {~w(gamma alpha beta), [], []},
             {~w(gamma ALPHA beta), [], []},
             {~w(gamma ALPHA), [], []},
             {~w(gamma ALPHA), ~w(one), []},
             {~w(gamma ALPHA), ~w(two one), []},
             {~w(gamma ALPHA), ~w(three two), ["staff.csv"]},
             {~w(zeta), ~w(three two), ["staff.csv"]},
             {~w(zeta), [], ["staff.csv"]}
           ] == Enum.map(ends, replay_at)

    # Back from the end, the page shows the rows as they were then.
    assert replay_at.(Enum.at(ends, 1)) == {~w(gamma alpha beta), [], []}
  end

  test "renders an upload a sanitizer left unusable as empty" do
    # As a sanitizer that kept only the entries recorded it.
    save(%PhoenixReplay.Recording{
      id: "sanitized-upload",
      view: PhoenixReplay.Test.Live.Staging,
      connected_at: System.system_time(:millisecond),
      events: [
        %Event{at: 0, type: :mount, data: %{assigns: %{}}},
        %Event{at: 5, type: :render, data: %{assigns: %{}, uploads: %{csv: %{entries: []}}}}
      ]
    })

    :ok = Channel.subscribe("c-sanitized")
    {:ok, _view, html} = live(build_conn(), "/replay/sanitized-upload/frame?channel=c-sanitized")

    assert_receive {Channel, {:unrecorded, [{:uploads, :csv}, {:streams, :rows}]}}
    refute html =~ "Replay could not redraw"
    assert html =~ ~s(name="csv")
  end

  test "loads a recording whose streams and uploads are malformed" do
    upload = %{
      ref: "u",
      accept: ".csv",
      max_entries: 2,
      max_file_size: 100,
      auto_upload?: false,
      errors: [],
      entries: []
    }

    entry = %{
      ref: "0",
      client_name: "a.csv",
      client_size: 1,
      client_type: "text/csv",
      progress: 0,
      preflighted?: false,
      valid?: true,
      done?: false,
      cancelled?: false
    }

    insert = %{dom_id: "row-x", at: -1, limit: nil, update_only: false, item: %{name: "x"}}
    ops = %{reset?: false, deletes: [], inserts: [insert]}

    malformed = [
      %{streams: %URI{}, uploads: %URI{}},
      %{streams: %{rows: %{}}, uploads: [:x]},
      %{streams: %{rows: %{ops | inserts: [insert | :bad]}}},
      %{streams: %{rows: %{ops | deletes: ["row-x" | :bad]}}},
      %{streams: %{rows: %{ops | inserts: [%{insert | dom_id: <<255>>}]}}},
      %{streams: %{<<255>> => ops}, uploads: %{<<255>> => upload}},
      %{uploads: %{csv: %{upload | entries: [entry]}}},
      %{uploads: %{csv: %{upload | entries: [entry | :bad]}}},
      %{uploads: %{csv: %{upload | errors: [{"0", :too_large} | :bad]}}},
      %{uploads: %{csv: %{upload | entries: [%URI{}]}}},
      %{uploads: %{csv: %{upload | accept: {:safe, [:bad]}}}},
      %{uploads: %{csv: %{upload | ref: <<255>>}}},
      %{uploads: %{csv: %{upload | entries: [%{entry | client_name: <<255>>}]}}},
      %{assigns: %{streams: %{rows: :bad}, uploads: :bad}}
    ]

    renders =
      for {data, at} <- Enum.with_index(malformed, 1) do
        %Event{at: at, type: :render, data: Map.merge(%{assigns: %{}}, data)}
      end

    components =
      for {data, at} <- Enum.with_index(malformed, 100) do
        data = data |> Map.merge(%{module: PhoenixReplay.Test.Live.Notes, id: "notes"})
        data = if Map.has_key?(data, :assigns), do: data, else: Map.put(data, :assigns, %{})
        %Event{at: at, type: :component, data: data}
      end

    events =
      Enum.concat([
        [%Event{at: 0, type: :mount, data: %{assigns: %{}}}],
        renders,
        components,
        [
          %Event{
            at: 200,
            type: :component,
            data: %{module: PhoenixReplay.Test.Live.Notes, id: "notes", streams: %{notes: ops}}
          },
          %Event{at: 300, type: :render, data: %{assigns: %{}, streams: %{rows: ops}}}
        ]
      ])

    save(%PhoenixReplay.Recording{
      id: "malformed-streams",
      view: PhoenixReplay.Test.Live.Staging,
      connected_at: System.system_time(:millisecond),
      events: events
    })

    {:ok, view, html} = live(build_conn(), "/replay/malformed-streams/frame?channel=c-malformed")
    assert html =~ ~s(name="csv")

    for index <- 0..(length(events) - 1) do
      seek("c-malformed", index)
      :sys.get_state(view.pid)
      html = render(view)
      assert html =~ ~s(name="csv"), "at event #{index}"
      refute html =~ "Replay could not redraw", "at event #{index}"
    end

    assert texts(render(view), "#rows li") == ["x"]

    {:ok, player, _html} = live(build_conn(), "/replay/malformed-streams")
    player |> element(~s(button[role="tab"]), "State") |> render_click()

    for index <- 0..(length(events) - 1) do
      assert render_click(player, "seek", %{"index" => "#{index}"}) =~ "malformed-streams"
    end
  end

  test "renders streams and uploads a recording lacks as empty, and tells the player",
       %{sessions: sessions} do
    # Recorded without `streams: true` and `uploads: true`.
    {:ok, staging, _html, id} = Sessions.live(sessions, build_conn(), "/staging")
    render_click(staging, "append", %{"name" => "beta"})
    staging |> element("#add-note") |> render_click(%{"text" => "one"})
    assert Sessions.stop(sessions, staging) == :persisted

    :ok = Channel.subscribe("c-unstreamed")
    {:ok, view, html} = live(build_conn(), "/replay/#{id}/frame?channel=c-unstreamed")

    assert_receive {Channel, {:unrecorded, [{:uploads, :csv}, {:streams, :rows}]}}
    refute html =~ "Replay could not redraw"
    assert texts(html, "#rows li") == []
    assert texts(html, "#note-list li") == []
    assert html =~ ~s(name="csv")
    assert html =~ ~s(name="photo")

    seek("c-unstreamed", 4)
    :sys.get_state(view.pid)
    refute render(view) =~ "Replay could not redraw"
    refute_receive {Channel, {:unrecorded, _keys}}
  end

  test "replays a stored LiveComponent's slots, back and forth", %{sessions: sessions} do
    {:ok, page, _html, id} = Sessions.live(sessions, build_conn(), "/slotted")
    for _ <- 1..2, do: page |> element("#panel button") |> render_click()
    assert Sessions.stop(sessions, page) == :persisted
    {:ok, recording} = Storage.fetch(Fixtures.storage(), id)

    {:ok, view, html} = live(build_conn(), "/replay/#{id}/frame?channel=c5")
    assert html =~ "<h2>Notes</h2>"
    assert html =~ ~s(<p class="body">Inner content</p>)
    refute html =~ "Replay could not redraw"

    replay_at = fn index ->
      seek("c5", index)
      :sys.get_state(view.pid)
      render(view)
    end

    html = replay_at.(length(recording.events) - 1)
    assert html =~ ~s(<span class="opened">2</span>)
    assert html =~ ~s(<p class="body">Inner content</p>)
    refute html =~ "Replay could not redraw"

    after_one_click =
      Enum.find_index(
        recording.events,
        &match?(%{type: :component, data: %{assigns: %{opened: 1}}}, &1)
      )

    html = replay_at.(after_one_click)
    assert html =~ ~s(<span class="opened">1</span>)
    assert html =~ ~s(<p class="body">Inner content</p>)
    refute html =~ "Replay could not redraw"
  end

  test "waits for a live session from the player instead of reading the buffer" do
    recording = Fixtures.counter_recording(id: "live-frame", clicks: 1)
    :ok = PhoenixReplay.Session.Buffer.open(recording, self(), PhoenixReplay.Config.load())
    on_exit(fn -> PhoenixReplay.Session.Buffer.close("live-frame") end)

    {:ok, view, html} = live(build_conn(), "/replay/live-frame/frame?channel=c9")
    assert html =~ "Redacting the session"

    seek("c9", 3)
    assert render(view) =~ "Redacting the session"

    Channel.load("c9", recording)
    assert render(view) =~ ~s(<span id="count">0</span>)
    seek("c9", 3)
    assert render(view) =~ ~s(<span id="count">1</span>)
  end

  test "responds 404 for unauthorized recordings" do
    save(Fixtures.counter_recording(id: "secret-1"))

    assert_raise PhoenixReplay.Web.NotFoundError, fn ->
      live(build_conn(), "/restricted/replay/secret-1/frame")
    end
  end
end
