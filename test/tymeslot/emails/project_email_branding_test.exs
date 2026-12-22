defmodule Tymeslot.Emails.ProjectEmailBrandingTest do
  @moduledoc """
  Verifies the contents delivered by booking and account email entry points
  for organizers with provisioned project bindings.
  """

  use Tymeslot.DataCase, async: true
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :emails
  @moduletag :bookings
  @moduletag :integration

  import Tymeslot.ConfigTestHelpers
  import Tymeslot.EmailTestHelpers

  alias Ecto.Changeset
  alias Tymeslot.Emails.Branding
  alias Tymeslot.Emails.Delivery
  alias Tymeslot.Emails.EmailService
  alias Tymeslot.Emails.Shared.MjmlEmail
  alias Tymeslot.Emails.Shared.Styles.{BrandPalette, Tokens}
  alias Tymeslot.Provisioning.{ClaimSchema, EmailBrandSchema}
  alias Tymeslot.Workers.EmailWorker

  @platform_name "Platform Schedule"
  @platform_accent "#15803d"
  @project_name "IThesion & Co"
  @escaped_project_name "IThesion &amp; Co"
  @project_accent "#2563eb"
  @project_logo Base.decode64!(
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
    insert(:theme_customization, profile: profile, theme_id: "1", custom_palette_seed: "#7c3aed")
    bind(organizer, "ithesion-30")

    brand =
      Repo.insert!(%EmailBrandSchema{
        project_id: "ithesion-30",
        name: @project_name,
        accent_color: @project_accent,
        logo_bytes: @project_logo,
        logo_sha256: Base.encode16(:crypto.hash(:sha256, @project_logo), case: :lower)
      })

    %{organizer: organizer, brand: brand}
  end

  test "the confirmation job resolves the shared project brand for both recipients", %{
    organizer: organizer
  } do
    attendee = insert(:user)
    bind(attendee, "other-project")
    Repo.insert!(%EmailBrandSchema{project_id: "other-project", name: "Other Project"})

    for host <- [organizer, add_project_user()] do
      meeting =
        insert(:meeting,
          organizer_user_id: host.id,
          organizer_email: host.email,
          attendee_email: attendee.email
        )

      assert :ok =
               perform_job(EmailWorker, %{
                 "action" => "send_confirmation_emails",
                 "meeting_id" => meeting.id
               })

      copies = [delivered_email(), delivered_email()]

      assert Enum.sort(Enum.map(copies, fn %{to: [{_name, address}]} -> address end)) ==
               Enum.sort([host.email, attendee.email])

      for email <- copies do
        assert_project_brand(email)
        assert band_colour(email) == BrandPalette.derive(@project_accent).deep
        refute email.html_body =~ "Other Project"
      end
    end

    # Reverse the parties in this process to catch project scope leaking between sends.
    other_copy = send_confirmation(attendee, organizer.email)
    assert other_copy.html_body =~ ~s(alt="Other Project")
    assert band_colour(other_copy) == BrandPalette.derive(@platform_accent).deep
    assert_logo(other_copy, File.read!(Branding.stock_logo_path()))
    refute other_copy.html_body =~ @escaped_project_name
  end

  test "reminders, cancellations and reschedules deliver the project logo, name and accent", %{
    organizer: organizer
  } do
    details = appointment_details(organizer)

    for send_email <- [
          &EmailService.send_appointment_reminder_to_attendee/2,
          &EmailService.send_cancellation_email_to_attendee/2,
          &EmailService.send_reschedule_email_to_attendee/2,
          &EmailService.send_guest_confirmation/2,
          &EmailService.send_guest_reminder/2,
          &EmailService.send_guest_cancellation/2,
          &EmailService.send_guest_reschedule/2
        ] do
      email = deliver(fn -> send_email.(details.attendee_email, details) end)
      assert_project_brand(email)
    end

    cancelled =
      deliver(fn ->
        EmailService.send_cancellation_email_to_attendee(details.attendee_email, details)
      end)

    assert band_colour(cancelled) == Tokens.intent(:cancelled).band_color
  end

  test "series confirmation and cancellation render the same project brand", %{
    organizer: organizer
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

    Enum.each([delivered_email(), delivered_email()], &assert_project_brand/1)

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

    Enum.each([delivered_email(), delivered_email()], &assert_project_brand/1)
  end

  test "the group seat confirmation job brands the participant and organizer copies", %{
    organizer: organizer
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

    assert Enum.sort(Enum.map(copies, fn %{to: [{_name, address}]} -> address end)) ==
             Enum.sort([organizer.email, participant.email])

    Enum.each(copies, &assert_project_brand/1)
  end

  @tag :tmp_dir
  test "a project with only an accent uses the effective platform name and logo", %{
    organizer: organizer,
    brand: brand,
    tmp_dir: tmp_dir
  } do
    logo_path = "platform.png"
    logo = File.read!(Application.app_dir(:tymeslot, "priv/static/images/brand/icon.png"))
    File.write!(Path.join(tmp_dir, logo_path), logo)
    with_scoped_config(:tymeslot, upload_directory: tmp_dir, email_logo_path: logo_path)

    brand
    |> Changeset.change(name: nil, logo_bytes: nil, logo_sha256: nil)
    |> Repo.update!()

    email = send_confirmation(organizer, "guest@example.com")
    assert email.html_body =~ ~s(alt="#{@platform_name}")
    assert band_colour(email) == BrandPalette.derive(@project_accent).deep
    assert_logo(email, logo)
    refute email.html_body =~ @escaped_project_name
  end

  test "a booking's addresses alone cannot select a project brand", %{organizer: organizer} do
    unbound_organizer = insert(:user)

    details =
      unbound_organizer
      |> appointment_details()
      |> Map.merge(%{organizer_email: organizer.email, attendee_email: organizer.email})

    email =
      deliver(fn ->
        EmailService.send_appointment_confirmation_to_attendee(details.attendee_email, details)
      end)

    assert email.html_body =~ ~s(alt="#{@platform_name}")
    assert band_colour(email) == BrandPalette.derive(@platform_accent).deep
    assert_logo(email, File.read!(Branding.stock_logo_path()))
    refute email.html_body =~ @escaped_project_name
  end

  test "password reset and sender security notifications use platform branding", %{
    organizer: organizer
  } do
    assert_project_brand(send_confirmation(organizer, "guest@example.com"))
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
      refute email.html_body =~ @escaped_project_name
      refute email.html_body =~ @project_accent
    end
  end

  defp bind(user, project_id) do
    project_id |> ClaimSchema.create_changeset(user.email, user.id) |> Repo.insert!()
  end

  defp add_project_user do
    user = insert(:user)
    bind(user, "ithesion-30")
    user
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

  defp assert_project_brand(email) do
    assert email.html_body =~ ~s(alt="#{@escaped_project_name}")
    assert email.html_body =~ ~r/>\s*#{@escaped_project_name}\s*</
    assert email.html_body =~ ~r/border-top:\s*3px solid #{@project_accent}/
    assert_logo(email, @project_logo)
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
