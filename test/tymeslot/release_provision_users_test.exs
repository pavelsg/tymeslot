defmodule Tymeslot.ReleaseProvisionUsersTest do
  @moduledoc "Tests the release entry point, report framing and recovery after a rejected write."

  use Tymeslot.DataCase, async: false

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog

  alias Tymeslot.Auth.UserQueries
  alias Tymeslot.Provisioning.ClaimQueries
  alias Tymeslot.Release
  alias Tymeslot.Security.Password

  @moduletag :integration
  @moduletag :auth
  @moduletag :tmp_dir
  @moduletag sync: [:file_system, :logger]

  @project "release-fixture"
  @owner "first@example.com"
  @other "second@example.com"
  @secret "provider-error-provisioning-canary"

  setup %{tmp_dir: dir} do
    File.chmod!(dir, 0o700)
    %{path: Path.join(dir, "manifest.json")}
  end

  test "prints one JSON object for check, apply and converged apply", %{path: path} do
    hash = Password.hash_password("Ordinary account test password")
    write_plan(path, %{@owner => %{"account" => %{"password_hash" => hash}}})

    check = invoke(path, true)
    assert check["schema_version"] == 1
    assert check["project_id"] == @project
    assert check["mode"] == "check"
    assert check["ok"] and check["changed"]
    assert check["accounts"][@owner]["booking"]["page_published"] == nil
    assert status(check, @owner, "account") == "would_create"
    assert {:error, :not_found} = UserQueries.get_user_by_email(@owner)

    applied = invoke(path, false)
    assert applied["mode"] == "apply"
    assert applied["ok"] and applied["changed"]
    refute applied["changes_may_have_occurred"]
    assert applied["errors"] == []
    assert status(applied, @owner, "account") == "created"
    assert {:ok, owner} = UserQueries.get_user_by_email(@owner)
    assert owner.password_hash == hash
    refute owner.is_admin

    repeated = invoke(path, false)
    assert repeated["ok"]
    refute repeated["changed"] or repeated["changes_may_have_occurred"]
    assert status(repeated, @owner, "account") == "unchanged"
  end

  test "malformed input is a handled refusal in both modes", %{path: path} do
    write_private(path, ~s({"password": "#{@secret}"))

    for {check, mode} <- [{true, "check"}, {false, "apply"}] do
      assert invoke(path, check) == %{
               "schema_version" => 1,
               "project_id" => nil,
               "mode" => mode,
               "ok" => false,
               "changed" => false,
               "changes_may_have_occurred" => false,
               "accounts" => %{},
               "errors" => [
                 %{"account" => nil, "resource" => "manifest", "code" => "invalid_manifest"}
               ]
             }
    end
  end

  test "an invalid mode fails before any output or change", %{path: path} do
    hash = Password.hash_password("No default to apply password")
    write_plan(path, %{@owner => %{"account" => %{"password_hash" => hash}}})

    for options <- [
          [],
          [check: "false"],
          [check: false, extra: true],
          [check: false, check: true]
        ] do
      assert capture_io(fn ->
               assert_raise ArgumentError,
                            "provision_users_file requires exactly one boolean check option",
                            fn ->
                              Release.provision_users_file(path, options)
                            end
             end) == ""
    end

    assert {:error, :not_found} = UserQueries.get_user_by_email(@owner)
  end

  test "a rejected account transaction blocks dependents and retains the other account's change",
       %{path: path} do
    owner = insert(:user, email: @owner)
    other = insert(:user, email: @other)
    install_refusal_trigger()

    write_plan(path, %{
      @owner => %{
        "account" => %{"name" => "Rejected name"},
        "branding" => %{"theme" => %{"name" => "paper"}}
      },
      @other => %{"account" => %{"name" => "Updated name"}}
    })

    {report, log} = with_log(fn -> invoke(path, false) end)
    refute report["ok"] or report["changes_may_have_occurred"]
    assert report["changed"]
    assert status(report, @owner, "account") == "failed"
    assert status(report, @owner, "profile") == "blocked"
    assert status(report, @owner, "branding") == "blocked"
    assert status(report, @other, "account") == "updated"
    assert [] == ClaimQueries.lookup([@owner], [owner.id])
    assert [%{project_id: @project}] = ClaimQueries.lookup([@other], [other.id])
    refute log =~ @secret
    assert log =~ "identity transaction rolled back"
  end

  defp install_refusal_trigger do
    Repo.query!("""
    CREATE FUNCTION pg_temp.provisioning_test_refusal() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF NEW.name = 'Rejected name' THEN
        RAISE EXCEPTION '#{@secret}';
      END IF;
      RETURN NEW;
    END;
    $$
    """)

    Repo.query!("""
    CREATE TRIGGER provisioning_test_refusal BEFORE UPDATE ON users
    FOR EACH ROW EXECUTE FUNCTION pg_temp.provisioning_test_refusal()
    """)
  end

  defp invoke(path, check) do
    output = capture_io(fn -> assert :ok = Release.provision_users_file(path, check: check) end)
    assert [json, ""] = String.split(output, "\n")
    refute json =~ @secret
    Jason.decode!(json)
  end

  defp status(report, account, resource),
    do: report["accounts"][account]["resources"][resource]["status"]

  defp write_plan(path, accounts) do
    write_private(
      path,
      Jason.encode!(%{schema_version: 1, project_id: @project, accounts: accounts})
    )
  end

  defp write_private(path, body) do
    File.write!(path, body)
    File.chmod!(path, 0o600)
  end
end
