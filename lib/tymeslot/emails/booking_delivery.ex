defmodule Tymeslot.Emails.BookingDelivery do
  @moduledoc """
  Resolves a scheduling owner's sending identity before rendering or delivery,
  and renders in the colour of their booking page (`Tymeslot.Emails.HostAccent`).

  Booking lifecycle emails can also have the organizer's booking email brand.
  The organizer ID selects the brand independently of the sender.

  The nonsecret context remains on the in-memory details so every
  recipient in a batch uses the same identity. SMTP credentials are resolved
  only by the transport boundary and never enter template data.

  Bookings, dashboard calendar events, polls and booking-payment notices
  supply their authoritative owner as `:organizer_user_id`. Callers establish
  that owner from domain data or trusted snapshots, never a recipient address.
  """

  alias Swoosh.Email
  alias Tymeslot.Emails.BookingBranding
  alias Tymeslot.Emails.Branding
  alias Tymeslot.Emails.Delivery
  alias Tymeslot.Emails.HostAccent
  alias Tymeslot.Emails.Shared.Styles.BrandPalette
  alias Tymeslot.EmailSending
  alias Tymeslot.EmailSending.Sender

  @doc "Prepares a scheduling resource for one execution's recipient copies."
  @spec prepare(map()) :: {:ok, map(), Sender.t()} | {:error, term()}
  def prepare(resource) when is_map(resource) do
    with {:ok, sender} <- EmailSending.resolve_booking_sender(resource) do
      {:ok, Map.put(resource, :email_sender, sender), sender}
    end
  end

  def prepare(_resource), do: {:error, :invalid_booking}

  @doc """
  Renders and delivers a scheduling message with its owner's selected identity
  and booking-page colour.
  """
  @spec deliver(map(), (map() -> Email.t())) :: {:ok, term()} | {:error, term()}
  def deliver(resource, render) when is_function(render, 1),
    do: deliver_with_brand(resource, render, :booking_page)

  @doc "Delivers a booking lifecycle email using the organizer's saved overrides."
  @spec deliver_lifecycle(map(), (map() -> Email.t())) :: {:ok, term()} | {:error, term()}
  def deliver_lifecycle(resource, render) when is_function(render, 1),
    do: deliver_with_brand(resource, render, :booking_branding)

  @doc """
  Renders an email with booking branding in a synchronous scope. A missing
  accent retains the native booking-page colour and instance fallback.
  """
  @spec render_with_brand(map(), Branding.booking_brand() | nil, (map() -> Email.t())) ::
          Email.t()
  def render_with_brand(resource, brand, render) do
    Branding.with_booking_brand(brand, fn ->
      accent = (brand && brand.accent_color) || HostAccent.for_resource(resource)
      BrandPalette.with_seed(accent, fn -> render.(resource) end)
    end)
  end

  defp deliver_with_brand(resource, render, scope) do
    with {:ok, prepared, sender} <- prepare(resource) do
      brand = if scope == :booking_branding, do: organizer_brand(prepared)

      prepared
      |> render_with_brand(brand, render)
      |> Delivery.deliver(sender: sender)
    end
  end

  defp organizer_brand(%{organizer_user_id: id}) when is_integer(id),
    do: BookingBranding.get(id)

  defp organizer_brand(_resource), do: nil
end
