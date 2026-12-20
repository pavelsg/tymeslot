defmodule Tymeslot.Provisioning.SmtpLifecycleTest do
  @moduledoc """
  Exercises project SMTP reconciliation against the native relay, persisted
  sender revision, rate budget and owner change notifications.
  """
  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  import ExUnit.CaptureLog
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.Auth.{UserQueries, UserSchema}
  alias Tymeslot.EmailSending
  alias Tymeslot.EmailSending.{Destination, SendingIdentityQueries, SendingIdentitySchema}
  alias Tymeslot.Provisioning
  alias Tymeslot.Provisioning.Report
  alias Tymeslot.Security.{Password, RateLimiter}
  alias Tymeslot.Test.FakeSmtpRelay
  alias Tymeslot.Workers.EmailWorker

  @moduletag :emails
  @moduletag :integration
  @moduletag :tmp_dir
  @moduletag sync: [:app_env, :logger]

  @project "studio"
  @email "provision-smtp-owner@example.com"
  @smtp_host "smtp.example.com"
  @smtp_url "https://" <> @smtp_host
  @from "brand@example.com"
  @login "rpc-fixture-SMTP-login-324675"
  @password "rpc-fixture-SMTP-password-452697"
  @wrong_password "rpc-fixture-SMTP-rejected-password-853971"

  defmodule RelayDestination do
    @moduledoc false
    @behaviour Destination

    @impl Destination
    def resolve(host, port) do
      {observer, fixture_port} = Application.fetch_env!(:tymeslot, :provisioning_smtp_relay)
      send(observer, {:smtp_destination, host, port})
      {:ok, %{address: {127, 0, 0, 1}, port: fixture_port}}
    end
  end

  defmodule PrivateDns do
    @moduledoc false

    @doc false
    @spec resolve_public(String.t(), keyword()) :: {:ok, [:inet.ip_address()]}
    def resolve_public(url, []) do
      send(Application.fetch_env!(:tymeslot, :provisioning_smtp_observer), {:resolved, url})
      {:ok, [{127, 0, 0, 1}]}
    end
  end

  defmodule EditBeforeActivation do
    @moduledoc false

    import Ecto.Changeset, only: [change: 2]

    @doc false
    @spec check_access(pos_integer(), :custom_sender) :: :ok
    def check_access(owner_id, :custom_sender) do
      # Activation requests access after the tested row exists. A subsequent
      # native edit could already have committed a different tested revision.
      case SendingIdentityQueries.get_for_user(owner_id) do
        %SendingIdentitySchema{revision: 1, tested_revision: 1} = row ->
          assert {:ok, _settings} =
                   row
                   |> change(from_name: "Dashboard brand", tested_revision: 2)
                   |> SendingIdentityQueries.update()

        _row ->
          :ok
      end

      :ok
    end
  end

  defmodule RestrictedOwner do
    @moduledoc false

    @doc false
    @spec check_access(pos_integer(), :custom_sender) :: {:error, :insufficient_plan}
    def check_access(owner_id, :custom_sender) do
      observer = Application.fetch_env!(:tymeslot, :provisioning_smtp_observer)
      send(observer, {:smtp_access, owner_id})
      {:error, :insufficient_plan}
    end
  end

  setup_all do
    %{certificates: FakeSmtpRelay.certificates(String.to_charlist(@smtp_host))}
  end

  setup %{tmp_dir: dir, certificates: certificates} do
    File.chmod!(dir, 0o700)

    with_config(:tymeslot,
      custom_sender_enabled: true,
      custom_sender_cacertfile: certificates.cacertfile
    )

    %{path: Path.join(dir, "provision.json")}
  end

  test "check defers a new STARTTLS sender and apply provisions identity, brand and activation",
       %{path: path, certificates: certificates} do
    use_relay(certificates, :starttls)
    hash = Password.hash_password("Fixture password for a new SMTP owner")

    stage(
      path,
      %{
        @email => %{
          "account" => %{"password_hash" => hash},
          "smtp" => Map.put(attrs(), "enabled", true)
        }
      },
      %{"theme" => %{"name" => "paper", "settings" => %{"color_scheme" => "paper_ocean"}}}
    )

    assert %Report{ok: true, changed: true} = preview = no_writes(fn -> reconcile(path, true) end)
    assert resource(preview, "account").status == :would_create
    assert resource(preview, "branding").status == :would_create
    assert resource(preview, "smtp") == %{status: :would_create, verification: :deferred}
    assert {:error, :not_found} = UserQueries.get_user_by_email(@email)
    assert_no_smtp_activity()

    {report, log} = capture_apply(path)
    assert %Report{ok: true, changed: true, changes_may_have_occurred: false} = report
    assert resource(report, "account").status == :created
    assert resource(report, "branding").status == :created
    assert resource(report, "smtp").status == :created
    assert_delivery(587)

    assert {:ok, %UserSchema{custom_sender_acknowledged_at: nil} = owner} =
             UserQueries.get_user_by_email(@email)

    assert %SendingIdentitySchema{
             enabled: true,
             port: 587,
             security: :starttls,
             revision: 2,
             tested_revision: 2,
             tested_at: %DateTime{}
           } = saved(owner)

    # Native save and immediate activation coalesce into the held add notice.
    assert notice_changes(owner) == ["added"]
    assert_redacted(report, log, owner, [hash])

    for mode <- [true, false] do
      assert %Report{ok: true, changed: false} =
               repeated = no_writes(fn -> reconcile(path, mode) end)

      assert resource(repeated, "smtp") == %{status: :unchanged}
      assert_no_smtp_activity()
    end

    assert notice_changes(owner) == ["added"]
    assert RateLimiter.remaining(:custom_sender_test, owner.id) == 4
  end

  test "implicit TLS starts disabled and equal or omitted credentials are unchanged",
       %{path: path, certificates: certificates} do
    owner = claim_owner(path)
    use_relay(certificates, :implicit_tls)
    candidate = Map.put(attrs(), "security", "implicit_tls")
    stage_smtp(path, candidate)

    assert %Report{ok: true, changed: true} = preview = no_writes(fn -> reconcile(path, true) end)
    assert resource(preview, "smtp") == %{status: :would_create, verification: :deferred}
    refute saved(owner)
    assert_no_smtp_activity()
    assert RateLimiter.remaining(:custom_sender_test, owner.id) == 5

    assert %Report{ok: true, changed: true} = applied = reconcile(path, false)
    assert resource(applied, "smtp").status == :created
    assert_delivery(465)

    assert %SendingIdentitySchema{
             enabled: false,
             security: :implicit_tls,
             port: 465,
             revision: 1,
             tested_revision: 1
           } = initial = saved(owner)

    assert SendingIdentitySchema.decrypt_credential(initial, :username) == {:ok, @login}
    assert SendingIdentitySchema.decrypt_credential(initial, :password) == {:ok, @password}

    for declaration <- [candidate, Map.drop(candidate, ["username", "password"])] do
      stage_smtp(path, declaration)

      assert %Report{ok: true, changed: false} =
               reapplied = no_writes(fn -> reconcile(path, false) end)

      assert resource(reapplied, "smtp") == %{status: :unchanged}
      assert saved(owner) == initial
      assert_no_smtp_activity()
    end

    stage_smtp(path, %{"enabled" => true})

    assert resource(no_writes(fn -> reconcile(path, true) end), "smtp") == %{
             status: :would_update
           }

    assert resource(reconcile(path, false), "smtp").status == :updated
    assert %{enabled: true, revision: 2, tested_revision: 2} = activated = saved(owner)
    assert activated.tested_at == initial.tested_at
    assert activated.username_encrypted == initial.username_encrypted
    assert activated.password_encrypted == initial.password_encrypted
    assert notice_changes(owner) == ["added"]
    assert_no_smtp_activity()
    assert RateLimiter.remaining(:custom_sender_test, owner.id) == 4
  end

  test "disable-only retains credentials and works when the deployment flag is off",
       %{path: path, certificates: certificates} do
    owner = claim_owner(path)
    use_relay(certificates, :starttls)
    stage_smtp(path, Map.put(attrs(), "enabled", true))

    assert resource(reconcile(path, false), "smtp").status == :created
    assert_delivery(587)
    active = saved(owner)

    with_config(:tymeslot, custom_sender_enabled: false)
    other = insert(:user)

    stage(path, %{
      @email => %{"smtp" => %{"enabled" => false}},
      other.email => %{"smtp" => %{"enabled" => false}}
    })

    preview = no_writes(fn -> reconcile(path, true) end)
    assert resource(preview, "smtp") == %{status: :would_update}
    assert resource(preview, "smtp", other.email) == %{status: :unchanged}

    assert %Report{ok: true, changed: true} = applied = reconcile(path, false)
    assert resource(applied, "smtp").status == :updated
    assert resource(applied, "smtp", other.email).status == :unchanged
    assert %{enabled: false, revision: 3, tested_revision: 3} = disabled = saved(owner)
    assert disabled.username_encrypted == active.username_encrypted
    assert disabled.password_encrypted == active.password_encrypted
    assert disabled.tested_at == active.tested_at
    refute saved(other)
    assert notice_changes(owner) == ["added", "disabled"]
    assert notice_changes(other) == []
    assert_no_smtp_activity()

    assert %Report{ok: true, changed: false} = no_writes(fn -> reconcile(path, false) end)
    assert saved(owner) == disabled
    assert_no_smtp_activity()

    stage_smtp(path, %{"enabled" => true})

    assert {:error, %Report{ok: false, changed: false} = refused} =
             Provisioning.reconcile_smtp_file(path, check: false)

    assert_smtp_preflight_error(refused, :smtp_feature_disabled)
    assert_no_smtp_activity()
    assert RateLimiter.remaining(:custom_sender_test, owner.id) == 4
  end

  test "definitive authentication refusal preserves a working sender and redacts rotation credentials",
       %{path: path, certificates: certificates} do
    owner = claim_owner(path)
    use_relay(certificates, :starttls)
    stage_smtp(path, Map.put(attrs(), "enabled", true))

    assert resource(reconcile(path, false), "smtp").status == :created
    assert_delivery(587)
    active = saved(owner)
    stage_smtp(path, %{"password" => @wrong_password})

    preview = no_writes(fn -> reconcile(path, true) end)
    assert resource(preview, "smtp") == %{status: :would_update, verification: :deferred}
    assert_no_smtp_activity()

    {report, log} = capture_apply(path)
    assert %Report{ok: false, changed: false, changes_may_have_occurred: false} = report
    assert_smtp_error(report, :smtp_test_failed)
    assert_received {:smtp_destination, @smtp_host, 587}
    assert_received {:smtp_relay, {:auth, _mechanism}}
    refute_received {:smtp_relay, {:mail_from, _line}}
    refute_received {:smtp_relay, {:message, _body}}
    refute_received {:smtp_destination, _host, _port}
    assert saved(owner) == active
    assert notice_changes(owner) == ["added"]
    assert_redacted(report, log, owner, [@wrong_password])
    assert RateLimiter.remaining(:custom_sender_test, owner.id) == 3
  end

  for after_data <- [:silent, :close] do
    test "lost post-DATA acknowledgement (#{after_data}) reports uncertainty and sends only once",
         %{path: path, certificates: certificates} do
      owner = claim_owner(path)
      use_relay(certificates, :starttls, after_data: unquote(after_data))
      with_config(:tymeslot, email_send_deadline_ms: 2_000)
      stage_smtp(path, attrs())

      {report, log} = capture_apply(path)
      assert %Report{ok: false, changed: false, changes_may_have_occurred: true} = report
      assert_smtp_error(report, :outcome_unknown)
      assert_delivery(587)
      refute saved(owner)
      assert notice_changes(owner) == []
      assert_redacted(report, log, owner)
      assert RateLimiter.remaining(:custom_sender_test, owner.id) == 4
    end
  end

  test "checks the native destination policy only on apply and refuses a private resolved endpoint",
       %{path: path} do
    owner = claim_owner(path)

    with_config(:tymeslot,
      custom_sender_destination_module: Destination,
      dns_resolver_module: PrivateDns,
      provisioning_smtp_observer: self()
    )

    stage_smtp(path, attrs())

    assert resource(reconcile(path, true), "smtp") == %{
             status: :would_create,
             verification: :deferred
           }

    refute_received {:resolved, _url}

    assert %Report{ok: false, changed: false, changes_may_have_occurred: false} =
             refused = reconcile(path, false)

    assert_smtp_error(refused, :smtp_test_failed)
    assert_received {:resolved, @smtp_url}
    refute saved(owner)
    assert notice_changes(owner) == []
  end

  test "an unverified owner's SMTP request is refused without spending budget or changing verification",
       %{path: path, certificates: certificates} do
    owner = insert(:unverified_user, email: @email)
    use_relay(certificates, :starttls)
    stage_smtp(path, attrs())

    for mode <- [true, false] do
      assert {:error, %Report{ok: false, changed: false} = report} =
               no_writes(fn -> Provisioning.reconcile_smtp_file(path, check: mode) end)

      assert_smtp_preflight_error(report, :smtp_test_failed)
      assert_no_smtp_activity()
    end

    assert Repo.reload!(owner) == owner
    refute saved(owner)
    assert notice_changes(owner) == []
    assert RateLimiter.remaining(:custom_sender_test, owner.id) == 5
  end

  test "check defers owner access and apply enforces it before SMTP or budget",
       %{path: path, certificates: certificates} do
    owner = claim_owner(path)
    owner_id = owner.id
    use_relay(certificates, :starttls)

    with_config(:tymeslot,
      feature_access_checker: RestrictedOwner,
      provisioning_smtp_observer: self()
    )

    stage_smtp(path, attrs())

    preview = no_writes(fn -> reconcile(path, true) end)
    assert resource(preview, "smtp") == %{status: :would_create, verification: :deferred}
    refute_received {:smtp_access, _owner_id}
    assert_no_smtp_activity()

    assert %Report{ok: false, changed: false} = refused = reconcile(path, false)
    assert_smtp_error(refused, :smtp_feature_disabled)
    assert_received {:smtp_access, ^owner_id}
    refute saved(owner)
    assert notice_changes(owner) == []
    assert_no_smtp_activity()
    assert RateLimiter.remaining(:custom_sender_test, owner_id) == 5
  end

  test "a dashboard lifecycle edit during a delayed acceptance wins the sender revision",
       %{path: path, certificates: certificates} do
    owner = claim_owner(path)
    use_relay(certificates, :starttls)
    stage_smtp(path, Map.put(attrs(), "enabled", true))
    assert resource(reconcile(path, false), "smtp").status == :created
    assert_delivery(587)
    active = saved(owner)
    acknowledgment = make_ref()
    use_relay(certificates, :starttls, after_data: {:await, acknowledgment})
    stage_smtp(path, %{"from_name" => "New brand"})

    task = Task.async(fn -> Provisioning.reconcile_smtp_file(path, check: false) end)
    assert_receive {:smtp_relay, {:awaiting_ack, relay, ^acknowledgment}}, 5_000

    assert {:ok, %{enabled: false}} =
             EmailSending.disable_settings(owner, {active.id, active.revision})

    disabled = saved(owner)
    send(relay, {:ack, acknowledgment})

    assert {:ok, %Report{ok: false, changed: false, changes_may_have_occurred: false} = report} =
             Task.await(task)

    assert_smtp_error(report, :concurrent_change)
    assert_delivery(587)
    assert saved(owner) == disabled
    assert notice_changes(owner) == ["added", "disabled"]
  end

  test "a conflict after the tested save reports the committed change and reruns activation only",
       %{path: path, certificates: certificates} do
    owner = claim_owner(path)
    use_relay(certificates, :starttls)
    with_config(:tymeslot, feature_access_checker: EditBeforeActivation)
    stage_smtp(path, Map.put(attrs(), "enabled", true))

    assert %Report{ok: false, changed: true, changes_may_have_occurred: false} =
             report = reconcile(path, false)

    assert_smtp_error(report, :concurrent_change)
    assert_delivery(587)

    assert %{
             enabled: false,
             revision: 2,
             tested_revision: 2,
             from_name: "Dashboard brand"
           } = concurrently_edited = saved(owner)

    assert notice_changes(owner) == ["added"]

    stage_smtp(path, %{"enabled" => true})
    assert %Report{ok: true, changed: true} = retried = reconcile(path, false)
    assert resource(retried, "smtp").status == :updated

    assert %{enabled: true, revision: 3, tested_revision: 3, from_name: "Dashboard brand"} =
             activated = saved(owner)

    assert activated.tested_at == concurrently_edited.tested_at
    assert notice_changes(owner) == ["added"]
    assert_no_smtp_activity()
    assert RateLimiter.remaining(:custom_sender_test, owner.id) == 4
  end

  defp use_relay(certificates, security, options \\ []) do
    relay =
      FakeSmtpRelay.start([
        {security, certificates},
        {:auth_users, %{@login => @password}},
        {:rcpt_reply, "550 5.1.1 Unexpected test recipient"},
        {:rcpt_replies, %{@email => "250 OK"}}
        | options
      ])

    with_config(:tymeslot,
      custom_sender_destination_module: RelayDestination,
      provisioning_smtp_relay: {self(), relay.port}
    )
  end

  defp attrs do
    %{
      "host" => @smtp_host,
      "security" => "starttls",
      "username" => @login,
      "password" => @password,
      "from_address" => @from,
      "from_name" => "Project brand"
    }
  end

  defp claim_owner(path) do
    owner = insert(:user, email: @email)
    stage(path, %{@email => %{}})

    assert {:ok, %Report{ok: true, changed: true}} =
             Provisioning.reconcile_identity_file(path, check: false)

    owner
  end

  defp stage_smtp(path, smtp), do: stage(path, %{@email => %{"smtp" => smtp}})

  defp stage(path, accounts, brand \\ nil) do
    manifest = %{schema_version: 1, project_id: @project, accounts: accounts}
    manifest = if brand, do: Map.put(manifest, :branding, brand), else: manifest
    File.write!(path, Jason.encode!(manifest))
    File.chmod!(path, 0o600)
  end

  defp reconcile(path, check?) do
    assert {:ok, report} = Provisioning.reconcile_smtp_file(path, check: check?)
    report
  end

  defp capture_apply(path) do
    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)
    with_log(fn -> reconcile(path, false) end)
  end

  defp saved(owner), do: SendingIdentityQueries.get_for_user(owner.id)

  defp resource(report, name, email \\ @email), do: report.accounts[email].resources[name]

  defp assert_smtp_error(report, code) do
    assert resource(report, "smtp") == %{status: :failed}
    assert report.errors == [%{account: @email, resource: "smtp", code: code}]
  end

  defp assert_smtp_preflight_error(report, code) do
    assert resource(report, "account") == %{status: :blocked}
    assert resource(report, "profile") == %{status: :blocked}
    assert resource(report, "smtp") == %{status: :failed}

    assert report.errors == [
             %{account: @email, resource: "account", code: :dependency_failed},
             %{account: @email, resource: "profile", code: :dependency_failed},
             %{account: @email, resource: "smtp", code: code}
           ]
  end

  defp assert_delivery(port) do
    assert_received {:smtp_destination, @smtp_host, ^port}
    assert_received {:smtp_relay, {:tls_up, _info}}
    assert_received {:smtp_relay, {:auth, _mechanism}}
    assert_received {:smtp_relay, {:mail_from, envelope}}
    assert envelope =~ @from
    assert_received {:smtp_relay, {:message, body}}
    assert body =~ @email
    assert body =~ @from
    flush_helo()
    assert_no_smtp_activity()
  end

  defp flush_helo do
    receive do
      {:smtp_relay, :ehlo} -> flush_helo()
    after
      0 -> :ok
    end
  end

  defp assert_no_smtp_activity do
    refute_received {:smtp_destination, _host, _port}
    refute_received {:smtp_relay, _event}
  end

  defp notices(owner) do
    all_enqueued(
      worker: EmailWorker,
      args: %{"action" => "send_custom_sender_changed", "user_id" => owner.id}
    )
  end

  defp notice_changes(owner) do
    owner
    |> notices()
    |> Enum.sort_by(& &1.id)
    |> Enum.map(& &1.args["change"])
  end

  defp assert_redacted(report, log, owner, extra \\ []) do
    jobs = owner |> notices() |> Enum.map(& &1.args) |> Jason.encode!()
    emitted = Report.encode(report) <> log <> jobs

    for secret <- [@login, @password, <<0, @login::binary, 0, @password::binary>> | extra] do
      refute emitted =~ secret
      refute emitted =~ Base.encode64(secret)
    end
  end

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
