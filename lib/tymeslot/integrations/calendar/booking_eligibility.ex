defmodule Tymeslot.Integrations.Calendar.BookingEligibility do
  @moduledoc """
  The single answer to "can a booking be written to this integration?".

  A read-only provider (a subscribed ICS feed) blocks
  availability perfectly well but refuses every write, so it must never be
  chosen as, promoted to, or accepted as a booking target: doing so leaves the
  user with a primary calendar that fails every booking, retries, and emails
  them about it, while a writable integration sat there unused.

  A discovered CalDAV account needs a selected writable collection. An
  account predating discovery retains its stored-path fallback. Eligibility
  for new bookings and primary election is independent of historical
  bookings, whose recorded calendar can still be addressed.

  Eligibility for reading busy time is a different question with a different
  answer: read-only integrations are fully eligible there, and nothing in this
  module applies to it.
  """

  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.ProviderConfig

  @typedoc "Any integration-shaped map or schema struct carrying a provider."
  @type integration :: %{:provider => atom() | String.t() | nil, optional(any()) => any()}

  @doc """
  Checks whether an integration can be the calendar a booking is written to.
  """
  @spec bookable?(integration()) :: boolean()
  def bookable?(%{provider: provider, calendar_list: [_first | _rest] = calendars}) do
    if ProviderConfig.caldav_based?(provider),
      do: Enum.any?(calendars, &CalendarEntry.selected_writable?/1),
      else: accepts_booking_writes?(provider)
  end

  def bookable?(%{provider: provider}), do: accepts_booking_writes?(provider)

  @doc """
  Keeps only the integrations a booking can be written to, preserving order.
  """
  @spec filter_bookable([integration()]) :: [integration()]
  def filter_bookable(integrations), do: Enum.filter(integrations, &bookable?/1)

  @doc """
  Whether the provider supports booking writes at all. Use the provider's
  capability for records that already name their booking calendar.
  """
  @spec accepts_booking_writes?(atom() | String.t() | nil) :: boolean()
  def accepts_booking_writes?(provider), do: not ProviderConfig.read_only?(provider)
end
