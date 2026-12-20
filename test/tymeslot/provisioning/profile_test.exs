defmodule Tymeslot.Provisioning.ProfileTest do
  use Tymeslot.DataCase, async: true

  alias Tymeslot.Availability.Schedules
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Profiles
  alias Tymeslot.Provisioning.Profile

  @moduletag :profiles

  test "bootstraps a localized Intro call and honors the owner's edits and deletion on reapply" do
    user = insert(:user, locale: "de")
    attrs = %{"username" => "agentur-termin", "full_name" => "Terminplanung"}

    assert Profile.changed?(nil, attrs)

    assert {:ok, {:ok, :created, true}} =
             Repo.transaction(fn -> Profile.apply(user, nil, attrs) end)

    assert %{id: id, booking_page_published_at: %DateTime{}} =
             profile = Profiles.get_profile(user.id)

    assert [%{is_default: true}] = Schedules.list_for_profile(id)
    assert [intro] = MeetingTypes.get_all_meeting_types(user.id)
    assert intro.name == "Kennenlerngespräch"
    assert intro.duration_minutes == 30

    assert {:ok, edited} = MeetingTypes.update_meeting_type(intro, %{name: "My custom call"})

    assert {:ok, {:ok, :unchanged, false}} =
             Repo.transaction(fn -> Profile.apply(user, profile, attrs) end)

    assert [%{name: "My custom call"}] = MeetingTypes.get_all_meeting_types(user.id)

    assert {:ok, _deleted} = MeetingTypes.delete_meeting_type(edited)

    assert {:ok, {:ok, :unchanged, false}} =
             Repo.transaction(fn -> Profile.apply(user, profile, attrs) end)

    assert MeetingTypes.get_all_meeting_types(user.id) == []

    assert Profiles.get_profile(user.id).booking_page_published_at ==
             profile.booking_page_published_at
  end

  test "compares native normalized values before deciding whether to save" do
    profile =
      insert(:profile,
        username: "host-example",
        full_name: "Booking host",
        timezone: "Europe/Riga",
        content_locale: "en",
        allowed_embed_domains: ["example.org"]
      )

    attrs = %{
      "username" => " host-example ",
      "full_name" => profile.full_name,
      "timezone" => profile.timezone,
      "content_locale" => profile.content_locale,
      "allowed_embed_domains" => ["https://EXAMPLE.ORG/path", "example.org"]
    }

    refute Profile.changed?(profile, attrs)

    assert {:ok, {:ok, :unchanged, false}} =
             Repo.transaction(fn -> Profile.apply(profile.user, profile, attrs) end)

    {:ok, {:ok, :updated, false}} =
      Repo.transaction(fn ->
        Profile.apply(profile.user, profile, %{"allowed_embed_domains" => []})
      end)

    assert updated = Profiles.get_profile(profile.user_id)
    assert updated.allowed_embed_domains == ["none"]
    refute Profile.changed?(updated, %{"allowed_embed_domains" => []})
    assert updated.username == profile.username
    assert updated.content_locale == profile.content_locale
  end

  test "snapshots only the profile ID and the raw stored fields managed by the declaration" do
    profile = insert(:profile, username: "example-host")
    attrs = %{"username" => " example-host "}
    assert Profile.managed_values(nil, attrs) == nil
    assert Profile.managed_values(profile, %{}) == {profile.id, %{}}
    assert Profile.managed_values(profile, attrs) == {profile.id, %{username: "example-host"}}

    assert Profile.managed_values(%{profile | full_name: "New name"}, attrs) ==
             Profile.managed_values(profile, attrs)

    refute Profile.managed_values(%{profile | username: "new-name"}, attrs) ==
             Profile.managed_values(profile, attrs)
  end

  test "reports a concurrently occupied username with the safe native constraint outcome" do
    insert(:profile, username: "occupied-booking")
    profile = insert(:profile, username: "original-booking")

    assert {:error, :username_conflict} =
             Repo.transaction(fn ->
               case Profile.apply(profile.user, profile, %{"username" => "occupied-booking"}) do
                 {:error, code} -> Repo.rollback(code)
                 result -> result
               end
             end)

    assert Profiles.get_profile(profile.user_id).username == "original-booking"
  end
end
