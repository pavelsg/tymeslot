defmodule TymeslotWeb.E2E.BookingEmailBrandingTest do
  @moduledoc "Checks that the browser previews a draft and saves only when requested."

  use TymeslotWeb.BrowserCase, async: false

  alias Tymeslot.Emails.BookingBranding

  @moduletag :e2e
  @moduletag :emails
  @moduletag sync: :browser

  test "renders a sandboxed confirmation with the draft brand before saving", %{conn: conn} do
    {conn, organizer} = log_in_via_browser(conn)

    conn =
      conn
      |> visit("/dashboard/settings")
      |> wait_for_live()
      |> fill_field("#booking-brand-name", "IThesion")
      |> fill_field("#booking-brand-accent", "#2563EB")
      |> click("#booking-brand-form button[value='preview']")
      |> assert_has("#booking-brand-preview[sandbox='']")
      |> within_frame("#booking-brand-preview", fn frame ->
        frame
        |> assert_has("img[alt='IThesion'][src^='data:image/png;base64,']")
        |> assert_has("body", text: "IThesion")
      end)

    assert BookingBranding.get(organizer.id) == nil

    conn
    |> click("#booking-brand-form button[value='save']")
    |> assert_has("#booking-brand-status", text: "Booking email branding saved.")

    assert %{name: "IThesion", accent_color: "#2563eb"} = BookingBranding.get(organizer.id)
  end
end
