defmodule Tymeslot.Repo.Migrations.CreateBookingEmailBrandsTest do
  @moduledoc "Verifies the booking email branding migration against an existing installation."

  use Tymeslot.DataCase, async: false

  alias Tymeslot.Auth.UserQueries
  alias Tymeslot.Emails.BookingBranding
  alias Tymeslot.Test.MigrationRunner

  @moduletag :database
  @moduletag :migrations
  @moduletag sync: :migrations

  @version 20_261_222_120_000

  test "adds no overrides for existing organizers and cascades newly saved ones on deletion" do
    existing = insert(:user)

    MigrationRunner.rerun!(@version)

    assert {:ok, %{id: id}} = UserQueries.get_user(existing.id)
    refute BookingBranding.get(id)
    assert {:ok, %{name: "Studio"}} = BookingBranding.update(id, %{name: "Studio"})
    assert {:ok, _deleted} = UserQueries.delete_user_row(existing)
    refute BookingBranding.get(id)
  end
end
