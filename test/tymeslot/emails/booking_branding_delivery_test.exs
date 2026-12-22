defmodule Tymeslot.Emails.BookingBrandingDeliveryTest do
  @moduledoc """
  Verifies organizer branding in email delivered through the booking and
  account entry points.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :emails
  @moduletag :bookings
  @moduletag :integration

  import Tymeslot.ConfigTestHelpers, only: [with_scoped_config: 2]
  import Tymeslot.EmailTestHelpers, only: [build_appointment_details: 1]

  alias Ecto.Changeset
  alias Tymeslot.Emails.BookingBranding
  alias Tymeslot.Emails.Branding
  alias Tymeslot.Emails.Delivery
  alias Tymeslot.Emails.EmailService
  alias Tymeslot.Emails.Shared.MjmlEmail
  alias Tymeslot.Emails.Shared.Styles.{BrandPalette, Tokens}
  alias Tymeslot.Workers.EmailWorker

  @platform_name "Platform Schedule"
  @platform_accent "#15803d"
  @page_accent "#7c3aed"
  @name "The Design Studio & Co"
  @escaped_name "The Design Studio &amp; Co"
  @accent "#2563eb"
  @logo Base.decode64!(
          "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
        )

  setup do
    with_scoped_config(:tymeslot,
      email_service_module: EmailService,
      email_brand_name: @platform_name,
      email_brand_accent: @platform_accent,
      email_logo_path: nil
    )

    organizer = insert(:user)
    profile = insert(:profile, user: organizer, booking_theme: "1")

    insert(:theme_customization,
      profile: profile,
      theme_id: "1",
      custom_palette_seed: @page_accent
    )

    assert {:ok, brand} =
             BookingBranding.update(organizer.id, %{
               name: @name,
               accent_color: @accent,
               logo_bytes: @logo
             })

    assert <<137, "PNG", _rest::binary>> = brand.logo_bytes
    %{organizer: organizer, brand: brand}
  end

  test "a confirmation uses the organizer's brand for both recipients", %{
    organizer: organizer,
    brand: brand
  } do
    attendee = insert(:user)
    assert {:ok, _brand} = BookingBranding.update(attendee.id, %{name: "Another Studio"})

    meeting =
      insert(:meeting,
        organizer_user_id: organizer.id,
        organizer_email: organizer.email,
        attendee_email: attendee.email
      )

    assert :ok =
             perform_job(EmailWorker, %{
               "action" => "send_confirmation_emails",
               "meeting_id" => meeting.id
             })

    copies = [delivered_email(), delivered_email()]
    assert_recipients(copies, [organizer.email, attendee.email])

    for email <- copies do
      assert %{to: [{_name, to}], reply_to: {_reply_name, reply_address}} = email
      assert reply_address == if(to == organizer.email, do: attendee.email, else: organizer.email)
      assert_organizer_brand(email, brand.logo_bytes)
      assert band_colour(email) == BrandPalette.derive(@accent).deep
      refute email.html_body =~ "Another Studio"
    end

    # Reverse the roles in the same process to detect brand state leaking between renders.
    reverse = send_confirmation(attendee, organizer.email)
    assert reverse.html_body =~ ~s(alt="Another Studio")
    assert band_colour(reverse) == BrandPalette.derive(@platform_accent).deep
    assert_logo(reverse, File.read!(Branding.stock_logo_path()))
    refute reverse.html_body =~ @escaped_name
  end

  test "reminders, cancellations, reschedules and guest copies carry the brand", %{
    organizer: organizer,
    brand: brand
  } do
    details = appointment_details(organizer)

    for send_email <- [
          &EmailService.send_appointment_reminder_to_attendee/2,
          &EmailService.send_reschedule_email_to_attendee/2,
          &EmailService.send_guest_confirmation/2,
          &EmailService.send_guest_reminder/2,
          &EmailService.send_guest_cancellation/2,
          &EmailService.send_guest_reschedule/2
        ] do
      email = deliver(fn -> send_email.(details.attendee_email, details) end)
      assert_organizer_brand(email, brand.logo_bytes)
    end

    cancelled =
      deliver(fn ->
        EmailService.send_cancellation_email_to_attendee(details.attendee_email, details)
      end)

    assert_organizer_brand(cancelled, brand.logo_bytes)
    assert band_colour(cancelled) == Tokens.intent(:cancelled).band_color
  end

  test "recurring series confirmations and cancellations carry the brand", %{
    organizer: organizer,
    brand: brand
  } do
    series = insert(:booking_series, organizer_user: organizer)

    occurrences =
      for position <- 1..2 do
        start_time = DateTime.add(DateTime.utc_now(:second), position * 7, :day)

        insert(:meeting,
          series_id: series.id,
          series_position: position,
          organizer_user_id: organizer.id,
          organizer_email: organizer.email,
          attendee_email: series.attendee_email,
          start_time: start_time,
          end_time: DateTime.add(start_time, 60, :minute)
        )
      end

    assert :ok =
             perform_job(EmailWorker, %{
               "action" => "send_series_confirmation",
               "series_id" => series.id
             })

    for email <- [delivered_email(), delivered_email()] do
      assert_organizer_brand(email, brand.logo_bytes)
    end

    for occurrence <- occurrences do
      occurrence |> Changeset.change(status: :cancelled) |> Repo.update!()
    end

    assert :ok =
             perform_job(EmailWorker, %{
               "action" => "send_series_cancellation",
               "series_id" => series.id,
               "occurrence_ids" => Enum.map(occurrences, & &1.id),
               "cancelled_by" => "organizer"
             })

    for email <- [delivered_email(), delivered_email()] do
      assert_organizer_brand(email, brand.logo_bytes)
    end
  end

  test "the group seat confirmation brands the participant and organizer copies", %{
    organizer: organizer,
    brand: brand
  } do
    meeting =
      insert(:group_meeting,
        organizer_user_id: organizer.id,
        organizer_email: organizer.email
      )

    participant = insert(:participant, meeting: meeting)

    assert :ok =
             perform_job(EmailWorker, %{
               "action" => "send_seat_confirmation_emails",
               "meeting_id" => meeting.id,
               "participant_id" => participant.id
             })

    copies = [delivered_email(), delivered_email()]
    assert_recipients(copies, [organizer.email, participant.email])

    for email <- copies do
      assert_organizer_brand(email, brand.logo_bytes)
    end
  end

  @tag :tmp_dir
  test "resetting the name and logo inherits the configured platform settings", %{
    organizer: organizer,
    tmp_dir: tmp_dir
  } do
    logo_path = "platform.png"
    logo = File.read!(Application.app_dir(:tymeslot, "priv/static/images/brand/icon.png"))
    File.write!(Path.join(tmp_dir, logo_path), logo)
    with_scoped_config(:tymeslot, upload_directory: tmp_dir, email_logo_path: logo_path)

    assert {:ok, _brand} =
             BookingBranding.update(organizer.id, %{name: nil, logo_bytes: nil})

    email = send_confirmation(organizer, "guest@example.com")
    assert email.html_body =~ ~s(alt="#{@platform_name}")
    assert band_colour(email) == BrandPalette.derive(@accent).deep
    assert_logo(email, logo)
    refute email.html_body =~ @escaped_name
  end

  test "resetting the accent restores the native booking page accent", %{
    organizer: organizer,
    brand: brand
  } do
    assert {:ok, _brand} = BookingBranding.update(organizer.id, %{accent_color: nil})

    email = send_confirmation(organizer, "guest@example.com")
    assert email.html_body =~ ~s(alt="#{@escaped_name}")
    assert band_colour(email) == BrandPalette.derive(@page_accent).deep
    assert_logo(email, brand.logo_bytes)
    refute email.html_body =~ ~r/border-top:\s*3px solid #{@accent}/

    profile = Repo.preload(organizer, :profile).profile
    page = insert(:booking_page, profile: profile, booking_theme: "2")
    page_accent = "#be123c"

    insert(:theme_customization,
      profile: profile,
      booking_page_id: page.id,
      theme_id: "2",
      custom_palette_seed: page_accent
    )

    details = Map.put(appointment_details(organizer), :booking_page_id, page.id)

    email =
      deliver(fn ->
        EmailService.send_appointment_confirmation_to_attendee(details.attendee_email, details)
      end)

    assert email.html_body =~ ~s(alt="#{@escaped_name}")
    assert band_colour(email) == BrandPalette.derive(page_accent).deep
  end

  test "booking addresses alone cannot select an organizer's brand", %{organizer: organizer} do
    details =
      insert(:user)
      |> appointment_details()
      |> Map.merge(%{organizer_email: organizer.email, attendee_email: organizer.email})

    email =
      deliver(fn ->
        EmailService.send_appointment_confirmation_to_attendee(details.attendee_email, details)
      end)

    assert email.html_body =~ ~s(alt="#{@platform_name}")
    assert band_colour(email) == BrandPalette.derive(@platform_accent).deep
    assert_logo(email, File.read!(Branding.stock_logo_path()))
    refute email.html_body =~ @escaped_name
  end

  test "password reset and sender security notifications keep platform branding", %{
    organizer: organizer,
    brand: brand
  } do
    assert_organizer_brand(send_confirmation(organizer, "guest@example.com"), brand.logo_bytes)
    organizer = Repo.preload(organizer, :profile)

    password_reset =
      deliver(fn -> EmailService.send_password_reset(organizer, "https://example.com/reset") end)

    sender_changed =
      deliver(fn ->
        EmailService.send_custom_sender_changed(organizer, "added", DateTime.utc_now())
      end)

    for email <- [password_reset, sender_changed] do
      assert email.html_body =~ ~s(alt="#{@platform_name}")
      assert_logo(email, File.read!(Branding.stock_logo_path()))
      refute email.html_body =~ @escaped_name
      refute email.html_body =~ @accent
    end
  end

  defp appointment_details(organizer) do
    build_appointment_details(%{
      organizer_user_id: organizer.id,
      organizer_email: organizer.email,
      guest_name: "Guest",
      guest_accept_url: "https://example.com/guest/accept",
      guest_decline_url: "https://example.com/guest/decline",
      original_date: ~D[2026-01-14],
      original_start_time: ~U[2026-01-14 09:00:00Z],
      original_start_time_owner_tz: ~U[2026-01-14 09:00:00Z],
      original_start_time_attendee_tz: ~U[2026-01-14 09:00:00Z],
      original_end_time: ~U[2026-01-14 10:00:00Z]
    })
  end

  defp send_confirmation(organizer, recipient) do
    deliver(fn ->
      EmailService.send_appointment_confirmation_to_attendee(
        recipient,
        appointment_details(organizer)
      )
    end)
  end

  defp deliver(send_email) do
    assert {:ok, _response} = Delivery.allow_outside_job(send_email)
    delivered_email()
  end

  defp delivered_email do
    assert_received {:email, email}
    email
  end

  defp assert_recipients(copies, expected) do
    addresses = Enum.map(copies, fn %{to: [{_name, address}]} -> address end)
    assert Enum.sort(addresses) == Enum.sort(expected)
  end

  defp assert_organizer_brand(email, logo) do
    assert email.html_body =~ ~s(alt="#{@escaped_name}")
    assert email.html_body =~ ~r/>\s*#{@escaped_name}\s*</
    assert email.html_body =~ ~r/class="wordmark[^"]*"[^>]*>Tymeslot</
    assert email.html_body =~ ~r/border-top:\s*3px solid #{@accent}/
    assert_logo(email, logo)
    refute email.html_body =~ @platform_name
  end

  defp assert_logo(email, expected) do
    assert [%{data: ^expected, content_type: "image/png", cid: cid}] =
             Enum.filter(email.attachments, &(&1.content_type == "image/png"))

    assert cid == MjmlEmail.logo_cid()
    assert email.html_body =~ ~s(src="cid:#{cid}")
  end

  defp band_colour(email) do
    assert [_div, colour] =
             Regex.run(
               ~r/<div class="stage-band" style="[^"]*background-color:(#[0-9a-f]{6})/,
               email.html_body
             )

    colour
  end
end
