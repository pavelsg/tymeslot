defmodule Tymeslot.Provisioning.Preflight do
  @moduledoc """
  Checks a decoded project against current state before it is eligible to
  apply. Neither mode writes. Failure on any account refuses the invocation.
  """

  require Logger

  alias Tymeslot.EmailSending.ProvisioningCandidate

  alias Tymeslot.Provisioning.{
    Branding,
    CalendarPlan,
    Identity,
    Integrations,
    Manifest,
    PreflightQueries,
    Report,
    StagedFiles
  }

  @type snapshot :: %{
          required(:brand) => map() | nil,
          required(:smtp) => ProvisioningCandidate.t() | nil,
          required(:calendars) => %{String.t() => CalendarPlan.t()},
          required(:user) => Tymeslot.Auth.UserSchema.t() | nil,
          required(:claims) => [Tymeslot.Provisioning.ClaimSchema.t()],
          required(:resources) => [String.t()],
          required(:page_published) => boolean() | nil
        }

  @doc "Validates declared files and accounts, collecting safe resource failures."
  @spec validate(Manifest.t(), Path.t(), :check | :apply) ::
          {:ok, Manifest.t()} | {:error, Report.t()}
  def validate(%Manifest{} = manifest, path, mode) do
    with {:ok, _accounts} <- prepare(manifest, path, mode), do: {:ok, manifest}
  end

  @doc """
  Validates independently declared project settings before resolving account
  overrides, then captures account state for lifecycle reconciliation.
  """
  @spec prepare(Manifest.t(), Path.t(), Report.mode()) ::
          {:ok, %{String.t() => snapshot()}} | {:error, Report.t()}
  def prepare(%Manifest{} = manifest, path, mode) do
    if Branding.valid_project_theme?(manifest.branding) do
      prepare_accounts(manifest, path, mode)
    else
      {:error, Report.manifest_error(manifest.project_id, mode, :unsupported_theme_option)}
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("Could not read project provisioning state", error_type: error.__struct__)
      {:error, Report.manifest_error(manifest.project_id, mode, :dependency_failed)}
  end

  defp prepare_accounts(manifest, path, mode) do
    logos = check_logos(manifest, path)
    ownership = PreflightQueries.ownership_by_email(Map.keys(manifest.accounts))
    usernames = username_counts(manifest.accounts)
    {accounts, errors} = inspect_accounts(manifest, ownership, logos, usernames)

    {accounts, errors} =
      case refresh_username_conflicts(errors, ownership) do
        ^ownership -> {accounts, errors}
        refreshed -> inspect_accounts(manifest, refreshed, logos, usernames)
      end

    verdict(manifest, mode, Map.new(accounts), errors, logos)
  end

  # Username availability uses a later statement. If it sees a username
  # committed after our ownership read, recheck with the current owner and
  # claim once. Real collisions still fail validation on the refreshed data.
  defp refresh_username_conflicts(errors, ownership) do
    emails = for {email, "profile", :username_conflict} <- errors, do: email

    case emails do
      [] -> ownership
      _emails -> Map.merge(ownership, PreflightQueries.ownership_by_email(emails))
    end
  end

  defp inspect_accounts(manifest, ownership, logos, usernames) do
    Enum.map_reduce(manifest.accounts, [], fn {email, declaration}, errors ->
      {user, claims} = Map.fetch!(ownership, email)
      account = inspect_account(manifest, email, declaration, user, claims, logos, usernames)
      failed = for {name, {:error, code}} <- account.results, do: {email, name, code}
      {{email, Map.delete(account, :results)}, failed ++ errors}
    end)
  end

  defp inspect_account(manifest, email, declaration, user, claims, logos, usernames) do
    profile = user && user.profile
    brand = Branding.effective(manifest.branding, declaration["branding"], profile)
    ownership = Identity.ownership(manifest.project_id, email, user, claims)

    {brand_plan, smtp_plan, calendar_plans, results} =
      checks(declaration, user, profile, brand, logos, usernames, ownership)

    booking = user && not is_nil(profile && profile.booking_page_published_at)

    %{
      user: user,
      brand: brand_plan,
      smtp: smtp_plan,
      calendars: calendar_plans,
      claims: claims,
      resources: Map.keys(results),
      page_published: booking,
      results: results
    }
  end

  defp verdict(manifest, mode, accounts, errors, logos) do
    cond do
      errors != [] ->
        {:error, Report.preflight_error(manifest.project_id, mode, accounts, errors)}

      Enum.any?(Map.values(logos), &(&1 == {:error, :invalid_logo})) ->
        # An invalid project asset is still a malformed declaration when
        # every listed account happens to override it.
        {:error, Report.manifest_error(manifest.project_id, mode, :invalid_logo)}

      true ->
        {:ok, accounts}
    end
  end

  # Verify shared assets once. Only verdicts survive this pass, so many
  # independent logos do not accumulate in memory. A future uploader must use
  # read_logo again and consume its verified byte snapshot.
  defp check_logos(manifest, path) do
    brands = [
      manifest.branding | Enum.map(manifest.accounts, fn {_email, attrs} -> attrs["branding"] end)
    ]

    declared = for brand <- brands, logo = brand && brand["logo"], uniq: true, do: logo

    Map.new(declared, fn logo ->
      result =
        case StagedFiles.read_logo(path, logo) do
          {:ok, _snapshot} -> :ok
          {:error, :invalid_logo} = error -> error
        end

      {logo, result}
    end)
  end

  defp username_counts(accounts) do
    names =
      for {_email, attrs} <- accounts, name = get_in(attrs, ["profile", "username"]), do: name

    Enum.frequencies_by(names, &String.downcase(String.trim(&1)))
  end

  defp checks(declaration, user, profile, brand, logos, usernames, ownership) do
    resources = %{
      "account" => account_check(ownership, user, declaration),
      "profile" => Identity.profile(user, Map.get(declaration, "profile", %{}), usernames)
    }

    {brand_plan, resources} = check_brand(resources, brand, profile, logos)
    {smtp_plan, resources} = check_smtp(resources, user, declaration["smtp"])

    {calendar_plans, results} =
      check_calendars(resources, user, Map.get(declaration, "calendars", %{}))

    {brand_plan, smtp_plan, calendar_plans, results}
  end

  defp check_calendars(resources, user, calendars) do
    Enum.reduce(Integrations.calendars(user, calendars), {%{}, resources}, fn
      {key, {:ok, plan}}, {plans, results} ->
        {Map.put(plans, key, plan), Map.put(results, "calendars." <> key, :ok)}

      {key, {:error, code}}, {plans, results} ->
        {plans, Map.put(results, "calendars." <> key, {:error, code})}
    end)
  end

  defp check_smtp(resources, _user, nil), do: {nil, resources}

  defp check_smtp(resources, user, attrs) do
    case Integrations.smtp(user, attrs) do
      {:ok, plan} -> {plan, Map.put(resources, "smtp", :ok)}
      {:error, code} -> {nil, Map.put(resources, "smtp", {:error, code})}
    end
  end

  defp check_brand(resources, nil, _profile, _logos), do: {nil, resources}

  defp check_brand(resources, brand, profile, logos) do
    with :ok <- Map.get(logos, brand.logo, :ok),
         {:ok, plan} <- Branding.prepare(brand, profile) do
      {plan, Map.put(resources, "branding", :ok)}
    else
      {:error, code} -> {nil, Map.put(resources, "branding", {:error, code})}
    end
  end

  defp account_check(:ok, user, declaration),
    do: Identity.account(user, Map.get(declaration, "account", %{}))

  defp account_check(error, _user, _declaration), do: error
end
