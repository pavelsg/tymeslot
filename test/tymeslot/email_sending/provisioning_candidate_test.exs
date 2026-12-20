defmodule Tymeslot.EmailSending.ProvisioningCandidateTest do
  @moduledoc "Tests the read-only planning of one owner's SMTP changes."

  use Tymeslot.DataCase, async: true

  import Tymeslot.EmailSendingTestHelpers, only: [saved_smtp_settings: 2, saved_smtp_settings: 3]

  alias Tymeslot.EmailSending.{ProvisioningCandidate, SendingIdentityQueries}

  @moduletag :integration
  @moduletag :infrastructure

  @attrs %{
    "host" => "smtp.example.com",
    "security" => "starttls",
    "from_name" => "Bookings",
    "from_address" => "bookings@example.com",
    "username" => "smtp-username-canary",
    "password" => "smtp-password-canary"
  }

  test "new identities derive the port and default to disabled" do
    for {security, port} <- [{"starttls", "587"}, {"implicit_tls", "465"}] do
      declaration = %{@attrs | "security" => security}

      assert {:ok, %ProvisioningCandidate{} = plan} =
               ProvisioningCandidate.prepare(nil, declaration)

      assert plan.expected_version == :new
      assert plan.test?
      refute plan.activation_changed?
      refute plan.enabled
      assert plan.attrs == Map.put(declaration, "port", port)

      assert {:ok, %ProvisioningCandidate{enabled: true, activation_changed?: true}} =
               ProvisioningCandidate.prepare(nil, Map.put(declaration, "enabled", true))

      refute inspect(plan) =~ "smtp-username-canary"
      refute inspect(plan) =~ "smtp-password-canary"
    end
  end

  test "matching canonical values and plaintext credentials reuse existing test evidence" do
    owner = insert(:user)
    saved = saved_smtp_settings(owner, @attrs, enabled: true)

    declaration = %{
      @attrs
      | "host" => " SMTP.EXAMPLE.COM ",
        "from_name" => " Bookings ",
        "from_address" => " bookings@example.com "
    }

    for attrs <- [declaration, Map.drop(declaration, ["username", "password"])] do
      assert {:ok, plan} = ProvisioningCandidate.prepare(owner.id, attrs)
      assert plan.expected_version == {saved.id, saved.revision}
      assert plan.enabled
      refute plan.test?
      refute plan.activation_changed?
      assert plan.attrs == %{}
      assert SendingIdentityQueries.get_for_user(owner.id) == saved
    end
  end

  test "activation-only drift reuses the tested payload" do
    owner = insert(:user)
    saved = saved_smtp_settings(owner, @attrs)

    assert {:ok, plan} = ProvisioningCandidate.prepare(owner.id, %{"enabled" => true})
    assert plan.expected_version == {saved.id, saved.revision}
    assert plan.enabled
    assert plan.activation_changed?
    refute plan.test?
    assert plan.attrs == %{}
    assert SendingIdentityQueries.get_for_user(owner.id) == saved
  end

  test "a matching but untested revision requires a test before activation" do
    owner = insert(:user)

    saved =
      saved_smtp_settings(owner, @attrs, revision: 3, tested_revision: 2, tested_at: nil)

    assert {:ok, plan} = ProvisioningCandidate.prepare(owner.id, %{"enabled" => true})
    assert plan.expected_version == {saved.id, 3}
    assert plan.test?
    assert plan.enabled
    assert plan.activation_changed?
    assert plan.attrs == %{}
    assert SendingIdentityQueries.get_for_user(owner.id) == saved
  end

  test "disable-only is unchanged when absent or disabled and preserves unusable settings" do
    owner = insert(:user)
    attrs = %{"enabled" => false}

    for user_id <- [nil, owner.id] do
      assert {:ok, %ProvisioningCandidate{expected_version: :new} = plan} =
               ProvisioningCandidate.prepare(user_id, attrs)

      refute plan.activation_changed?
      refute plan.test?
    end

    saved =
      owner
      |> saved_smtp_settings(@attrs, enabled: true)
      |> change(password_encrypted: "unreadable")
      |> Repo.update!()

    assert {:ok, plan} = ProvisioningCandidate.prepare(owner.id, attrs)
    assert plan.activation_changed?
    refute plan.enabled
    refute plan.test?
    assert plan.attrs == %{}

    disabled = saved |> change(enabled: false) |> Repo.update!()

    assert {:ok, plan} = ProvisioningCandidate.prepare(owner.id, attrs)
    refute plan.activation_changed?
    refute plan.test?
    assert SendingIdentityQueries.get_for_user(owner.id) == disabled
  end

  test "only real edits are passed to native test-and-save" do
    owner = insert(:user)
    saved = saved_smtp_settings(owner, @attrs)
    attrs = %{@attrs | "password" => "new-password", "from_name" => "New name"}

    assert {:ok, plan} = ProvisioningCandidate.prepare(owner.id, attrs)
    assert plan.test?
    refute plan.activation_changed?
    assert plan.attrs == Map.take(attrs, ["password", "from_name"])
    assert SendingIdentityQueries.get_for_user(owner.id) == saved
  end

  test "a different host or port needs both explicitly supplied credentials" do
    owner = insert(:user)
    saved = saved_smtp_settings(owner, @attrs)
    credentials = Map.take(@attrs, ["username", "password"])

    for edit <- [%{"host" => "other.example.com"}, %{"security" => "implicit_tls"}] do
      assert {:error, :invalid_manifest} = ProvisioningCandidate.prepare(owner.id, edit)

      for key <- Map.keys(credentials) do
        assert {:error, :invalid_manifest} =
                 ProvisioningCandidate.prepare(owner.id, Map.put(edit, key, credentials[key]))
      end

      assert {:ok, plan} = ProvisioningCandidate.prepare(owner.id, Map.merge(edit, credentials))
      assert plan.test?
      assert Map.take(plan.attrs, ["username", "password"]) == credentials
      assert Enum.all?(edit, fn {key, value} -> plan.attrs[key] == value end)
      assert SendingIdentityQueries.get_for_user(owner.id) == saved
    end
  end

  test "unreadable stored credentials require replacement outside a disable-only request" do
    owner = insert(:user)

    saved =
      owner
      |> saved_smtp_settings(@attrs)
      |> change(password_encrypted: "unreadable")
      |> Repo.update!()

    assert {:error, :invalid_manifest} =
             ProvisioningCandidate.prepare(owner.id, %{"from_name" => "New name"})

    assert {:ok, plan} = ProvisioningCandidate.prepare(owner.id, @attrs)
    assert plan.test?
    assert plan.attrs == Map.take(@attrs, ["password"])
    assert SendingIdentityQueries.get_for_user(owner.id) == saved
  end

  test "rejects malformed candidate arguments without exposing submitted values" do
    assert {:error, :invalid_manifest} = ProvisioningCandidate.prepare(-1, @attrs)

    assert {:error, :invalid_manifest} =
             ProvisioningCandidate.prepare(9_223_372_036_854_775_808, @attrs)

    assert {:error, :invalid_manifest} = ProvisioningCandidate.prepare(nil, 42)
    assert {:error, :invalid_manifest} = ProvisioningCandidate.prepare(nil, %URI{})

    for {key, value} <- [
          {"enabled", "false"},
          {"port", 587},
          {"username", " "},
          {"password", <<255>>},
          {"host", "127.0.0.1"},
          {"unknown", "secret"},
          {:host, "smtp.example.com"}
        ] do
      assert {:error, :invalid_manifest} =
               ProvisioningCandidate.prepare(nil, Map.put(@attrs, key, value))
    end
  end
end
