defmodule Tymeslot.Provisioning.AccountLifecycleTest do
  use Tymeslot.DataCase, async: true

  import Tymeslot.AuthTestHelpers, only: [isolated_request_opts: 0]
  import Tymeslot.Test.AdminBootstrapHelpers, only: [reopen_admin_bootstrap: 1]

  alias Tymeslot.AppSettings.AppSettingsQueries
  alias Tymeslot.Auth.AccountDeletion.Purge
  alias Tymeslot.Auth.{Authentication, Registration, UserQueries, UserSchema, UserSessionSchema}
  alias Tymeslot.Availability.AvailabilityScheduleSchema
  alias Tymeslot.MeetingTypes
  alias Tymeslot.Profiles
  alias Tymeslot.Provisioning
  alias Tymeslot.Provisioning.{ClaimQueries, Report}
  alias Tymeslot.RateLimiterTestHelpers
  alias Tymeslot.Security.{Password, RateLimiter}

  @moduletag :infrastructure
  @moduletag :integration
  @moduletag :tmp_dir

  @project "studio"
  @email "owner@example.com"

  setup %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    %{path: Path.join(dir, "provision.json")}
  end

  test "predicts a clean first install, provisions a verified ordinary user, and repeats without writes",
       %{path: path} = context do
    reopen_admin_bootstrap(context)
    password = "Operator supplied password 123!"
    hash = Password.hash_password(password)

    stage(path, @project, %{
      " OWNER@EXAMPLE.COM " => %{
        "account" => %{"password_hash" => hash, "name" => "Studio", "locale" => "en"},
        "profile" => %{"username" => "studio-example", "allowed_embed_domains" => ["example.com"]}
      }
    })

    assert Repo.aggregate(UserSchema, :count) == 0
    refute AppSettingsQueries.admin_bootstrapped?()
    before_jobs = Repo.aggregate(Oban.Job, :count)

    assert %Report{ok: true, changed: true} = check = no_writes(fn -> reconcile(path, true) end)
    assert resource(check, @email, "account") == :would_create
    assert resource(check, @email, "profile") == :would_create
    assert publication(check, @email) == nil

    assert %Report{ok: true, changed: true} = applied = reconcile(path, false)
    assert resource(applied, @email, "account") == :created
    assert resource(applied, @email, "profile") == :created
    assert publication(applied, @email)
    assert Repo.aggregate(Oban.Job, :count) == before_jobs
    refute AppSettingsQueries.admin_bootstrapped?()

    assert {:ok, %UserSchema{password_hash: ^hash, is_admin: false, provider: "email"} = user} =
             UserQueries.get_user_by_email(@email)

    assert user.verified_at
    assert {:ok, authenticated, _token} = Authentication.authenticate_user(@email, password)
    assert authenticated.id == user.id
    assert [%{project_id: @project, user_id: id}] = ClaimQueries.lookup([@email], [])
    assert id == user.id
    profile = Profiles.get_profile(user.id)
    assert profile.allowed_embed_domains == ["example.com"]

    assert [%{is_default: true}] =
             Repo.all(from s in AvailabilityScheduleSchema, where: s.profile_id == ^profile.id)

    assert [%{name: "Intro call", duration_minutes: 30}] =
             MeetingTypes.get_all_meeting_types(user.id)

    refute Report.encode(applied) =~ hash

    for check? <- [true, false] do
      assert %Report{ok: true, changed: false} =
               repeated = no_writes(fn -> reconcile(path, check?) end)

      assert resource(repeated, @email, "account") == :unchanged
      assert resource(repeated, @email, "profile") == :unchanged
      assert publication(repeated, @email)
    end
  end

  describe "fresh-install administrator bootstrap" do
    setup :reopen_admin_bootstrap

    test "creating the operator first leaves that account as the only admin after tenant apply and erasure",
         %{path: path} do
      assert {:ok, %UserSchema{is_admin: true} = admin, _message} =
               sign_up("operator@example.com")

      assert AppSettingsQueries.admin_bootstrapped?()
      tenant = provision_tenant(path)
      refute tenant.is_admin
      assert {:ok, _deleted} = Purge.delete_account(tenant)

      assert [%UserSchema{id: id, is_admin: true}] = Repo.all(UserSchema)
      assert id == admin.id
      assert AppSettingsQueries.admin_bootstrapped?()
    end

    test "the first signup after all tenants are erased can bootstrap an install that is still open",
         %{path: path} do
      tenant = provision_tenant(path)
      refute tenant.is_admin
      assert {:ok, _deleted} = Purge.delete_account(tenant)
      assert Repo.aggregate(UserSchema, :count) == 0
      refute AppSettingsQueries.admin_bootstrapped?()

      assert_refused(path, @email)

      assert {:ok, %UserSchema{is_admin: true}, _message} = sign_up("operator@example.com")
      assert AppSettingsQueries.admin_bootstrapped?()
    end

    test "signup while a tenant exists closes the bootstrap and erasing all accounts keeps it closed",
         %{path: path} do
      tenant = provision_tenant(path)
      refute AppSettingsQueries.admin_bootstrapped?()

      assert {:ok, %UserSchema{is_admin: false} = operator, _message} =
               sign_up("operator@example.com")

      refute Repo.reload!(tenant).is_admin
      assert AppSettingsQueries.admin_bootstrapped?()

      assert {:ok, _deleted} = Purge.delete_account(tenant)
      assert {:ok, _deleted} = Purge.delete_account(operator)
      assert Repo.aggregate(UserSchema, :count) == 0
      assert AppSettingsQueries.admin_bootstrapped?()

      assert {:ok, %UserSchema{is_admin: false}, _message} = sign_up("later@example.com")
      refute Repo.exists?(from u in UserSchema, where: u.is_admin)
    end
  end

  test "adopts existing users while retaining their passwords, identity, verification, roles and sessions",
       %{path: path} do
    rows = [
      insert(:user, email: "Owner@Example.com", is_admin: true, locale: "en"),
      insert(:unverified_user, verification_token: "verification-fixture"),
      insert(:user, provider: "google", google_user_id: "oauth-fixture", password_hash: nil)
    ]

    declarations =
      Map.new(rows, fn user ->
        {user.email, %{"account" => %{"password_hash" => "ignored", "name" => "Provisioned"}}}
      end)

    sessions = Enum.map(rows, &insert(:user_session, user: &1))
    outsider = insert(:user)
    stage(path, @project, declarations)

    assert %Report{ok: true, changed: true} = preview = no_writes(fn -> reconcile(path, true) end)
    assert %Report{ok: true, changed: true} = actual = reconcile(path, false)

    for original <- rows do
      email = String.downcase(original.email)
      assert resource(preview, email, "account") == :would_update
      assert resource(actual, email, "account") == :updated
      refute publication(actual, email)

      updated = Repo.get!(UserSchema, original.id)
      assert updated.name == "Provisioned"

      preserved =
        ~w(email locale password_hash provider google_user_id verified_at is_admin verification_token)a

      assert Map.take(updated, preserved) == Map.take(original, preserved)
    end

    for session <- sessions,
        do: assert(Repo.get!(UserSessionSchema, session.id).token_hash == session.token_hash)

    assert Repo.reload!(outsider) == outsider
    refute Profiles.get_profile(outsider.id)

    stage(path, @project, %{@email => %{}})
    assert %Report{ok: true, changed: false} = no_writes(fn -> reconcile(path, false) end)
    assert Repo.get!(UserSchema, hd(rows).id).name == "Provisioned"
    assert length(ClaimQueries.lookup([], Enum.map(rows, & &1.id))) == 3
  end

  test "retains both sides of a claim through email changes and leaves a tombstone on native erasure",
       %{path: path} do
    user = insert(:user, email: @email)
    stage(path, @project, %{@email => %{}})
    assert %Report{ok: true} = reconcile(path, false)

    stage(path, "another-project", %{@email => %{}})
    assert_refused(path, @email)

    renamed = "renamed@example.com"
    user = user |> change(email: renamed) |> Repo.update!()
    stage(path, @project, %{renamed => %{}})
    assert_refused(path, renamed)

    stage(path, @project, %{@email => %{}})
    assert_refused(path, @email)

    assert {:ok, _deleted} = Purge.delete_account(user)

    assert [%{project_id: @project, email: @email, user_id: nil}] =
             ClaimQueries.lookup([@email], [])

    insert(:user, email: @email)
    assert_refused(path, @email)
  end

  test "checking a rename preserves the last attempt and an unchanged username needs no quota",
       %{path: path} do
    user = insert(:user, email: @email)
    insert(:profile, user: user, username: "previous-host")
    key = "user:#{user.id}"
    remaining = RateLimiter.remaining(:username_change, key)

    for _attempt <- 1..(remaining - 1),
        do: assert(:ok == RateLimiter.check(:username_change, key))

    stage(path, @project, %{@email => %{"profile" => %{"username" => "next-host"}}})

    for _check <- 1..2 do
      assert %Report{ok: true, changed: true} =
               report = no_writes(fn -> reconcile(path, true) end)

      assert resource(report, @email, "profile") == :would_update
      assert RateLimiter.remaining(:username_change, key) == 1
    end

    assert %Report{ok: true, changed: true} = applied = reconcile(path, false)
    assert resource(applied, @email, "profile") == :updated
    assert RateLimiter.remaining(:username_change, key) == 0

    stage(path, @project, %{@email => %{"profile" => %{"username" => " next-host "}}})

    for check? <- [true, false] do
      assert %Report{ok: true, changed: false} =
               report = no_writes(fn -> reconcile(path, check?) end)

      assert resource(report, @email, "profile") == :unchanged
    end
  end

  test "a spent username quota blocks all accounts in check and apply", %{path: path} do
    user = insert(:user, email: @email)
    profile = insert(:profile, user: user, username: "previous-host")
    other = "another@example.com"
    RateLimiterTestHelpers.exhaust_limit!(:username_change, "user:#{user.id}")

    stage(path, @project, %{
      @email => %{"profile" => %{"username" => "next-host"}},
      other => %{
        "account" => %{"password_hash" => build(:user).password_hash},
        "profile" => %{"username" => "another-host"}
      }
    })

    for check? <- [true, false] do
      assert {:error,
              %Report{ok: false, changed: false, changes_may_have_occurred: false} = report} =
               no_writes(fn -> Provisioning.reconcile_identity_file(path, check: check?) end)

      assert resource(report, @email, "profile") == :failed
      assert resource(report, other, "account") == :blocked

      assert %{account: @email, resource: "profile", code: :username_rate_limited} in report.errors
    end

    assert Repo.reload!(profile).username == "previous-host"
    assert ClaimQueries.lookup([@email, other], []) == []
    refute Repo.get_by(UserSchema, email: other)
  end

  test "checks the existing owner's quota when a profile still needs bootstrap", %{path: path} do
    user = insert(:user, email: @email)
    RateLimiterTestHelpers.exhaust_limit!(:username_change, "user:#{user.id}")
    stage(path, @project, %{@email => %{"profile" => %{"username" => "next-host"}}})

    assert {:error, %Report{} = report} =
             no_writes(fn -> Provisioning.reconcile_identity_file(path, check: true) end)

    assert %{account: @email, resource: "profile", code: :username_rate_limited} in report.errors
    refute Profiles.get_profile(user.id)
  end

  defp provision_tenant(path) do
    stage(path, @project, %{
      @email => %{"account" => %{"password_hash" => build(:user).password_hash}}
    })

    assert %Report{ok: true, changed: true} = reconcile(path, false)
    Repo.get_by!(UserSchema, email: @email)
  end

  defp sign_up(email) do
    Registration.register_user(
      %{"email" => email, "password" => "ValidPassword123!", "terms_accepted" => "true"},
      isolated_request_opts()
    )
  end

  defp assert_refused(path, email) do
    for check? <- [true, false] do
      assert {:error, %Report{ok: false, changed: false} = report} =
               no_writes(fn -> Provisioning.reconcile_identity_file(path, check: check?) end)

      assert %{account: email, resource: "account", code: :account_claim_conflict} in report.errors
    end
  end

  defp stage(path, project, accounts) do
    File.write!(
      path,
      Jason.encode!(%{schema_version: 1, project_id: project, accounts: accounts})
    )

    File.chmod!(path, 0o600)
  end

  defp reconcile(path, check?) do
    assert {:ok, report} = Provisioning.reconcile_identity_file(path, check: check?)
    report
  end

  defp publication(report, email), do: report.accounts[email].booking.page_published
  defp resource(report, email, resource), do: report.accounts[email].resources[resource].status

  defp no_writes(fun) do
    ref = make_ref()

    :ok =
      :telemetry.attach(
        ref,
        [:tymeslot, :repo, :query],
        &__MODULE__.observe_query/4,
        {self(), ref}
      )

    try do
      result = fun.()
      assert_received {^ref, :read}
      refute_received {^ref, :write}
      result
    after
      :telemetry.detach(ref)
    end
  end

  @doc false
  @spec observe_query(term(), map(), map(), {pid(), reference()}) :: :ok
  def observe_query(_event, _time, %{query: query}, {pid, ref}) do
    if self() == pid do
      case String.split(query, " ", parts: 2) do
        ["SELECT", _rest] -> send(pid, {ref, :read})
        [verb, _rest] when verb in ["INSERT", "UPDATE", "DELETE"] -> send(pid, {ref, :write})
        _other -> :ok
      end
    end

    :ok
  end
end
