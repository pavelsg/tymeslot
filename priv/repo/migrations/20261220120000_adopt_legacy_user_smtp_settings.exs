defmodule Tymeslot.Repo.Migrations.AdoptLegacyUserSmtpSettings do
  @moduledoc """
  Upgrades the fork's revisioned SMTP identities to the upstream schema.

  Both versions recorded the same creation migration, so Ecto will skip the
  upstream table creation on an existing fork database. Preserve row IDs and
  test evidence, and bind the credentials to their original owner and server
  through the native encryption API. A missing key or corrupt credential
  aborts the transaction so the operator can still recover the original data.
  """

  use Ecto.Migration

  alias Tymeslot.EmailSending.SendingIdentitySchema
  alias Tymeslot.Security.Encryption

  # This is a cutover of the fork-only table. The new application boots after
  # migration and upstream installations already have the new table.
  # excellent_migrations:safety-assured-for-this-file table_renamed
  # excellent_migrations:safety-assured-for-this-file check_constraint_added
  # excellent_migrations:safety-assured-for-this-file raw_sql_executed

  @page_size 500

  @doc "Adopts the fork table in one transaction, or leaves the upstream table as it is."
  def up do
    case {exists?("user_smtp_settings"), exists?("user_sending_identities")} do
      {true, false} -> adopt_legacy_table()
      {false, true} -> :ok
      {true, true} -> raise Ecto.MigrationError, "both SMTP identity tables exist"
      {false, false} -> raise Ecto.MigrationError, "neither SMTP identity table exists"
    end
  end

  @doc "Refuses a downgrade that would remove owner and server binding."
  def down do
    raise Ecto.MigrationError,
          "the SMTP identity upgrade requires restoring a pre-upgrade backup to downgrade"
  end

  defp exists?(name) do
    %{rows: [[exists]]} = repo().query!("SELECT to_regclass($1) IS NOT NULL", [name])
    exists
  end

  defp adopt_legacy_table do
    rename(table(:user_smtp_settings), to: table(:user_sending_identities))

    execute("""
    ALTER TABLE user_sending_identities
      ALTER COLUMN username_encrypted DROP NOT NULL,
      ALTER COLUMN password_encrypted DROP NOT NULL,
      ADD COLUMN failing_notified_at timestamp(6) without time zone,
      ADD COLUMN failing_notice_owed boolean DEFAULT false NOT NULL
    """)

    for constraint <- ~w(pkey user_id_fkey transport revision activation) do
      execute("""
      ALTER TABLE user_sending_identities
        RENAME CONSTRAINT user_smtp_settings_#{constraint} TO user_sending_identities_#{constraint}
      """)
    end

    execute(
      "ALTER INDEX user_smtp_settings_user_id_index RENAME TO user_sending_identities_user_id_index"
    )

    execute("ALTER SEQUENCE user_smtp_settings_id_seq RENAME TO user_sending_identities_id_seq")

    create(
      constraint(:user_sending_identities, :user_sending_identities_credentials,
        check:
          "(username_encrypted IS NULL) = (password_encrypted IS NULL) AND " <>
            "(username_encrypted IS NOT NULL OR (tested_revision IS NULL AND tested_at IS NULL))"
      )
    )

    # Keep the table lock until every row is rebound. An old binary cannot
    # edit a legacy row after the upgrade has inspected it.
    flush()
    rebind_after(nil)
  end

  defp rebind_after(last_id) do
    %{rows: rows} =
      repo().query!(
        """
        SELECT id, user_id, host, port, username_encrypted, password_encrypted
        FROM user_sending_identities
        WHERE $1::bigint IS NULL OR id > $1
        ORDER BY id
        LIMIT #{@page_size}
        """,
        [last_id],
        log: false
      )

    case rows do
      [] ->
        :ok

      rows ->
        update_credentials(rows)
        rebind_after(rows |> List.last() |> hd())
    end
  end

  defp update_credentials(rows) do
    values =
      Enum.map(rows, fn [id, user_id, host, port, username, password] ->
        server = %{user_id: user_id, host: host, port: port}

        [id, bind!(username, server, :username), bind!(password, server, :password)]
      end)

    repo().query!(
      """
      UPDATE user_sending_identities AS s
      SET username_encrypted = d.username, password_encrypted = d.password
      FROM unnest($1::bigint[], $2::bytea[], $3::bytea[]) AS d(id, username, password)
      WHERE s.id = d.id
      """,
      Enum.zip_with(values, & &1),
      log: false
    )
  end

  defp bind!(ciphertext, server, field) do
    case Encryption.decrypt_with_status(ciphertext) do
      {:ok, value} when is_binary(value) and byte_size(value) > 0 ->
        Encryption.encrypt(value, SendingIdentitySchema.credential_context(server, field))

      _unavailable ->
        raise Ecto.MigrationError,
              "could not read the legacy SMTP credentials for user ID #{server.user_id}. " <>
                "Restore the original encryption keys or repair that identity on the previous release, then retry."
    end
  end
end
