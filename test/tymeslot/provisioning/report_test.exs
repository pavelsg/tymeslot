defmodule Tymeslot.Provisioning.ReportTest do
  use ExUnit.Case, async: true

  alias Tymeslot.Provisioning.Report

  @moduletag :infrastructure

  @email "jürgen@example.com"
  @canary "sensitive payload: do not print"

  test "the converged apply is one UTF-8 object with the v1 fields and a terminating newline" do
    resources = Map.new(~w(account profile branding smtp calendars.work), &{&1, :unchanged})
    encoded = Report.encode(build(:apply, resources))
    assert String.valid?(encoded)
    assert [json, ""] = String.split(encoded, "\n")

    assert Jason.decode!(json) == %{
             "schema_version" => 1,
             "project_id" => "aihelp",
             "mode" => "apply",
             "ok" => true,
             "changed" => false,
             "changes_may_have_occurred" => false,
             "accounts" => %{
               @email => %{
                 "resources" => %{
                   "account" => %{"status" => "unchanged"},
                   "profile" => %{"status" => "unchanged"},
                   "branding" => %{"status" => "unchanged"},
                   "smtp" => %{"status" => "unchanged"},
                   "calendars.work" => %{"status" => "unchanged"}
                 },
                 "booking" => %{"page_published" => true}
               }
             },
             "errors" => []
           }
  end

  test "a preview distinguishes new resources, updates and deferred verification" do
    result =
      build(
        :check,
        %{
          "account" => :would_create,
          "branding" => :would_update,
          "smtp" => {:deferred, :would_create}
        },
        nil
      )
      |> Report.encode()
      |> Jason.decode!()

    assert result["mode"] == "check"
    assert result["ok"] and result["changed"]
    refute result["changes_may_have_occurred"]
    assert result["errors"] == []

    assert result["accounts"][@email] == %{
             "resources" => %{
               "account" => %{"status" => "would_create"},
               "branding" => %{"status" => "would_update"},
               "smtp" => %{"status" => "would_create", "verification" => "deferred"}
             },
             "booking" => %{"page_published" => nil}
           }
  end

  test "every failed and blocked resource has a stable error even when an independent change commits" do
    second = "z@example.com"

    report =
      Report.build("aihelp", :apply, %{
        @email => %{
          page_published: true,
          resources: %{"smtp" => :updated, "calendars.work" => {:failed, :calendar_test_failed}}
        },
        second => %{
          page_published: false,
          resources: %{"account" => {:failed, :account_claim_conflict}, "profile" => :blocked}
        }
      })

    assert Jason.decode!(Report.encode(report)) == %{
             "schema_version" => 1,
             "project_id" => "aihelp",
             "mode" => "apply",
             "ok" => false,
             "changed" => true,
             "changes_may_have_occurred" => false,
             "accounts" => %{
               @email => %{
                 "resources" => %{
                   "smtp" => %{"status" => "updated"},
                   "calendars.work" => %{"status" => "failed"}
                 },
                 "booking" => %{"page_published" => true}
               },
               second => %{
                 "resources" => %{
                   "account" => %{"status" => "failed"},
                   "profile" => %{"status" => "blocked"}
                 },
                 "booking" => %{"page_published" => false}
               }
             },
             "errors" => [
               %{
                 "account" => @email,
                 "resource" => "calendars.work",
                 "code" => "calendar_test_failed"
               },
               %{
                 "account" => second,
                 "resource" => "account",
                 "code" => "account_claim_conflict"
               },
               %{"account" => second, "resource" => "profile", "code" => "dependency_failed"}
             ]
           }
  end

  test "an ambiguous send and known changes are independent facts" do
    for {outcome, changed, uncertain} <- [
          {{:failed, :outcome_unknown}, false, true},
          {{:failed_after_commit, :concurrent_change}, true, false},
          {{:failed_after_commit, :outcome_unknown}, true, true},
          {{:failed, :smtp_test_failed}, false, false}
        ] do
      report = build(:apply, %{"smtp" => outcome})
      refute report.ok
      assert report.changed == changed
      assert report.changes_may_have_occurred == uncertain
      assert report.accounts[@email].resources["smtp"] == %{status: :failed}
    end
  end

  test "manifest errors keep only a safe project ID and an allowlisted code" do
    for project_id <- [nil, @canary, "aihelp"] do
      report = Report.manifest_error(project_id, :check, :invalid_manifest)
      result = Jason.decode!(Report.encode(report))
      assert result["accounts"] == %{}

      assert result["errors"] == [
               %{"account" => nil, "resource" => "manifest", "code" => "invalid_manifest"}
             ]

      assert result["project_id"] == if(project_id == "aihelp", do: "aihelp")
      refute result["ok"] or result["changes_may_have_occurred"] or result["changed"]
      refute Report.encode(report) =~ @canary
    end
  end

  test "preflight failure blocks work across accounts and preserves multiple refusals for a resource" do
    accounts = %{
      @email => %{page_published: nil, resources: ~w(account profile smtp)},
      "other@example.com" => %{page_published: false, resources: ["account"]}
    }

    failures = [
      {@email, "account", :initial_hash_required},
      {@email, "account", :invalid_manifest}
    ]

    for mode <- [:check, :apply] do
      report = Report.preflight_error("aihelp", mode, accounts, failures)
      refute report.ok or report.changed or report.changes_may_have_occurred
      assert report.accounts[@email].resources["account"] == %{status: :failed}
      assert report.accounts["other@example.com"].resources["account"] == %{status: :blocked}

      assert report.errors == [
               %{account: @email, resource: "account", code: :initial_hash_required},
               %{account: @email, resource: "account", code: :invalid_manifest},
               %{account: @email, resource: "profile", code: :dependency_failed},
               %{account: @email, resource: "smtp", code: :dependency_failed},
               %{account: "other@example.com", resource: "account", code: :dependency_failed}
             ]
    end
  end

  test "refuses inconsistent modes, statuses and missing resource declarations" do
    for {mode, outcome} <- [
          {:apply, :would_create},
          {:apply, {:deferred, :updated}},
          {:check, :created},
          {:check, {:failed_after_commit, :concurrent_change}},
          {:check, {:failed, :outcome_unknown}},
          {:check, {:failed, []}}
        ] do
      assert_raise ArgumentError, "invalid provisioning report", fn ->
        build(mode, %{"account" => outcome})
      end
    end

    accounts = %{@email => %{page_published: true, resources: ["account"]}}

    for failures <- [
          [],
          [{@email, "smtp", :smtp_test_failed}],
          [{"else@example.com", "account", :invalid_manifest}]
        ] do
      assert_raise ArgumentError, "invalid provisioning report", fn ->
        Report.preflight_error("aihelp", :check, accounts, failures)
      end
    end
  end

  test "the encoder allowlists output fields at every level even on an altered struct" do
    public = build(:apply, %{"smtp" => {:failed, :smtp_test_failed}})
    account = public.accounts[@email]

    altered =
      public
      |> Map.put(:manifest, @canary)
      |> Map.put(:accounts, %{
        @email =>
          account
          |> Map.put(:credentials, @canary)
          |> Map.put(:booking, Map.put(account.booking, :private, @canary))
          |> Map.put(:resources, %{"smtp" => %{status: :failed, raw_reply: @canary}})
      })
      |> Map.update!(:errors, fn [error] -> [Map.put(error, :reason, @canary)] end)

    # Both the real and forged struct can reach the encoder at runtime.
    for payload <- [public, altered] do
      assert Report.encode(payload) == Report.encode(public)
    end

    for malformed <- [
          Map.delete(altered, :project_id),
          %{public | project_id: @canary},
          %{public | ok: @canary},
          %{public | mode: @canary},
          %{public | accounts: %{@canary => account}},
          %{
            public
            | accounts: %{@email => %{account | resources: %{"smtp" => %{status: @canary}}}}
          },
          %{public | errors: [%{account: @email, resource: "smtp", code: @canary}]}
        ] do
      assert_raise ArgumentError, "invalid provisioning report", fn ->
        Report.encode(malformed)
      end
    end
  end

  test "provider data and malformed identifiers neither escape in a report nor in a builder error" do
    account = %{page_published: true, resources: %{"account" => :created}, password_hash: @canary}

    refute "aihelp"
           |> Report.build(:apply, %{@email => account})
           |> Report.encode()
           |> String.contains?(@canary)

    for invalid_mode <- [false, @canary] do
      assert_raise ArgumentError, "invalid provisioning report", fn ->
        Report.manifest_error(nil, invalid_mode, :invalid_manifest)
      end
    end

    for attempt <- [
          fn -> Report.manifest_error(nil, :check, @canary) end,
          fn -> Report.build(@canary, :apply, %{@email => account}) end,
          fn -> Report.build("aihelp", :apply, %{@canary => account}) end,
          fn -> build(:apply, %{@canary => :updated}) end,
          fn -> build(:apply, %{("calendars." <> @canary) => :updated}) end,
          fn -> build(:apply, %{"account" => :updated}, @canary) end,
          fn -> build(:apply, %{"smtp" => {:failed, {:raw_provider_error, @canary}}}) end,
          fn -> Report.encode(%{password: @canary}) end
        ] do
      assert_raise ArgumentError, "invalid provisioning report", attempt
    end
  end

  defp build(mode, resources, published \\ true) do
    Report.build("aihelp", mode, %{@email => %{page_published: published, resources: resources}})
  end
end
