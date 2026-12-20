defmodule Tymeslot.Provisioning.DependentResourceRaceTest do
  @moduledoc """
  Confirms that independently read branding, SMTP and calendar revisions
  survive preflight and prevent stale writes after an identity race.
  """

  use Tymeslot.DataCase, async: false

  import Tymeslot.Test.RaceConductor, only: [unboxed: 1]

  alias Ecto.Changeset
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.EmailSending.SendingIdentitySchema
  alias Tymeslot.Provisioning
  alias Tymeslot.Provisioning.{ClaimSchema, Report}
  alias Tymeslot.Repo
  alias Tymeslot.Security.Encryption
  alias Tymeslot.Test.RaceConductor
  alias Tymeslot.ThemeCustomizations

  @moduletag :infrastructure
  @moduletag :integration
  @moduletag :tmp_dir
  @moduletag sync: :sandbox

  setup do
    suffix = Integer.to_string(System.unique_integer([:positive]))
    email = "provision-resource-race-#{suffix}@example.com"

    {user, profile} =
      unboxed(fn ->
        user = insert(:user, email: email)
        {user, insert(:profile, user: user, username: "initial-" <> suffix)}
      end)

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete_all(from(c in ClaimSchema, where: c.email == ^email))
        Repo.delete_all(from(u in UserSchema, where: u.id == ^user.id))
      end)
    end)

    RaceConductor.attach_parking()
    %{user: user, profile: profile, project: "p" <> suffix}
  end

  test "a concurrent branding, SMTP and calendar edit cannot replace the preflight write baselines",
       %{user: user, profile: profile, project: project, tmp_dir: dir} do
    username = "host-" <> project
    {sender, calendar} = seed_dependents(user, profile)

    attrs = %{
      "profile" => %{"username" => username},
      "branding" => %{
        "theme" => %{
          "name" => "paper",
          "settings" => %{"color_scheme" => "paper_ocean", "colour_mode" => "dark"}
        }
      },
      "smtp" => %{"enabled" => false},
      "calendars" => %{"work" => %{"name" => "Stale calendar"}}
    }

    path = stage_identity(dir, project, user.email, attrs)

    winner =
      stage_identity(
        dir,
        project,
        user.email,
        Map.take(attrs, ["profile"]),
        "winner.json"
      )

    # Pause on the final dependent DB read. All the candidate revisions have
    # now been observed, but apply has not acquired any write locks.
    assert {:ok, %Report{ok: false, changed: false} = refused} =
             during_preflight(
               fn ->
                 unboxed(fn -> Provisioning.reconcile_calendars_file(path, check: false) end)
               end,
               fn ->
                 assert {:ok, %Report{ok: true, changed: true}} = apply_file(winner)

                 unboxed(fn ->
                   assert {:ok, _brand} =
                            ThemeCustomizations.upsert_theme_customization(profile.id, "3", %{
                              "color_scheme" => "paper_rose"
                            })

                   sender
                   |> Changeset.change(
                     revision: 2,
                     tested_revision: 2,
                     from_name: "Winning sender"
                   )
                   |> Repo.update!()

                   calendar |> Changeset.change(name: "Winning calendar") |> Repo.update!()
                 end)
               end
             )

    assert refused.accounts[user.email].resources["profile"].status == :unchanged

    for resource <- ["branding", "smtp", "calendars.work"] do
      assert %{account: user.email, resource: resource, code: :concurrent_change} in refused.errors
    end

    unboxed(fn ->
      assert ThemeCustomizations.get_by_profile_and_theme(profile.id, "3").settings[
               "color_scheme"
             ] ==
               "paper_rose"

      assert %{enabled: true, revision: 2, from_name: "Winning sender"} = Repo.reload!(sender)
      assert Repo.reload!(calendar).name == "Winning calendar"
      assert Repo.reload!(profile).username == username
    end)
  end

  defp seed_dependents(user, profile) do
    unboxed(fn ->
      assert {:ok, _brand} =
               ThemeCustomizations.upsert_theme_customization(profile.id, "3", %{
                 "color_scheme" => "paper_ocean"
               })

      # Seed a tested identity directly. The stale disable command should
      # encounter the revision guard without making any provider request.
      sender =
        %SendingIdentitySchema{
          user_id: user.id,
          enabled: true,
          tested_revision: 1,
          tested_at: DateTime.utc_now()
        }
        |> SendingIdentitySchema.changeset(%{
          host: "smtp.example.com",
          port: 587,
          security: :starttls,
          username: "fixture-user",
          password: "fixture-password",
          from_address: user.email,
          from_name: "Initial sender"
        })
        |> SendingIdentitySchema.encrypt_credentials()
        |> Repo.insert!()

      calendar =
        insert(:calendar_integration,
          user: user,
          managed_key: "work",
          base_url: "https://calendar.example.com",
          provider_account_id: "https://calendar.example.com||fixture",
          username_encrypted: Encryption.encrypt("fixture")
        )

      {sender, calendar}
    end)
  end

  defp stage_identity(dir, project, email, attrs, filename \\ "manifest.json") do
    path = Path.join(dir, filename)
    File.chmod!(dir, 0o700)

    File.write!(
      path,
      Jason.encode!(%{schema_version: 1, project_id: project, accounts: %{email => attrs}})
    )

    File.chmod!(path, 0o600)
    path
  end

  defp apply_file(path),
    do: unboxed(fn -> Provisioning.reconcile_identity_file(path, check: false) end)

  defp during_preflight(contender, commit) do
    test_pid = self()

    waiting =
      Task.async(fn ->
        RaceConductor.arm(RaceConductor.park_here(test_pid), &calendar_read?/1)
        contender.()
      end)

    assert_receive {:parked, waiting_pid}, 10_000

    try do
      commit.()
    after
      send(waiting_pid, :release)
    end

    Task.await(waiting, 10_000)
  end

  defp calendar_read?(%{source: "calendar_integrations", query: query}),
    do: String.starts_with?(query, "SELECT")

  defp calendar_read?(_metadata), do: false
end
