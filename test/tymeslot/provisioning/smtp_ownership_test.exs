defmodule Tymeslot.Provisioning.SmtpOwnershipTest do
  @moduledoc "Checks that SMTP apply uses the owner binding and revision captured for the run."

  use Tymeslot.DataCase, async: true

  import Tymeslot.EmailSendingTestHelpers, only: [saved_smtp_settings: 3]

  alias Tymeslot.EmailSending.{ProvisioningCandidate, SendingIdentityQueries}
  alias Tymeslot.Provisioning.{ClaimQueries, SmtpLifecycle}

  @moduletag :integration
  @moduletag :infrastructure

  @project "studio"
  @disable %{"enabled" => false}
  @smtp %{
    "host" => "smtp.example.com",
    "from_address" => "bookings@example.com",
    "from_name" => "Bookings",
    "username" => "fixture-user",
    "password" => "fixture-password"
  }

  test "an absent SMTP identity cannot report a no-op after its project binding is lost" do
    owner = insert(:user)
    assert {:ok, _claim} = ClaimQueries.insert("other-project", owner.email, owner.id)
    assert {:ok, plan} = ProvisioningCandidate.prepare(owner.id, @disable)

    assert {:failed, :account_claim_conflict} =
             SmtpLifecycle.reconcile(@project, owner.email, owner.id, plan, :apply)

    assert SendingIdentityQueries.get_for_user(owner.id) == nil
  end

  test "a dashboard configuration created after a disable-only preview is not disabled" do
    owner = insert(:user)
    assert {:ok, _claim} = ClaimQueries.insert(@project, owner.email, owner.id)
    assert {:ok, plan} = ProvisioningCandidate.prepare(owner.id, @disable)
    saved = saved_smtp_settings(owner, @smtp, enabled: true)

    assert {:failed, :concurrent_change} =
             SmtpLifecycle.reconcile(@project, owner.email, owner.id, plan, :apply)

    assert SendingIdentityQueries.get_for_user(owner.id) == saved
  end
end
