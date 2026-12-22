defmodule Tymeslot.Emails.BookingBrandingPreview do
  @moduledoc """
  Shows how an organizer's current draft looks in an attendee confirmation.
  The sample carries no booking data or sending identity and is never sent.
  """

  require Logger

  alias Swoosh.{Attachment, Email}
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.Emails.{BookingDelivery, Branding, HostAccent, RecipientLocale}
  alias Tymeslot.Emails.Shared.MjmlEmail
  alias Tymeslot.Emails.Templates.AppointmentConfirmation

  use Gettext, backend: TymeslotWeb.Gettext
  use TymeslotWeb.Gettext.Audience, :host

  @sample_email "attendee@example.org"
  @sample_start ~U[2030-07-08 14:00:00Z]

  @doc "Returns the inherited settings for the organizer's profile booking page."
  @spec defaults(UserSchema.t()) :: %{
          name: String.t(),
          accent_color: String.t(),
          logo_bytes: binary() | nil
        }
  def defaults(%UserSchema{id: id}) do
    %{
      name: Branding.brand_name(),
      accent_color:
        HostAccent.for_resource(%{organizer_user_id: id}) || Branding.accent() ||
          Branding.stock_family().accent,
      logo_bytes: default_logo()
    }
  end

  @doc """
  Renders a real confirmation for a fictitious appointment using validated
  draft attributes. Inlines the same logo a mail client would find in the
  attachment, and makes the sample's links inert for display in a sandbox.
  """
  @spec render(UserSchema.t(), Branding.booking_brand()) ::
          {:ok, String.t()} | {:error, :preview_unavailable}
  def render(%UserSchema{} = organizer, draft) do
    email =
      organizer
      |> sample_details()
      |> BookingDelivery.render_with_brand(draft, fn details ->
        AppointmentConfirmation.render(:attendee, @sample_email, details)
      end)

    {:ok, preview_html(email)}
  rescue
    error in [RuntimeError, ArgumentError] ->
      Logger.warning("Could not render the booking email branding preview",
        error_type: error.__struct__
      )

      {:error, :preview_unavailable}
  end

  defp sample_details(organizer) do
    locale = RecipientLocale.locale_for(organizer)

    Gettext.with_locale(TymeslotWeb.Gettext, locale, fn ->
      title = dgettext("dashboard_profile", "Sample appointment")

      %{
        uid: "booking-branding-preview",
        organizer_user_id: organizer.id,
        organizer_name: organizer.name || dgettext("dashboard_profile", "Sample organizer"),
        organizer_email: "organizer@example.org",
        organizer_title: nil,
        organizer_contact_info: nil,
        attendee_name: dgettext("dashboard_profile", "Sample attendee"),
        attendee_email: @sample_email,
        attendee_locale: locale,
        attendee_timezone: "Etc/UTC",
        title: title,
        meeting_type: title,
        date: DateTime.to_date(@sample_start),
        start_time: @sample_start,
        start_time_attendee_tz: @sample_start,
        end_time: DateTime.add(@sample_start, 30, :minute),
        duration: 30,
        location: nil,
        location_type: :video,
        meeting_url: "https://example.org/meeting",
        reminders_summary: nil
      }
    end)
  end

  defp default_logo do
    case Branding.logo_bytes() do
      {:ok, bytes} -> bytes
      :error -> nil
    end
  end

  defp preview_html(%Email{html_body: html, attachments: attachments}) do
    cid = MjmlEmail.logo_cid()
    logo = Enum.find(attachments, &match?(%Attachment{cid: ^cid, type: :inline}, &1))

    html
    |> embed_preview_logo(cid, logo)
    |> String.replace(~r/\shref=(?:"[^"]*"|'[^']*')/i, "")
  end

  defp embed_preview_logo(html, cid, %Attachment{data: bytes, content_type: "image/png"})
       when is_binary(bytes) do
    String.replace(
      html,
      ~s(src="cid:#{cid}"),
      ~s(src="data:image/png;base64,#{Base.encode64(bytes)}")
    )
  end

  defp embed_preview_logo(html, _cid, _logo), do: html
end
