defmodule Tymeslot.Emails.BookingBrandingTest do
  @moduledoc "Checks persistence, logo validation and stale edits at the branding boundary."

  use Tymeslot.DataCase, async: true

  alias Tymeslot.Auth.UserQueries
  alias Tymeslot.Emails.BookingBranding
  alias Tymeslot.Test.MediaFixtures
  alias Vix.Vips.Image, as: VipsImage

  @moduletag :emails

  test "persists only supplied organizer settings and treats clearing as inheritance" do
    owner = insert(:user)
    other = insert(:user)
    refute BookingBranding.get(owner.id)

    assert {:ok, saved} =
             BookingBranding.update(owner.id, %{
               name: "  Studio  ",
               accent_color: "#Fa0",
               user_id: other.id
             })

    assert %{user_id: owner_id, name: "Studio", accent_color: "#ffaa00", logo_bytes: nil} = saved
    assert owner_id == owner.id
    refute BookingBranding.get(other.id)

    assert {:ok, ^saved} = BookingBranding.update(owner.id, %{accent_color: "#FFAA00"})
    assert {:ok, updated} = BookingBranding.update(owner.id, %{name: nil})
    assert updated.name == nil
    assert updated.accent_color == saved.accent_color
    assert {:ok, _deleted} = UserQueries.delete_user_row(owner)
    refute BookingBranding.get(owner.id)
  end

  test "rejects a stale change to the same field and merges independently changed fields" do
    owner = insert(:user)
    assert {:ok, first} = BookingBranding.update(owner.id, %{name: "First"}, expected: nil)

    assert {:ok, second} =
             BookingBranding.update(owner.id, %{name: "Winner"}, expected: first)

    assert {:error, :concurrent_change} =
             BookingBranding.update(owner.id, %{name: "Stale"}, expected: first)

    assert {:ok, ^second} =
             BookingBranding.update(owner.id, %{name: "Winner"}, expected: first)

    assert {:ok, combined} =
             BookingBranding.update(owner.id, %{accent_color: "#123456"}, expected: first)

    assert %{name: "Winner", accent_color: "#123456"} = combined
  end

  test "validates typed text and refuses non-image or oversized logo input before saving" do
    owner = insert(:user)

    for fields <- [
          %{name: "studio\nsecurity"},
          %{name: String.duplicate("é", 61)},
          %{name: <<255>>},
          %{accent_color: "#12345680"}
        ] do
      assert {:error, %Ecto.Changeset{valid?: false}} = BookingBranding.update(owner.id, fields)
      refute BookingBranding.get(owner.id)
    end

    for unsafe <- ["<svg/>", <<137, "PNG", 13, 10, 26, 10>>, :invalid] do
      assert {:error, :invalid_logo} = BookingBranding.update(owner.id, %{logo_bytes: unsafe})
    end

    assert {:error, :invalid_logo} =
             BookingBranding.prepare_logo(
               :binary.copy(<<0>>, BookingBranding.logo_max_bytes() + 1)
             )
  end

  test "corrects orientation and stores only a bounded inline PNG without identifying metadata" do
    owner = insert(:user)
    original = MediaFixtures.read!("gps_portrait.jpg")
    assert {:ok, brand} = BookingBranding.update(owner.id, %{logo_bytes: original})
    assert <<137, "PNG", _rest::binary>> = brand.logo_bytes
    assert [] == MediaFixtures.image_metadata_fields(brand.logo_bytes)
    assert {:ok, image} = VipsImage.new_from_buffer(brand.logo_bytes)
    assert VipsImage.height(image) in 1..400
    assert VipsImage.width(image) in 1..400
    assert VipsImage.height(image) > VipsImage.width(image)
    assert {:ok, ^brand} = BookingBranding.update(owner.id, %{logo_bytes: original})
    assert {:ok, cleared} = BookingBranding.update(owner.id, %{logo_bytes: nil})
    assert cleared.logo_bytes == nil
  end

  test "leaves untouched organizers without a row and refuses a missing owner" do
    owner = insert(:user)
    assert {:ok, %{name: nil}} = BookingBranding.update(owner.id, %{name: nil})
    refute BookingBranding.get(owner.id)
    assert {:error, :not_found} = BookingBranding.update(-1, %{name: "No organizer"})
  end
end
