defmodule Tymeslot.Provisioning.IntegrationsTest do
  @moduledoc "Exercises read-only SMTP and calendar preflight against native persisted settings."
  use Tymeslot.DataCase, async: false

  import ExUnit.CaptureLog
  import Mox
  import Tymeslot.ConfigTestHelpers
  import Tymeslot.EmailSendingTestHelpers, only: [saved_smtp_settings: 2]

  alias Tymeslot.EmailSending.SendingIdentityQueries
  alias Tymeslot.Integrations.Calendar.{CalendarIntegrationQueries, Creation}
  alias Tymeslot.Provisioning.Integrations

  @moduletag :integration
  @moduletag :infrastructure
  @moduletag sync: :app_env
  @smtp %{
    "host" => "smtp.example.com",
    "security" => "starttls",
    "username" => "SMTP-USER-CANARY",
    "password" => "SMTP-PASSWORD-CANARY",
    "from_address" => "bookings@example.com",
    "from_name" => "Bookings"
  }
  @calendar %{
    "provider" => "caldav",
    "base_url" => "https://dav.example.com/nextcloud/",
    "name" => "Work",
    "username" => "DAV-USER-CANARY",
    "password" => "DAV-PASSWORD-CANARY"
  }

  setup :verify_on_exit!

  setup do
    with_config(:tymeslot,
      custom_sender_enabled: true,
      dns_resolver_module: Tymeslot.DnsResolverMock
    )

    expect(Tymeslot.DnsResolverMock, :resolve_public, 0, fn _url, _opts ->
      flunk("preflight resolved DNS")
    end)

    expect(Tymeslot.HTTPClientMock, :request, 0, fn _method, _url, _body, _headers, _opts ->
      flunk("preflight probed HTTP")
    end)

    expect(Tymeslot.HTTPClientMock, :post, 0, fn _url, _body, _headers, _opts ->
      flunk("preflight posted HTTP")
    end)

    %{owner: insert(:user, verified_at: DateTime.utc_now(:second))}
  end

  test "a hypothetical SMTP identity must be complete and use a permitted public endpoint" do
    assert {:ok, _plan} = Integrations.smtp(nil, @smtp)
    assert {:ok, _plan} = Integrations.smtp(nil, Map.put(@smtp, "security", "implicit_tls"))

    for field <- Map.keys(@smtp) do
      assert {:error, :invalid_manifest} = Integrations.smtp(nil, Map.delete(@smtp, field))
    end

    assert {:error, :invalid_manifest} = Integrations.smtp(nil, %{@smtp | "host" => "127.0.0.1"})
  end

  test "partial SMTP edits retain only omitted fields without sending or saving", %{owner: owner} do
    saved = saved_smtp_settings(owner, @smtp)

    for edit <- [
          %{"enabled" => true},
          %{"password" => "rotated"},
          %{"username" => "replacement"}
        ] do
      assert {:ok, _plan} = Integrations.smtp(owner, edit)
    end

    assert {:error, :invalid_manifest} = Integrations.smtp(owner, %{"username" => ""})
    assert {:error, :invalid_manifest} = Integrations.smtp(owner, %{"password" => " "})
    assert SendingIdentityQueries.get_for_user(owner.id) == saved
  end

  test "a different SMTP host or port requires both credentials", %{owner: owner} do
    saved = saved_smtp_settings(owner, @smtp)
    secrets = Map.take(@smtp, ["username", "password"])

    for edit <- [%{"security" => "implicit_tls"}, %{"host" => "smtp2.example.com"}] do
      assert {:error, :invalid_manifest} = Integrations.smtp(owner, edit)

      assert {:error, :invalid_manifest} =
               Integrations.smtp(owner, Map.put(edit, "password", "new"))

      assert {:ok, _plan} = Integrations.smtp(owner, Map.merge(edit, secrets))
    end

    assert SendingIdentityQueries.get_for_user(owner.id) == saved
  end

  test "a corrupt saved secret blocks only candidates that retain it", %{owner: owner} do
    saved = saved_smtp_settings(owner, @smtp)
    saved = saved |> change(password_encrypted: :crypto.strong_rand_bytes(64)) |> Repo.update!()
    assert {:error, :invalid_manifest} = Integrations.smtp(owner, %{"enabled" => true})
    assert {:ok, _plan} = Integrations.smtp(owner, %{"password" => "replacement"})
    assert {:ok, _plan} = Integrations.smtp(owner, %{"enabled" => false})
    assert SendingIdentityQueries.get_for_user(owner.id) == saved
  end

  test "verification and deployment checks follow the disable-only exception" do
    unverified = insert(:user, verified_at: nil)
    assert {:error, :smtp_test_failed} = Integrations.smtp(unverified, @smtp)
    assert {:ok, _plan} = Integrations.smtp(unverified, %{"enabled" => false})
    with_config(:tymeslot, custom_sender_enabled: false)
    assert {:error, :smtp_feature_disabled} = Integrations.smtp(nil, @smtp)
    assert {:ok, _plan} = Integrations.smtp(nil, %{"enabled" => false})

    assert {:error, :smtp_feature_disabled} =
             Integrations.smtp(nil, Map.put(@smtp, "enabled", false))
  end

  test "paused UI integrations occupy the same native account ID only for their owner", %{
    owner: owner
  } do
    {:ok, native} =
      Creation.prepare_attrs(
        %{
          "name" => "UI",
          "provider" => "caldav",
          "url" => @calendar["base_url"],
          "username" => "café",
          "password" => "UI password",
          "calendar_paths" => ""
        },
        owner.id
      )

    insert(:calendar_integration,
      user: owner,
      is_active: false,
      provider_account_id: native.provider_account_id
    )

    existing = CalendarIntegrationQueries.list_all_for_user_encrypted(owner.id)

    declarations = %{"work" => %{@calendar | "username" => " cafe\u0301 "}}
    assert [{"calendars.work", :calendar_conflict}] = calendar_errors(owner, declarations)
    assert [] = calendar_errors(insert(:user), declarations)
    assert CalendarIntegrationQueries.list_all_for_user_encrypted(owner.id) == existing
  end

  test "every valid duplicate is reported and a malformed sibling cannot create a spurious conflict" do
    valid = Map.put(@calendar, "calendar_paths", ["/dav/personal/"])

    duplicate =
      Map.merge(@calendar, %{
        "name" => "Other",
        "calendar_paths" => ["https://dav.example.com/dav/team/"]
      })

    invalid = %{@calendar | "password" => ""}
    bad = {"calendars.bad", :invalid_manifest}

    assert Enum.sort(calendar_errors(nil, %{"a" => valid, "b" => duplicate, "bad" => invalid})) ==
             [{"calendars.a", :calendar_conflict}, {"calendars.b", :calendar_conflict}, bad]

    assert [^bad] = calendar_errors(nil, %{"a" => valid, "bad" => invalid})
  end

  test "the native account total includes paused rows and all declared creates", %{owner: owner} do
    with_config(:tymeslot, account_totals: [calendar_integrations: 2])
    insert(:calendar_integration, user: owner, is_active: false)
    assert [] = calendar_errors(owner, %{"a" => @calendar})

    other = Map.put(@calendar, "username", "another-user")

    assert [
             {"calendars.a", :dependency_failed},
             {"calendars.b", :dependency_failed}
           ] = Enum.sort(calendar_errors(owner, %{"a" => @calendar, "b" => other}))
  end

  test "CalDAV checks the provider flag, HTTPS and native private-address policy" do
    with_config(:tymeslot, allow_private_ips_for_calendar: false)
    assert [] = calendar_errors(nil, %{"work" => @calendar})

    for url <- [
          "dav.example.com",
          "http://dav.example.com",
          "https://127.0.0.1",
          "https://user:pass@dav.example.com",
          "https://dav.example.com:65536"
        ] do
      assert [{"calendars.work", :invalid_manifest}] =
               calendar_errors(nil, %{"work" => %{@calendar | "base_url" => url}})
    end

    with_config(:tymeslot, allow_private_ips_for_calendar: true)

    assert [] =
             calendar_errors(nil, %{
               "work" => %{@calendar | "base_url" => "https://internal-dav"}
             })

    with_config(:tymeslot, calendar_providers: %{caldav: %{enabled: false}})

    assert [{"calendars.work", :invalid_manifest}] =
             calendar_errors(nil, %{"work" => @calendar})
  end

  test "rejects incomplete declarations, malformed selections and an oversized persisted account key" do
    for key <- Map.keys(@calendar) do
      assert [{"calendars.work", :invalid_manifest}] =
               calendar_errors(nil, %{"work" => Map.delete(@calendar, key)})
    end

    for paths <- [
          [""],
          ["*"],
          ["relative"],
          ["https://other.example.com/dav"],
          ["//other.example.com/dav"]
        ] do
      assert [{"calendars.work", :invalid_manifest}] =
               calendar_errors(nil, %{
                 "work" => Map.put(@calendar, "calendar_paths", paths)
               })
    end

    assert [{"calendars.work", :invalid_manifest}] =
             calendar_errors(nil, %{"work" => Map.put(@calendar, "calendar_paths", [])})

    assert [{"calendars.work", :invalid_manifest}] =
             calendar_errors(nil, %{
               "work" => %{@calendar | "username" => String.duplicate("x", 250)}
             })
  end

  test "oversized calendar text is rejected before the native sanitizer can dispatch a security event" do
    # One extended grapheme, large enough to hit the sanitizer's byte (not character) limit.
    oversized = "x" <> String.duplicate("\u0301", 500_000)

    logs =
      capture_log(fn ->
        for {field, value} <- [
              {"name", oversized},
              {"username", oversized},
              {"base_url", "https://dav.example.com/" <> oversized},
              {"calendar_paths", ["/" <> oversized]}
            ] do
          assert [{"calendars.work", :invalid_manifest}] =
                   calendar_errors(nil, %{"work" => Map.put(@calendar, field, value)})
        end
      end)

    refute logs =~ "Input truncated"
    refute logs =~ "input_truncated"
  end

  test "an invalid SMTP or calendar declaration reports only safe codes and logs no submitted fields" do
    logs =
      capture_log([level: :debug, metadata: :all], fn ->
        assert {:error, :invalid_manifest} =
                 Integrations.smtp(nil, %{@smtp | "host" => "bad host"})

        assert [{"calendars.work", :invalid_manifest}] =
                 calendar_errors(nil, %{
                   "work" => %{@calendar | "provider" => "RAW-PROVIDER-CANARY"}
                 })

        assert [{"calendars.work", :invalid_manifest}] =
                 calendar_errors(nil, %{
                   "work" => %{@calendar | "name" => "<RAW-NAME-CANARY>"}
                 })
      end)

    refute logs =~ "CANARY"
  end

  defp calendar_errors(user, declarations) do
    for {key, {:error, code}} <- Integrations.calendars(user, declarations),
        do: {"calendars." <> key, code}
  end
end
