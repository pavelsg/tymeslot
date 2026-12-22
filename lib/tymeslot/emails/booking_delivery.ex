defmodule Tymeslot.Emails.BookingDelivery do
  @moduledoc """
  Resolves a scheduling owner's sending identity before rendering or delivery,
  and renders in the colour of their booking page (`Tymeslot.Emails.HostAccent`).

  Booking lifecycle messages can use project branding instead. The organizer's
  current project binding selects the brand independently of the sender.

  The nonsecret context remains on the in-memory details so every
  recipient in a batch uses the same identity. SMTP credentials are resolved
  only by the transport boundary and never enter template data.

  Bookings, dashboard calendar events, polls and booking-payment notices
  supply their authoritative owner as `:organizer_user_id`. Callers establish
  that owner from domain data or trusted snapshots, never a recipient address.
  """

  alias Swoosh.Email
  alias Tymeslot.Emails.Branding
  alias Tymeslot.Emails.Delivery
  alias Tymeslot.Emails.HostAccent
  alias Tymeslot.Emails.Shared.Styles.BrandPalette
  alias Tymeslot.EmailSending
  alias Tymeslot.EmailSending.Sender
  alias Tymeslot.Provisioning.EmailBranding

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

  @doc """
  Delivers a booking lifecycle message with its organizer's current project
  brand when configured. Unbranded bookings retain their booking-page accent.
  """
  @spec deliver_lifecycle(map(), (map() -> Email.t())) :: {:ok, term()} | {:error, term()}
  def deliver_lifecycle(resource, render) when is_function(render, 1),
    do: deliver_with_brand(resource, render, :project)

  defp deliver_with_brand(resource, render, brand_scope) do
    with {:ok, prepared, sender} <- prepare(resource) do
      brand = if brand_scope == :project, do: project_brand(prepared)
      email = render_with_brand(prepared, render, brand)
      Delivery.deliver(email, sender: sender)
    end
  end

  defp project_brand(%{organizer_user_id: id}) when is_integer(id),
    do: EmailBranding.for_organizer(id)

  defp project_brand(_resource), do: nil

  defp render_with_brand(resource, render, nil) do
    BrandPalette.with_seed(HostAccent.for_resource(resource), fn -> render.(resource) end)
  end

  defp render_with_brand(resource, render, brand) do
    Branding.with_project(brand, fn ->
      BrandPalette.with_seed(Branding.accent(), fn -> render.(resource) end)
    end)
  end
end
