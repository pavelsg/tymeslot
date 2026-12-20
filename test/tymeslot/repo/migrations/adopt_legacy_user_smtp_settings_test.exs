defmodule Tymeslot.Repo.Migrations.AdoptLegacyUserSmtpSettingsTest do
  @moduledoc """
  Exercises the fork's upgrade path by reinstating the legacy schema while
  keeping the shared creation version recorded in Ecto.
  """

  use Tymeslot.DataCase, async: false

  alias Tymeslot.EmailSending.{SendingIdentityQueries, SendingIdentitySchema}
  alias Tymeslot.EmailSendingTestHelpers
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.MigrationRunner

  @moduletag :database
  @moduletag :migrations
  @moduletag sync: :migrations

  @version 20_261_220_120_000
  @host "smtp.example.com"
  @username "fixture-legacy-smtp-user"
  @password "fixture-legacy-smtp-password"

  test "an upstream installation keeps its existing bound credentials and revisions" do
    identity =
      EmailSendingTestHelpers.saved_smtp_settings(insert(:user), %{
        "host" => @host,
        "username" => @username,
        "password" => @password,
        "from_address" => "booking@example.com",
        "from_name" => "Bookings"
      })

    MigrationRunner.replay!(@version)
    assert SendingIdentityQueries.get_for_user(identity.user_id) == identity
    assert {:ok, @password} = SendingIdentitySchema.decrypt_credential(identity, :password)
  end

  test "adopts the old table and keeps the original active sender and test evidence" do
    restore_fork_schema()
    user = insert(:user)
    old_password = Encryption.encrypt(@password)
    {identity_id, tested_at} = insert_legacy_identity(user.id, old_password)

    MigrationRunner.replay!(@version)

    assert %SendingIdentitySchema{
             id: ^identity_id,
             host: @host,
             security: :starttls,
             enabled: true,
             revision: 3,
             tested_revision: 3,
             tested_at: ^tested_at,
             from_address: "booking@example.com",
             from_name: "Bookings",
             failing_notified_at: nil,
             failing_notice_owed: false
           } = identity = SendingIdentityQueries.get_for_user(user.id)

    assert {:ok, @username} = SendingIdentitySchema.decrypt_credential(identity, :username)
    assert {:ok, @password} = SendingIdentitySchema.decrypt_credential(identity, :password)

    assert {:error, :requires_reencryption} =
             Encryption.decrypt_with_status(identity.password_encrypted)

    assert identity.password_encrypted != old_password

    assert Repo.query!("SELECT to_regclass('user_smtp_settings') IS NULL").rows == [[true]]

    assert Repo.query!("""
           SELECT conname::text
           FROM pg_constraint
           WHERE conrelid = 'user_sending_identities'::regclass
             AND contype IN ('c', 'f', 'p')
           ORDER BY conname
           """).rows ==
             Enum.map(
               ~w(activation credentials pkey revision transport user_id_fkey),
               &["user_sending_identities_" <> &1]
             )

    assert Repo.query!("SELECT to_regclass('user_sending_identities_user_id_index') IS NOT NULL").rows ==
             [[true]]

    assert Repo.query!("SELECT pg_get_serial_sequence('user_sending_identities', 'id')").rows ==
             [["public.user_sending_identities_id_seq"]]

    MigrationRunner.replay!(@version)
    assert SendingIdentityQueries.get_for_user(user.id) == identity
  end

  test "refuses an unavailable credential and leaves the fork schema and row intact" do
    restore_fork_schema()
    user = insert(:user)
    old_password = "fixture-unreadable-ciphertext"
    {id, _tested_at} = insert_legacy_identity(user.id, old_password)

    error = assert_raise Ecto.MigrationError, fn -> MigrationRunner.replay!(@version) end
    assert error.message =~ "could not read the legacy SMTP credentials"
    refute error.message =~ old_password
    refute error.message =~ @username

    assert Repo.query!(
             "SELECT enabled, password_encrypted FROM user_smtp_settings WHERE id = $1",
             [id],
             log: false
           ).rows == [[true, old_password]]

    assert Repo.query!("SELECT to_regclass('user_sending_identities') IS NULL").rows == [[true]]
  end

  defp restore_fork_schema do
    Repo.query!("ALTER TABLE user_sending_identities RENAME TO user_smtp_settings")

    Repo.query!("""
    ALTER TABLE user_smtp_settings
      DROP CONSTRAINT user_sending_identities_credentials,
      ALTER COLUMN username_encrypted SET NOT NULL,
      ALTER COLUMN password_encrypted SET NOT NULL,
      DROP COLUMN failing_notified_at,
      DROP COLUMN failing_notice_owed
    """)

    for constraint <- ~w(pkey user_id_fkey transport revision activation) do
      Repo.query!("""
      ALTER TABLE user_smtp_settings
        RENAME CONSTRAINT user_sending_identities_#{constraint} TO user_smtp_settings_#{constraint}
      """)
    end

    Repo.query!(
      "ALTER INDEX user_sending_identities_user_id_index RENAME TO user_smtp_settings_user_id_index"
    )

    Repo.query!(
      "ALTER SEQUENCE user_sending_identities_id_seq RENAME TO user_smtp_settings_id_seq"
    )
  end

  defp insert_legacy_identity(user_id, password_encrypted) do
    %{rows: [[id, tested_at]]} =
      Repo.query!(
        """
        INSERT INTO user_smtp_settings (
          user_id, host, port, security, username_encrypted, password_encrypted, from_address,
          from_name, enabled, revision, tested_revision, tested_at, inserted_at, updated_at
        ) VALUES ($1, $2, 587, 'starttls', $3, $4, 'booking@example.com',
          'Bookings', true, 3, 3, now(), now(), now())
        RETURNING id, tested_at
        """,
        [user_id, @host, Encryption.encrypt(@username), password_encrypted],
        log: false
      )

    {id, DateTime.from_naive!(tested_at, "Etc/UTC")}
  end
end
