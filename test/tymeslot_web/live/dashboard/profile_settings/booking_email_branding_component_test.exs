defmodule TymeslotWeb.Dashboard.ProfileSettings.BookingEmailBrandingComponentTest do
  @moduledoc "Checks organizer-only email branding, upload staging and preview in Profile."

  use TymeslotWeb.LiveCase, async: false

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.Emails.BookingBranding
  alias Tymeslot.Test.MediaFixtures

  @moduletag :emails
  @moduletag :live
  @moduletag sync: :app_env

  setup :setup_dashboard_user

  test "an organizer can preview their draft and save it while using platform SMTP", %{
    conn: conn,
    user: user
  } do
    with_config(:tymeslot, custom_sender_enabled: false)
    {:ok, view, _html} = live(conn, ~p"/dashboard/settings")
    assert has_element?(view, "#booking-email-branding")
    refute has_element?(view, "#email-sending-settings")

    view
    |> element("#booking-brand-colour-picker")
    |> render_hook("choose_accent", %{"choice" => "#0070AA"})

    assert has_element?(view, "#booking-brand-accent[value='#0070aa']")

    html =
      view
      |> form("#booking-brand-form", %{
        "brand" => %{"name" => "Sample & Partners", "accent_color" => "#0070AA"}
      })
      |> render_submit(%{"action" => "preview"})

    {:ok, document} = Floki.parse_document(html)
    assert [preview] = Floki.attribute(document, "#booking-brand-preview[sandbox='']", "srcdoc")
    assert preview =~ "Sample &amp; Partners"
    assert preview =~ "#0070aa"
    assert preview =~ "data:image/png;base64,"
    refute preview =~ ~r/href=["']/
    assert BookingBranding.get(user.id) == nil

    view |> form("#booking-brand-form") |> render_submit()
    assert has_element?(view, "#booking-brand-status", "Booking email branding saved.")
    assert %{name: "Sample & Partners", accent_color: "#0070aa"} = BookingBranding.get(user.id)
  end

  test "individual resets are drafts and preserve other saved fields", %{conn: conn, user: user} do
    assert {:ok, _brand} =
             BookingBranding.update(user.id, %{name: "Saved Brand", accent_color: "#123456"})

    {:ok, view, _html} = live(conn, ~p"/dashboard/settings")
    view |> element("[phx-value-field='name']") |> render_click()
    assert BookingBranding.get(user.id).name == "Saved Brand"
    assert has_element?(view, "#booking-brand-name[value='']")
    view |> form("#booking-brand-form") |> render_submit()
    assert %{name: nil, accent_color: "#123456"} = BookingBranding.get(user.id)
  end

  test "valid upload is staged until Save and Remove restores the inherited logo", %{
    conn: conn,
    user: user
  } do
    {:ok, view, _html} = live(conn, ~p"/dashboard/settings")
    logo = MediaFixtures.read!("gps.png")
    assert {:ok, normalized} = BookingBranding.prepare_logo(logo)
    view |> logo_upload(logo) |> render_upload("logo.png")

    assert BookingBranding.get(user.id) == nil

    assert has_element?(
             view,
             "#booking-brand-logo-form img[src='data:image/png;base64,#{Base.encode64(normalized)}']"
           )

    view |> form("#booking-brand-form") |> render_submit()
    assert %{logo_bytes: ^normalized} = BookingBranding.get(user.id)

    view |> element("[phx-value-field='logo_bytes']") |> render_click()
    assert has_element?(view, "#booking-brand-logo-feedback", "Using the platform logo.")
    assert %{logo_bytes: ^normalized} = BookingBranding.get(user.id)
    view |> form("#booking-brand-form") |> render_submit()
    assert %{logo_bytes: nil} = BookingBranding.get(user.id)
  end

  test "invalid uploads and text do not replace saved branding", %{conn: conn, user: user} do
    assert {:ok, original} =
             BookingBranding.update(user.id, %{
               name: "Saved Brand",
               logo_bytes: MediaFixtures.read!("gps.png")
             })

    {:ok, view, _html} = live(conn, ~p"/dashboard/settings")

    view |> logo_upload("not an image") |> render_upload("logo.png")
    assert has_element?(view, "#booking-brand-logo-feedback [role='alert']")

    view
    |> form("#booking-brand-form", %{
      "brand" => %{"name" => "Proposed Brand", "accent_color" => "invalid"}
    })
    |> render_submit()

    assert has_element?(view, "#booking-brand-accent[aria-invalid='true']")
    assert BookingBranding.get(user.id) == original
  end

  test "submitted account IDs are ignored and concurrent changes require a reload", %{
    conn: conn,
    user: user
  } do
    other_owner = insert(:user)
    assert {:ok, other_brand} = BookingBranding.update(other_owner.id, %{name: "Other Brand"})
    assert {:ok, _brand} = BookingBranding.update(user.id, %{name: "Original Brand"})
    {:ok, view, html} = live(conn, ~p"/dashboard/settings")
    refute html =~ "Other Brand"

    assert {:ok, _brand} = BookingBranding.update(user.id, %{name: "Newer Brand"})

    view
    |> with_target("#booking-email-branding")
    |> render_submit("submit_brand", %{
      "brand" => %{"name" => "Stale edit", "user_id" => other_owner.id},
      "user_id" => other_owner.id
    })

    assert has_element?(
             view,
             "#booking-brand-status",
             "These settings changed in another session."
           )

    assert BookingBranding.get(user.id).name == "Newer Brand"
    assert BookingBranding.get(other_owner.id) == other_brand

    view |> element("[phx-click='reload_brand']") |> render_click()
    assert has_element?(view, "#booking-brand-name[value='Newer Brand']")
  end

  defp logo_upload(view, bytes) do
    file_input(view, "#booking-brand-logo-form", :booking_brand_logo, [
      %{
        name: "logo.png",
        type: "image/png",
        content: bytes,
        size: byte_size(bytes),
        last_modified: 1
      }
    ])
  end
end
