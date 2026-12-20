defmodule Tymeslot.Provisioning.IdentityRaceTest do
  @moduledoc """
  Exercises provisioning with independently committed PostgreSQL transactions.
  Parks contenders at specific reads or writes to cover the preflight
  snapshot and the locked apply path independently of scheduler timing.
  """

  use Tymeslot.DataCase, async: false

  import Tymeslot.AuthTestHelpers, only: [isolated_request_opts: 0]
  import Tymeslot.Test.RaceConductor, only: [race: 1, unboxed: 1]

  alias Tymeslot.Auth.{Registration, UserQueries, UserSchema}
  alias Tymeslot.Availability.AvailabilityScheduleSchema
  alias Tymeslot.EmailSending.SendingIdentitySchema
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.Profiles
  alias Tymeslot.Profiles.ProfileSchema
  alias Tymeslot.Provisioning
  alias Tymeslot.Provisioning.{AccountLifecycle, ClaimSchema, Manifest, Preflight, Report}
  alias Tymeslot.RateLimiterTestHelpers
  alias Tymeslot.Repo
  alias Tymeslot.Security.{Encryption, Password}
  alias Tymeslot.Test.RaceConductor
  alias Tymeslot.ThemeCustomizations

  @moduletag :infrastructure
  @moduletag :integration
  @moduletag sync: :sandbox

  setup do
    suffix = Integer.to_string(System.unique_integer([:positive]))
    emails = ["provision-race-a-#{suffix}@example.com", "provision-race-b-#{suffix}@example.com"]
    project = "p" <> suffix

    on_exit(fn ->
      unboxed(fn ->
        user_ids = Repo.all(from(u in UserSchema, where: u.email in ^emails, select: u.id))
        job_user_ids = Enum.map(user_ids, &Integer.to_string/1)

        Repo.delete_all(
          from(j in Oban.Job, where: fragment("?->>'user_id'", j.args) in ^job_user_ids)
        )

        Repo.delete_all(from(c in ClaimSchema, where: c.email in ^emails))
        Repo.delete_all(from(u in UserSchema, where: u.id in ^user_ids))
      end)
    end)

    RaceConductor.attach_parking()
    %{emails: emails, project: project, hash: Password.hash_password("FixtureProvision123!")}
  end

  test "only one project can claim the same missing email", ctx do
    [email | _other] = ctx.emails
    another_project = ctx.project <> "-other"
    declaration = new_account(ctx)

    manifests =
      for project <- [ctx.project, another_project],
          do: prepare(project, email, declaration)

    results = race_at(manifests, RaceConductor.insert_into("users"))

    assert Enum.sort(Enum.map(results, &account_outcome/1)) ==
             [:created, {:failed, :account_claim_conflict}]

    winner = Enum.find_index(results, &(account_outcome(&1) == :created))
    project = Enum.at([ctx.project, another_project], winner)
    assert_seeded_once(email, project)
  end

  test "two identical runs from the same project converge on one claim and one bootstrap", ctx do
    [email | _other] = ctx.emails
    plan = prepare(ctx.project, email, new_account(ctx))

    results = race_at([plan, plan], RaceConductor.insert_into("users"))

    assert Enum.sort(Enum.map(results, &account_outcome/1)) == [:created, :unchanged]
    assert Enum.sort(Enum.map(results, &profile_outcome/1)) == [:created, :unchanged]
    assert_seeded_once(email, ctx.project)
  end

  @tag :tmp_dir
  test "an identical apply converges when another invocation commits during preflight", ctx do
    [first, second] = ctx.emails
    username = "host-" <> ctx.project
    declaration = new_account(ctx)
    named = Map.put(declaration, "profile", %{"username" => username})

    for {email, attrs} <- [{first, declaration}, {second, named}] do
      path = stage_identity(ctx.tmp_dir, ctx.project, email, attrs)

      assert {:ok, %Report{ok: true, changed: false, errors: []} = converged} =
               apply_during_preflight(path, email)

      assert converged.accounts[email].resources["account"].status == :unchanged
      assert converged.accounts[email].resources["profile"].status == :unchanged
      assert_seeded_once(email, ctx.project)
    end

    assert unboxed(fn -> Repo.get_by!(ProfileSchema, username: username).username end) == username
  end

  @tag :tmp_dir
  test "a shared username does not let a stale apply overwrite the winning name", ctx do
    [email | _other] = ctx.emails
    username = "host-" <> ctx.project
    initial = Map.put(new_account(ctx), "profile", %{"full_name" => "Before"})
    initial_path = stage_identity(ctx.tmp_dir, ctx.project, email, initial, "initial.json")
    assert {:ok, %Report{ok: true}} = apply_file(initial_path)

    stale = %{"profile" => %{"username" => username, "full_name" => "Stale name"}}
    winner = put_in(stale, ["profile", "full_name"], "Winning name")
    stale_path = stage_identity(ctx.tmp_dir, ctx.project, email, stale)
    winner_path = stage_identity(ctx.tmp_dir, ctx.project, email, winner, "winner.json")

    assert {:ok, %Report{ok: false, changed: false} = refused} =
             during_preflight(fn -> apply_file(stale_path) end, fn ->
               assert {:ok, %Report{changed: true}} = apply_file(winner_path)
             end)

    assert refused.accounts[email].resources["profile"].status == :failed
    assert %{account: email, resource: "profile", code: :concurrent_change} in refused.errors

    assert {:ok, %Report{changed: false}} = apply_file(winner_path)
    assert_seeded_once(email, ctx.project)
  end

  @tag :tmp_dir
  test "identical updates to an existing account converge without another username attempt",
       ctx do
    {user, profile} = existing_identity(ctx)
    username = "host-" <> ctx.project
    attrs = %{"profile" => %{"username" => " " <> username, "full_name" => "Winning name"}}
    path = stage_identity(ctx.tmp_dir, ctx.project, user.email, attrs)

    assert {:ok, %Report{ok: true, changed: false, errors: []} = result} =
             during_preflight(fn -> apply_file(path) end, fn ->
               assert {:ok, %Report{ok: true, changed: true}} = apply_file(path)
               RateLimiterTestHelpers.exhaust_limit!(:username_change, "user:#{user.id}")
             end)

    assert result.accounts[user.email].resources["profile"].status == :unchanged

    unboxed(fn ->
      assert %{username: ^username, full_name: "Winning name"} = Repo.reload!(profile)
    end)
  end

  @tag :tmp_dir
  test "a shared username does not mask another invocation's managed account edit", ctx do
    {user, profile} = existing_identity(ctx)
    username = "host-" <> ctx.project

    attrs = %{
      "account" => %{"locale" => "de"},
      "profile" => %{"username" => username}
    }

    path = stage_identity(ctx.tmp_dir, ctx.project, user.email, attrs)
    winner = put_in(attrs, ["account", "locale"], "en")
    winner_path = stage_identity(ctx.tmp_dir, ctx.project, user.email, winner, "winner.json")

    assert {:ok, %Report{ok: false, changed: false} = refused} =
             during_preflight(fn -> apply_file(path) end, fn ->
               assert {:ok, %Report{ok: true, changed: true}} = apply_file(winner_path)
             end)

    assert %{account: user.email, resource: "account", code: :concurrent_change} in refused.errors

    unboxed(fn ->
      assert Repo.reload!(user).locale == "en"
      assert Repo.reload!(profile).username == username
    end)
  end

  @tag :tmp_dir
  test "an apply preserves unrelated account and profile fields edited during preflight", ctx do
    {user, profile} = existing_identity(ctx)
    username = "host-" <> ctx.project
    attrs = %{"profile" => %{"username" => username, "full_name" => "From inventory"}}
    path = stage_identity(ctx.tmp_dir, ctx.project, user.email, attrs)

    assert {:ok, %Report{ok: true, changed: true}} =
             during_preflight(fn -> apply_file(path) end, fn ->
               unboxed(fn ->
                 assert {:ok, _user} = UserQueries.update_user_locale(user, "de")

                 assert {:ok, _profile} =
                          Profiles.update_basic_details(profile, %{"timezone" => "Asia/Tokyo"})
               end)
             end)

    unboxed(fn ->
      assert Repo.reload!(user).locale == "de"

      assert %{username: ^username, full_name: "From inventory", timezone: "Asia/Tokyo"} =
               Repo.reload!(profile)
    end)
  end

  @tag :tmp_dir
  test "a dashboard username and timezone edit during preflight survives a stale apply", ctx do
    {user, profile} = existing_identity(ctx)
    username = "host-" <> ctx.project
    attrs = %{"profile" => %{"username" => username, "timezone" => "Asia/Tokyo"}}
    path = stage_identity(ctx.tmp_dir, ctx.project, user.email, attrs)

    assert {:ok, %Report{ok: false, changed: false} = refused} =
             during_preflight(fn -> apply_file(path) end, fn ->
               unboxed(fn ->
                 assert {:ok, renamed} = Profiles.change_username(profile, username)

                 assert {:ok, _profile} =
                          Profiles.update_basic_details(renamed, %{"timezone" => "Europe/Paris"})
               end)
             end)

    assert %{account: user.email, resource: "profile", code: :concurrent_change} in refused.errors

    unboxed(fn ->
      assert %{username: ^username, timezone: "Europe/Paris"} = Repo.reload!(profile)
      refute Repo.get_by(ClaimSchema, email: user.email)
    end)
  end

  @tag :tmp_dir
  test "a competing project claim made during preflight keeps its binding and profile", ctx do
    {user, profile} = existing_identity(ctx)
    username = "host-" <> ctx.project
    attrs = %{"profile" => %{"username" => username, "full_name" => "Winning name"}}
    path = stage_identity(ctx.tmp_dir, ctx.project, user.email, attrs)
    winner = ctx.project <> "-other"
    winner_path = stage_identity(ctx.tmp_dir, winner, user.email, attrs, "winner.json")

    assert {:ok, %Report{ok: false, changed: false} = refused} =
             during_preflight(fn -> apply_file(path) end, fn ->
               assert {:ok, %Report{ok: true, changed: true}} = apply_file(winner_path)
             end)

    assert %{account: user.email, resource: "account", code: :account_claim_conflict} in refused.errors

    unboxed(fn ->
      assert %{username: ^username, full_name: "Winning name"} = Repo.reload!(profile)
      assert %{project_id: ^winner} = Repo.get_by!(ClaimSchema, email: user.email)
    end)
  end

  @tag :tmp_dir
  test "a concurrent branding, SMTP and calendar edit cannot replace the preflight write baselines",
       ctx do
    {user, profile} = existing_identity(ctx)
    username = "host-" <> ctx.project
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

    path = stage_identity(ctx.tmp_dir, ctx.project, user.email, attrs)

    winner =
      stage_identity(
        ctx.tmp_dir,
        ctx.project,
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
                   |> Ecto.Changeset.change(
                     revision: 2,
                     tested_revision: 2,
                     from_name: "Winning sender"
                   )
                   |> Repo.update!()

                   calendar |> Ecto.Changeset.change(name: "Winning calendar") |> Repo.update!()
                 end)
               end,
               &calendar_read?/1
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

  test "a matching claim committed after a missing-user read converges on retry", ctx do
    [email | _other] = ctx.emails
    plan = prepare(ctx.project, email, new_account(ctx))
    test_pid = self()

    waiting =
      Task.async(fn ->
        unboxed(fn ->
          RaceConductor.arm(RaceConductor.park_here(test_pid), &user_lock_read?/1,
            must_park: true
          )

          apply_plan(plan)
        end)
      end)

    assert_receive {:parked, waiting_pid}, 10_000

    try do
      assert account_outcome(unboxed(fn -> apply_plan(plan) end)) == :created
    after
      send(waiting_pid, :release)
    end

    result = Task.await(waiting, 10_000)
    assert account_outcome(result) == :unchanged
    assert profile_outcome(result) == :unchanged
    assert_seeded_once(email, ctx.project)
  end

  test "competing usernames leave the losing identity and its defaults rolled back", ctx do
    [first, second] = ctx.emails
    username = "host-" <> ctx.project
    declaration = Map.put(new_account(ctx), "profile", %{"username" => username})

    manifests =
      for email <- ctx.emails,
          do: prepare(ctx.project, email, declaration)

    results = race_at(manifests, &username_write?/1)

    assert Enum.sort(Enum.map(results, &profile_outcome/1)) ==
             [:created, {:failed, :username_conflict}]

    {winner, loser} =
      if profile_outcome(hd(results)) == :created, do: {first, second}, else: {second, first}

    assert_seeded_once(winner, ctx.project)
    assert unboxed(fn -> Repo.get_by(UserSchema, email: loser) end) == nil
    assert unboxed(fn -> Repo.get_by(ClaimSchema, email: loser) end) == nil
  end

  test "a signup that wins the email race keeps its original credentials and verification", ctx do
    [email | _other] = ctx.emails
    plan = prepare(ctx.project, email, new_account(ctx))
    test_pid = self()
    signup_password = "FixtureSignupPassword123!"

    signup =
      Task.async(fn ->
        unboxed(fn ->
          RaceConductor.arm(RaceConductor.park_here(test_pid), RaceConductor.insert_into("users"),
            must_park: true
          )

          Registration.register_user(
            signup_params(email, signup_password),
            isolated_request_opts()
          )
        end)
      end)

    assert_receive {:parked, signup_pid}, 10_000

    provisioner = Task.async(fn -> unboxed(fn -> apply_plan(plan) end) end)

    try do
      assert RaceConductor.await_finished_or_blocked(provisioner) == :blocked
    after
      send(signup_pid, :release)
    end

    assert {:ok, %UserSchema{} = signed_up, _message} = Task.await(signup, 10_000)
    assert account_outcome(Task.await(provisioner, 10_000)) == {:failed, :concurrent_change}

    unboxed(fn ->
      stored = Repo.get!(UserSchema, signed_up.id)
      assert stored.password_hash == signed_up.password_hash
      assert stored.verified_at == signed_up.verified_at
      assert stored.is_admin == signed_up.is_admin
      assert Password.verify_password(signup_password, stored.password_hash)
      assert Repo.get_by(ClaimSchema, email: email) == nil
    end)
  end

  test "a dashboard edit racing apply survives the stale preflight snapshot", ctx do
    [email | _other] = ctx.emails

    profile =
      unboxed(fn ->
        user = insert(:user, email: email)
        insert(:profile, user: user, full_name: "Before")
      end)

    plan = prepare(ctx.project, email, %{"profile" => %{"full_name" => "From inventory"}})
    test_pid = self()

    editor =
      Task.async(fn ->
        unboxed(fn ->
          Repo.transaction(fn ->
            {:ok, edited} =
              Profiles.update_basic_details(profile, %{"full_name" => "From dashboard"})

            {:ok, :released} = RaceConductor.park_here(test_pid).(nil)
            edited
          end)
        end)
      end)

    assert_receive {:parked, editor_pid}, 10_000
    provisioner = Task.async(fn -> unboxed(fn -> apply_plan(plan) end) end)

    try do
      assert RaceConductor.await_finished_or_blocked(provisioner) == :blocked
    after
      send(editor_pid, :release)
    end

    assert {:ok, %ProfileSchema{full_name: "From dashboard"}} = Task.await(editor, 10_000)
    result = Task.await(provisioner, 10_000)
    assert {:failed, :concurrent_change} in [account_outcome(result), profile_outcome(result)]

    unboxed(fn ->
      assert Repo.reload!(profile).full_name == "From dashboard"
      assert Repo.get_by(ClaimSchema, email: email) == nil
    end)
  end

  test "apply reports quota exhaustion after preflight and rolls back that account", ctx do
    [email | _other] = ctx.emails

    {user, profile} =
      unboxed(fn ->
        user = insert(:user, email: email, name: "Before")
        {user, insert(:profile, user: user, username: "original-host", full_name: "Before")}
      end)

    declaration = %{
      "account" => %{"name" => "From inventory"},
      "profile" => %{"username" => "next-host", "full_name" => "New name"}
    }

    plan = prepare(ctx.project, email, declaration)
    RateLimiterTestHelpers.exhaust_limit!(:username_change, "user:#{user.id}")

    result = unboxed(fn -> apply_plan(plan) end)
    assert account_outcome(result) == :blocked
    assert profile_outcome(result) == {:failed, :username_rate_limited}

    unboxed(fn ->
      assert Repo.reload!(user).name == user.name
      assert %{username: "original-host", full_name: "Before"} = Repo.reload!(profile)
      refute Repo.get_by(ClaimSchema, email: email)
    end)
  end

  defp existing_identity(%{emails: [email | _other], project: project}) do
    unboxed(fn ->
      user = insert(:user, email: email, locale: "fr")
      profile = insert(:profile, user: user, username: "initial-" <> project, full_name: "Before")
      {user, profile}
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

  defp apply_during_preflight(path, email) do
    during_preflight(fn -> apply_file(path) end, fn ->
      assert {:ok, %Report{ok: true, changed: true} = winner} = apply_file(path)
      assert winner.accounts[email].resources["account"].status == :created
      assert winner.accounts[email].resources["profile"].status == :created
    end)
  end

  defp apply_file(path),
    do: unboxed(fn -> Provisioning.reconcile_identity_file(path, check: false) end)

  defp during_preflight(contender, commit, match \\ &preflight_owner_read?/1) do
    test_pid = self()

    waiting =
      Task.async(fn ->
        RaceConductor.arm(RaceConductor.park_here(test_pid), match)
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

  defp prepare(project, email, declaration) do
    manifest = %Manifest{project_id: project, accounts: %{email => declaration}}

    {:ok, snapshots} =
      unboxed(fn -> Preflight.prepare(manifest, "/unused/manifest.json", :apply) end)

    {project, email, declaration, Map.fetch!(snapshots, email)}
  end

  defp new_account(ctx),
    do: %{"account" => %{"password_hash" => ctx.hash, "name" => "Race owner"}}

  defp apply_plan({project, email, declaration, snapshot}),
    do: AccountLifecycle.reconcile(project, email, declaration, snapshot, :apply)

  # At least one successful write must park. The losing contender may settle
  # after a uniqueness error or observe the now-occupied key under its locks.
  defp race_at(plans, match) do
    test_pid = self()
    ref = make_ref()

    results =
      race(
        for plan <- plans do
          fn hold ->
            RaceConductor.arm(
              fn arg ->
                send(test_pid, {:write_parked, ref})
                hold.(arg)
              end,
              match
            )

            apply_plan(plan)
          end
        end
      )

    assert_received {:write_parked, ^ref}
    results
  end

  defp username_write?(%{source: "profiles", query: query}) do
    String.starts_with?(query, "UPDATE") and String.contains?(query, ~s("username" =))
  end

  defp username_write?(_metadata), do: false

  defp preflight_owner_read?(%{query: query}) do
    String.starts_with?(query, "SELECT") and
      String.contains?(query, ~s(LEFT OUTER JOIN "profiles"))
  end

  defp calendar_read?(%{source: "calendar_integrations", query: query}),
    do: String.starts_with?(query, "SELECT")

  defp calendar_read?(_metadata), do: false

  defp user_lock_read?(%{source: "users", query: query}) do
    String.starts_with?(query, "SELECT") and String.contains?(query, "FOR NO KEY UPDATE")
  end

  defp user_lock_read?(_metadata), do: false

  defp signup_params(email, password) do
    %{
      "email" => email,
      "password" => password,
      "password_confirmation" => password,
      "terms_accepted" => "true"
    }
  end

  defp account_outcome(%{resources: %{"account" => outcome}}), do: outcome
  defp profile_outcome(%{resources: %{"profile" => outcome}}), do: outcome

  defp assert_seeded_once(email, project) do
    unboxed(fn ->
      %UserSchema{id: user_id, is_admin: false} = Repo.get_by!(UserSchema, email: email)
      %ProfileSchema{id: profile_id} = Repo.get_by!(ProfileSchema, user_id: user_id)

      assert %ClaimSchema{project_id: ^project, user_id: ^user_id} =
               Repo.get_by!(ClaimSchema, email: email)

      assert [%MeetingTypeSchema{duration_minutes: 30}] =
               Repo.all(from(m in MeetingTypeSchema, where: m.user_id == ^user_id))

      assert [%AvailabilityScheduleSchema{}] =
               Repo.all(from(s in AvailabilityScheduleSchema, where: s.profile_id == ^profile_id))
    end)
  end
end
