defmodule Tymeslot.Integrations.Calendar.ProvisioningDiscoveryTest do
  @moduledoc "Exercises managed CalDAV verification through the native HTTP and discovery paths."

  use Tymeslot.HttpTransportCase, async: true

  alias Tymeslot.Integrations.Calendar.CalendarEntry
  alias Tymeslot.Integrations.Calendar.ProvisioningDiscovery
  alias Tymeslot.Integrations.Calendar.Shared.{DiscoveryCache, DiscoveryService}
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Test.CalDAVAccountStub
  alias Tymeslot.Test.LogCapture

  @moduletag :integrations
  @moduletag :calendar

  @base "https://calendar.example.com"
  @work "/dav/work/"
  @team "/dav/team/"
  @unavailable "/dav/private/"
  @credentials %{
    base_url: @base,
    username: "provisioning-login-canary",
    password: "provisioning-password-canary"
  }

  setup do
    %{owner: System.unique_integer([:positive])}
  end

  test "uses native discovery privileges and percent-decoded selection matching", %{owner: owner} do
    stub_calendars()

    existing = [%CalendarEntry{id: @team, path: @team, blocks_availability: false}]
    paths = [@base <> "/dav/%77ork/", @team]

    assert {:ok, %{calendar_paths: [@work, @team], calendar_list: [work, team]}} =
             ProvisioningDiscovery.verify(owner, @credentials, paths, existing)

    assert work.id == @work
    assert work.selected and work.blocks_availability and not work.read_only
    assert team.id == @team
    assert team.selected and team.read_only and not team.blocks_availability
  end

  test "fails the whole selection when even one requested collection is unavailable",
       %{owner: owner} do
    stub_calendars()

    assert {:error, :calendar_test_failed} =
             ProvisioningDiscovery.verify(owner, @credentials, [@work, @unavailable], [])
  end

  test "verification does not replace the owner's existing discovery cache", %{owner: owner} do
    stub_calendars()

    cache_key = DiscoveryService.build_cache_key(:caldav, @credentials, {:user, owner})
    cached = {:ok, [%CalendarEntry{id: "cached"}]}
    assert ^cached = DiscoveryCache.get_or_compute(cache_key, fn -> cached end)

    assert {:ok, %{calendar_paths: [@work, @team]}} =
             ProvisioningDiscovery.verify(owner, @credentials, :all, nil)

    assert ^cached =
             DiscoveryCache.get_or_compute(cache_key, fn -> flunk("cache was evicted") end)
  end

  test "rejects an empty selection and an HTTP endpoint before contacting the provider",
       %{owner: owner} do
    ReqTest.stub(:tymeslot_http, fn _conn ->
      flunk("locally invalid candidate reached the wire")
    end)

    assert {:error, :calendar_test_failed} =
             ProvisioningDiscovery.verify(owner, @credentials, [], nil)

    assert {:error, :calendar_test_failed} =
             ProvisioningDiscovery.verify(
               owner,
               %{@credentials | base_url: "http://calendar.example.com"},
               :all,
               nil
             )
  end

  test "an owner's exhausted connection budget refuses verification before HTTP",
       %{owner: owner} do
    for _check <- 1..20 do
      assert :ok = RateLimiter.check_connection_test_rate_limit(:caldav, {:user, owner})
    end

    ReqTest.stub(:tymeslot_http, fn _conn -> flunk("rate-limited candidate reached the wire") end)

    assert {:error, :dependency_failed} =
             ProvisioningDiscovery.verify(owner, @credentials, :all, nil)
  end

  test "does not log credentials echoed by an unexpected DAV status", %{owner: owner} do
    ReqTest.stub(:tymeslot_http, fn conn ->
      Conn.send_resp(conn, 415, @credentials.password)
    end)

    LogCapture.attach(scope: :test)

    assert {:error, :calendar_test_failed} =
             ProvisioningDiscovery.verify(owner, @credentials, :all, nil)

    assert_receive {:captured_log, %{level: :warning, msg: msg, meta: %{status: 415} = meta}}
    assert LogCapture.message_text(msg) == "CalDAV request returned an unhandled status"
    assert meta.url == @base
    refute Map.has_key?(meta, :body)
  end

  test "compares only paths within the declared HTTPS origin" do
    assert {:ok, @work} = ProvisioningDiscovery.collection_path(@base, @work)
    assert {:ok, "/My Calendar/"} = ProvisioningDiscovery.collection_path(@base, "/My Calendar/")

    assert {:ok, @work} =
             ProvisioningDiscovery.collection_path(
               @base,
               "https://CALENDAR.example.com:443" <> @work
             )

    for href <- [
          "//elsewhere.example.com" <> @work,
          "https://elsewhere.example.com" <> @work,
          "https://calendar.example.com:8443" <> @work,
          "https://login@calendar.example.com" <> @work,
          @work <> "?token=abc",
          @work <> "#fragment"
        ] do
      assert ProvisioningDiscovery.collection_path(@base, href) == {:error, :invalid_path},
             "accepted an invalid href #{href}"
    end
  end

  defp stub_calendars do
    auth = "Basic " <> Base.encode64("#{@credentials.username}:#{@credentials.password}")

    account = %{
      calendars: [@work, @team, @unavailable],
      writable: [@work],
      read_only: [@team],
      inaccessible: [@unavailable]
    }

    ReqTest.stub(:tymeslot_http, fn conn ->
      assert conn.method == "PROPFIND"
      assert Conn.get_req_header(conn, "authorization") == [auth]

      assert {:ok, %Req.Response{status: status, body: xml}} =
               CalDAVAccountStub.answer(account, :propfind, @base, "")

      conn
      |> Conn.put_resp_header("content-type", "application/xml")
      |> Conn.send_resp(status, xml)
    end)
  end
end
