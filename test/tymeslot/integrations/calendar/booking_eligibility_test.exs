defmodule Tymeslot.Integrations.Calendar.BookingEligibilityTest do
  @moduledoc """
  Exercises booking eligibility from provider capability and CalDAV
  collection selection.
  """

  use ExUnit.Case, async: true

  @moduletag :integrations
  @moduletag :unit

  alias Tymeslot.Integrations.Calendar.BookingEligibility
  alias Tymeslot.Integrations.Calendar.ProviderConfig

  describe "bookable?/1" do
    test "rejects every read-only provider, in either the atom or the string form" do
      for provider <- [:ics_url] do
        refute BookingEligibility.bookable?(%{provider: provider})
        refute BookingEligibility.bookable?(%{provider: Atom.to_string(provider)})
      end
    end

    test "accepts an Exchange mailbox, which can now receive a booking" do
      # It was rejected here for as long as the EWS provider refused every
      # write. The gate reads `ProviderConfig.read_only?/1`, so the write path
      # landing is what changed this answer, and this is where that shows.
      assert BookingEligibility.bookable?(%{provider: :exchange})
      assert BookingEligibility.bookable?(%{provider: "exchange"})
    end

    test "accepts writable providers when discovery is unavailable" do
      writable =
        Enum.reject(ProviderConfig.all_providers_with_dev(), &ProviderConfig.read_only?/1)

      assert writable != []

      assert Enum.reject(writable, &BookingEligibility.bookable?(%{provider: &1})) == []
    end

    test "requires a selected writable collection for a discovered CalDAV account" do
      selected = %{id: "/dav/shared/", selected: true, read_only: true}
      writable = %{id: "/dav/own/", selected: false}
      busy_only = %{id: "/dav/busy/", selected: true, free_busy_only: true}

      for provider <- [:caldav, "caldav"] do
        integration = %{provider: provider, calendar_list: [selected, writable, busy_only]}

        refute BookingEligibility.bookable?(integration)

        assert BookingEligibility.bookable?(%{
                 integration
                 | calendar_list: [selected, %{writable | selected: true}]
               })

        assert BookingEligibility.bookable?(%{integration | calendar_list: []})
      end
    end
  end

  describe "filter_bookable/1" do
    test "drops the read-only integrations and keeps the order of the rest" do
      integrations = [
        %{id: 1, provider: "google"},
        %{id: 2, provider: "exchange"},
        %{id: 3, provider: "caldav"},
        %{id: 4, provider: "ics_url"}
      ]

      # The subscribed feed is the only one dropped: an Exchange mailbox is a
      # booking target like the other two.
      assert BookingEligibility.filter_bookable(integrations) == [
               %{id: 1, provider: "google"},
               %{id: 2, provider: "exchange"},
               %{id: 3, provider: "caldav"}
             ]
    end
  end
end
