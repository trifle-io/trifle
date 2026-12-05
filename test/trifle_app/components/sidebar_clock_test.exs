defmodule TrifleApp.Components.SidebarClockTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias Trifle.Organizations.Database
  alias TrifleApp.Layouts

  @endpoint TrifleWeb.Endpoint

  test "the analog clock has intrinsic dimensions and all three hands" do
    html = render_component(&Layouts.sidebar_clock/1, %{})
    document = Floki.parse_document!(html)

    assert [face] = Floki.find(document, "#client-sidebar-clock svg[width='36'][height='36']")
    assert [_] = Floki.find(face, "[data-clock-hour-hand]")
    assert [_] = Floki.find(face, "[data-clock-minute-hand]")
    assert [_] = Floki.find(face, "[data-clock-second-hand]")
  end

  test "the pill shows the city and the clock retains the full time-zone identifier" do
    for {zone, label} <- [
          {"Africa/Abidjan", "Abidjan"},
          {"America/Argentina/Buenos_Aires", "Buenos Aires"},
          {"Etc/UTC", "UTC"},
          {"Etc/GMT+4", "Etc/GMT+4"}
        ] do
      source = %Database{id: "source-id", time_zone: zone}
      html = render_component(&Layouts.sidebar_clock/1, %{source: source})
      document = Floki.parse_document!(html)

      assert Floki.attribute(document, "#client-sidebar-clock", "data-time-zone") == [zone]
      assert Floki.attribute(document, "#client-sidebar-clock", "data-time-zone-label") == [label]
      assert document |> Floki.find("[data-clock-zone]") |> Floki.text() |> String.trim() == label
    end
  end
end
