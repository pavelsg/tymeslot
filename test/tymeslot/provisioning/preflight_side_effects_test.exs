defmodule Tymeslot.Provisioning.PreflightSideEffectsTest do
  @moduledoc """
  Exercises preflight and full check-mode reconciliation against PostgreSQL
  with tripwires for outbound traffic, uploads and jobs.
  """
  use Tymeslot.DataCase, async: false

  @moduletag :infrastructure
  @moduletag :integration
  @moduletag sync: :app_env

  import Mox
  import Tymeslot.ConfigTestHelpers

  alias Tymeslot.EmailSending.Destination
  alias Tymeslot.HTTPClientMock
  alias Tymeslot.Provisioning
  alias Tymeslot.Provisioning.{Manifest, Report}
  alias Tymeslot.Security.Password
  alias Tymeslot.Test.{LogCapture, MediaFixtures, UploadRoot}

  @owner "alice@example.com"
  @late_account "zoe@example.com"
  @smtp_secret "SMTP-preflight-monitor-password"
  @dav_secret "DAV-preflight-monitor-password"
  @image MediaFixtures.read!("gps.png")

  defmodule ObservedDestination do
    @moduledoc false
    @behaviour Destination

    @impl Destination
    def resolve(_host, _port) do
      send(Application.fetch_env!(:tymeslot, :preflight_test_owner), :smtp_resolution)
      {:error, :invalid_destination}
    end
  end

  setup do
    with_config(:tymeslot,
      custom_sender_enabled: true,
      custom_sender_destination_module: ObservedDestination,
      preflight_test_owner: self()
    )

    owner = self()

    # Report attempts even if a caller catches a transport error. No test
    # credentials can leave the node.
    stub(HTTPClientMock, :request, fn _method, _url, _body, _headers, _opts ->
      send(owner, :dav_request)
      {:error, :unexpected_preflight_probe}
    end)

    stub(HTTPClientMock, :post, fn _url, _body, _headers, _opts ->
      send(owner, :dav_request)
      {:error, :unexpected_preflight_probe}
    end)

    uploads = UploadRoot.isolate("project_preflight_uploads")
    File.mkdir_p!(uploads)
    File.write!(Path.join(uploads, "existing"), "working asset")

    %{uploads: uploads, hash: Password.hash_password("preflight-test-login")}
  end

  @tag :tmp_dir
  test "a full valid declaration can be checked in either mode without side effects", context do
    manifest = declaration(context.hash)
    path = stage(context.tmp_dir, manifest)

    for check <- [true, false] do
      assert {:ok, %Manifest{project_id: "aihelp", accounts: %{@owner => _account}}} =
               run_read_only(fn -> Provisioning.preflight_file(path, check: check) end, context)
    end
  end

  @tag :tmp_dir
  test "full check reconciliation defers providers without touching durable state", context do
    path = stage(context.tmp_dir, declaration(context.hash))

    assert {:ok, %Report{} = report} =
             run_read_only(
               fn -> Provisioning.reconcile_calendars_file(path, check: true) end,
               context
             )

    result = report |> Report.encode() |> Jason.decode!()
    assert result["ok"] and result["changed"]
    refute result["changes_may_have_occurred"]

    assert result["accounts"][@owner]["resources"] == %{
             "account" => %{"status" => "would_create"},
             "profile" => %{"status" => "would_create"},
             "branding" => %{"status" => "would_create"},
             "smtp" => %{"status" => "would_create", "verification" => "deferred"},
             "calendars.work" => %{"status" => "would_create", "verification" => "deferred"}
           }
  end

  @tag :tmp_dir
  test "a later invalid account blocks the earlier brand, SMTP and calendar in both modes",
       context do
    manifest =
      put_in(declaration(context.hash), ["accounts", @late_account], %{
        "profile" => %{"full_name" => "Zoe"}
      })

    path = stage(context.tmp_dir, manifest)

    for {check, mode} <- [{true, "check"}, {false, "apply"}] do
      assert {:error, %Report{} = report} =
               run_read_only(
                 fn -> Provisioning.preflight_file(path, check: check) end,
                 context
               )

      encoded = Report.encode(report)
      refute String.contains?(encoded, [context.hash, @dav_secret, @smtp_secret])

      result = Jason.decode!(encoded)
      assert result["mode"] == mode
      assert result["project_id"] == "aihelp"
      refute result["ok"] or result["changed"] or result["changes_may_have_occurred"]

      blocked = ~w(account profile branding smtp calendars.work)

      assert result["accounts"][@owner]["resources"] ==
               Map.new(blocked, &{&1, %{"status" => "blocked"}})

      assert result["accounts"][@late_account]["resources"]["account"] == %{"status" => "failed"}

      assert %{
               "account" => @late_account,
               "resource" => "account",
               "code" => "initial_hash_required"
             } in result["errors"]

      for resource <- blocked do
        assert %{"account" => @owner, "resource" => resource, "code" => "dependency_failed"} in result[
                 "errors"
               ]
      end
    end
  end

  defp run_read_only(reconcile, context) do
    before_files = snapshot(context.tmp_dir)
    before_uploads = snapshot(context.uploads)
    before_jobs = Repo.aggregate(Oban.Job, :count)
    ref = make_ref()
    owner = self()

    :ok =
      :telemetry.attach(
        ref,
        [:tymeslot, :repo, :query],
        &__MODULE__.observe_query/4,
        {owner, ref}
      )

    result =
      try do
        LogCapture.with_capture([logger_level: :debug], reconcile)
      after
        :telemetry.detach(ref)
      end

    # The positive read proves this observer was attached to the actual
    # preflight. Counting rows alone would miss a rolled-back UPDATE.
    assert_received {^ref, :read}
    refute_received {^ref, :mutation}
    refute_received :smtp_resolution
    refute_received :dav_request
    assert Repo.aggregate(Oban.Job, :count) == before_jobs
    assert snapshot(context.tmp_dir) == before_files
    assert snapshot(context.uploads) == before_uploads

    for event <- LogCapture.drain() do
      refute String.contains?(LogCapture.dump(event), [context.hash, @smtp_secret, @dav_secret])
    end

    result
  end

  @doc false
  @spec observe_query(term(), map(), map(), {pid(), reference()}) :: :ok
  def observe_query(_event, _measurements, metadata, {owner, ref}) do
    if self() == owner do
      read? = String.starts_with?(metadata.query, "SELECT")
      send(owner, {ref, if(read?, do: :read, else: :mutation)})
    end

    :ok
  end

  defp snapshot(root) do
    root
    |> Path.join("**/*")
    |> Path.wildcard(match_dot: true)
    |> Map.new(fn path ->
      value = if File.dir?(path), do: :directory, else: :crypto.hash(:sha256, File.read!(path))
      {Path.relative_to(path, root), value}
    end)
  end

  defp stage(tmp_dir, manifest) do
    root = Path.expand(tmp_dir)
    File.chmod!(root, 0o700)
    File.write!(Path.join(root, "logo.png"), @image)
    path = Path.join(root, "manifest.json")
    File.write!(path, Jason.encode!(manifest))
    File.chmod!(path, 0o600)
    path
  end

  defp declaration(hash) do
    %{
      "schema_version" => 1,
      "project_id" => "aihelp",
      "branding" => %{
        "theme" => %{"name" => "paper", "settings" => %{"color_scheme" => "paper_ocean"}},
        "logo" => %{
          "file" => "logo.png",
          "sha256" => Base.encode16(:crypto.hash(:sha256, @image), case: :lower)
        }
      },
      "accounts" => %{
        @owner => %{
          "account" => %{"name" => "Alice", "locale" => "en", "password_hash" => hash},
          "profile" => %{
            "username" => "preflight-alice",
            "timezone" => "Europe/Riga",
            "content_locale" => "en",
            "allowed_embed_domains" => ["example.com"]
          },
          "smtp" => %{
            "enabled" => true,
            "host" => "smtp.example.com",
            "security" => "starttls",
            "username" => "smtp-owner",
            "password" => @smtp_secret,
            "from_name" => "Appointments",
            "from_address" => "booking@example.com"
          },
          "calendars" => %{
            "work" => %{
              "provider" => "caldav",
              "name" => "Work",
              "base_url" => "https://dav.example.com",
              "username" => "dav-owner",
              "password" => @dav_secret,
              "calendar_paths" => ["/calendars/work/"],
              "enabled" => true
            }
          }
        }
      }
    }
  end
end
