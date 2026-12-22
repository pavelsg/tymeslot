defmodule Tymeslot.Provisioning.Preflight do
  @moduledoc """
  Checks a decoded project against current state before it is eligible to
  apply. Neither mode writes. Failure on any account refuses the invocation.
  """

  require Logger

  alias Tymeslot.EmailSending.ProvisioningCandidate

  alias Tymeslot.Provisioning.{
    Availability,
    Branding,
    CalendarPlan,
    EmailBranding,
    Identity,
    Integrations,
    Manifest,
    PreflightQueries,
    Report,
    StagedFiles
  }

  @type snapshot :: %{
          required(:availability) => Availability.plan() | nil,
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
  Checks project settings independently of account overrides and captures
  the account state and resource plans used by lifecycle reconciliation.
  """
  @spec prepare(Manifest.t(), Path.t(), Report.mode()) ::
          {:ok, %{accounts: %{String.t() => snapshot()}, email_brand: EmailBranding.plan() | nil}}
          | {:error, Report.t()}
  def prepare(%Manifest{} = manifest, path, mode) do
    {email_branding, booking_branding} = split_branding(manifest.branding)
    manifest = %{manifest | branding: booking_branding}

    with :ok <- validate_project_theme(booking_branding),
         {:ok, email_brand} <- EmailBranding.prepare(manifest.project_id, email_branding, path) do
      prepare_accounts(manifest, path, mode, email_brand)
    else
      {:error, code} -> {:error, Report.manifest_error(manifest.project_id, mode, code)}
    end
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.warning("Could not read project provisioning state", error_type: error.__struct__)
      {:error, Report.manifest_error(manifest.project_id, mode, :dependency_failed)}
  end

  defp split_branding(%{"email" => email} = branding) do
    booking = Map.delete(branding, "email")
    {email, if(map_size(booking) > 0, do: booking)}
  end

  defp split_branding(branding), do: {nil, branding}

  defp validate_project_theme(branding) do
    if Branding.valid_project_theme?(branding), do: :ok, else: {:error, :unsupported_theme_option}
  end

  defp prepare_accounts(manifest, path, mode, email_brand) do
    logos = check_logos(manifest, path)

    requested_usernames =
      Map.new(manifest.accounts, fn {email, attrs} ->
        {email, get_in(attrs, ["profile", "username"])}
      end)

    identity = PreflightQueries.identity_by_email(requested_usernames)
    usernames = username_counts(Map.values(requested_usernames))
    {accounts, errors} = inspect_accounts(manifest, identity, logos, usernames)

    accounts = Map.new(accounts)

    accounts =
      if email_brand != nil and errors != [] do
        email = accounts |> Map.keys() |> Enum.min()
        update_in(accounts[email].resources, &["email_branding" | &1])
      else
        accounts
      end

    with {:ok, accounts} <- verdict(manifest, mode, accounts, errors, logos) do
      {:ok, %{accounts: accounts, email_brand: email_brand}}
    end
  end

  defp inspect_accounts(manifest, identity, logos, usernames) do
    Enum.map_reduce(manifest.accounts, [], fn {email, declaration}, errors ->
      binding = Map.fetch!(identity, email)
      account = inspect_account(manifest, email, declaration, binding, logos, usernames)
      failed = for {name, {:error, code}} <- account.results, do: {email, name, code}
      {{email, Map.delete(account, :results)}, failed ++ errors}
    end)
  end

  defp inspect_account(manifest, email, declaration, {user, claims, available?}, logos, usernames) do
    profile = user && user.profile
    brand = Branding.effective(manifest.branding, declaration["branding"], profile)
    brands = {brand, manifest.branding}
    ownership = Identity.ownership(manifest.project_id, email, user, claims)

    {availability_plan, brand_plan, smtp_plan, calendar_plans, results} =
      checks(declaration, user, brands, logos, {usernames, available?}, ownership)

    booking = user && not is_nil(profile && profile.booking_page_published_at)

    %{
      user: user,
      availability: availability_plan,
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
      Enum.any?(errors, &match?({_email, "branding", :invalid_project_settings}, &1)) ->
        {:error, Report.manifest_error(manifest.project_id, mode, :unsupported_theme_option)}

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

  defp username_counts(usernames) do
    usernames
    |> Enum.reject(&is_nil/1)
    |> Enum.frequencies_by(&String.downcase(String.trim(&1)))
  end

  defp checks(declaration, user, brands, logos, {usernames, available?}, ownership) do
    profile_attrs = Map.get(declaration, "profile", %{})

    resources = %{
      "account" => account_check(ownership, user, declaration),
      "profile" => Identity.profile(user, profile_attrs, usernames, available?)
    }

    profile = user && user.profile

    {availability_plan, resources} =
      check_availability(resources, profile, declaration["availability"], profile_attrs)

    {brand_plan, resources} = check_brand(resources, brands, profile, logos)
    {smtp_plan, resources} = check_smtp(resources, user, declaration["smtp"])

    {calendar_plans, results} =
      check_calendars(resources, user, Map.get(declaration, "calendars", %{}))

    {availability_plan, brand_plan, smtp_plan, calendar_plans, results}
  end

  defp check_availability(resources, _profile, nil, _profile_attrs), do: {nil, resources}

  defp check_availability(resources, profile, attrs, profile_attrs) do
    case Availability.prepare(profile, attrs, profile_attrs) do
      {:ok, plan} -> {plan, Map.put(resources, "availability", :ok)}
      {:error, code} -> {nil, Map.put(resources, "availability", {:error, code})}
    end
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

  defp check_brand(resources, {nil, _project}, _profile, _logos), do: {nil, resources}

  defp check_brand(resources, {brand, project}, profile, logos) do
    with :ok <- Map.get(logos, brand.logo, :ok),
         {:ok, plan} <- Branding.prepare(brand, profile, project) do
      {plan, Map.put(resources, "branding", :ok)}
    else
      {:error, code} -> {nil, Map.put(resources, "branding", {:error, code})}
    end
  end

  defp account_check(:ok, user, declaration),
    do: Identity.account(user, Map.get(declaration, "account", %{}))

  defp account_check(error, _user, _declaration), do: error
end
