defmodule Tymeslot.Repo.Migrations.CreateProvisioningAccountClaimsTest do
  @moduledoc "Checks project claims against the actual migration and database constraints."

  use Tymeslot.DataCase, async: false

  alias Tymeslot.Auth.{UserQueries, UserSchema}
  alias Tymeslot.Provisioning.{ClaimQueries, ClaimSchema}
  alias Tymeslot.Test.MigrationRunner

  @moduletag :database
  @moduletag :migrations
  @moduletag sync: :migrations

  @version 20_261_220_124_425

  test "migration leaves existing users unclaimed" do
    user = insert(:user)

    MigrationRunner.rerun!(@version)

    assert Repo.get!(UserSchema, user.id).email == user.email
    assert [] == ClaimQueries.lookup([user.email], [user.id])
  end

  test "independent constraints reserve the normalized email and the native user" do
    alice = insert(:user, email: "alice@example.com")
    bob = insert(:user, email: "bob@example.com")

    assert {:ok, %ClaimSchema{project_id: "alpha", email: "alice@example.com"} = alice_claim} =
             ClaimQueries.insert("alpha", "  ALICE@example.com ", alice.id)

    assert {:error, duplicate} = ClaimQueries.insert("beta", "Alice@Example.COM", bob.id)
    assert {:email, {_message, details}} = List.keyfind(duplicate.errors, :email, 0)
    assert details[:constraint] == :unique

    assert {:error, duplicate} = ClaimQueries.insert("alpha", "old@example.com", alice.id)
    assert {:user_id, {_message, details}} = List.keyfind(duplicate.errors, :user_id, 0)
    assert details[:constraint] == :unique

    assert {:ok, bob_claim} = ClaimQueries.insert("alpha", bob.email, bob.id)
    assert ClaimQueries.lookup([alice.email], []) == [alice_claim]
    assert ClaimQueries.lookup([], [bob.id]) == [bob_claim]
    assert ClaimQueries.lookup([alice.email], [bob.id]) == [alice_claim, bob_claim]
    assert ClaimQueries.lookup([alice.email], [alice.id], lock: true) == [alice_claim]
  end

  test "deletion clears the user ID but retains the address reservation" do
    user = insert(:user)
    assert {:ok, original} = ClaimQueries.insert("example", user.email, user.id)
    assert {:ok, _deleted} = UserQueries.delete_user_row(user)

    assert [%ClaimSchema{project_id: "example", user_id: nil} = tombstone] =
             ClaimQueries.lookup([user.email], [])

    assert tombstone.id == original.id
    assert [] == ClaimQueries.lookup([], [user.id])

    replacement = insert(:user, email: user.email)
    assert {:error, conflict} = ClaimQueries.insert("example", replacement.email, replacement.id)
    assert %{email: [_message]} = errors_on(conflict)

    other = insert(:user)
    assert {:ok, _claim} = ClaimQueries.insert("example", other.email, other.id)
    assert {:ok, _deleted} = UserQueries.delete_user_row(other)

    assert [%ClaimSchema{user_id: nil}, %ClaimSchema{user_id: nil}] =
             ClaimQueries.lookup([user.email, other.email], [])
  end

  test "rejects malformed or incomplete initial bindings" do
    user = insert(:user)

    for {project, email, user_id, field} <- [
          {"UPPER", user.email, user.id, :project_id},
          {"space here", user.email, user.id, :project_id},
          {"example", "bad email", user.id, :email},
          {"example", <<255, "@example.com">>, user.id, :email},
          {"example", user.email, nil, :user_id},
          {"example", user.email, 0, :user_id},
          {"example", user.email, 9_223_372_036_854_775_808, :user_id}
        ] do
      assert {:error, changeset} = ClaimQueries.insert(project, email, user_id)
      assert Map.has_key?(errors_on(changeset), field)
    end
  end
end
