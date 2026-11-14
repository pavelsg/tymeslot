defmodule Tymeslot.Provisioning.Preflight do
  @moduledoc """
  Checks a decoded project against current state before it is eligible to
  apply. Neither mode writes. Failure on any account refuses the invocation.
  """

  alias Tymeslot.Provisioning.{
    Branding,
    Identity,
    Integrations,
    Manifest,
    PreflightQueries,
    Report,
    StagedFiles
  }

  @doc "Validates declared files and accounts, collecting safe resource failures."
  @spec validate(Manifest.t(), Path.t(), :check | :apply) ::
          {:ok, Manifest.t()} | {:error, Report.t()}
  def validate(%Manifest{} = manifest, path, mode) do
    logos = check_logos(manifest, path)
    owners = PreflightQueries.users_by_email(Map.keys(manifest.accounts))
    usernames = username_counts(manifest.accounts)

    {accounts, errors} =
      Enum.map_reduce(manifest.accounts, [], fn {email, declaration}, errors ->
        user = owners[email]
        profile = user && user.profile
        brand = Branding.effective(manifest.branding, declaration["branding"], profile)
        results = checks(declaration, user, profile, brand, logos, usernames)
        booking = user && not is_nil(profile && profile.booking_page_published_at)
        account = %{resources: Map.keys(results), page_published: booking}
        failed = for {name, {:error, code}} <- results, do: {email, name, code}
        {{email, account}, failed ++ errors}
      end)

    verdict(manifest, mode, accounts, errors, logos)
  end

  defp verdict(manifest, mode, accounts, errors, logos) do
    cond do
      errors != [] ->
        {:error, Report.preflight_error(manifest.project_id, mode, Map.new(accounts), errors)}

      Enum.any?(Map.values(logos), &(&1 == {:error, :invalid_logo})) ->
        # An invalid project asset is still a malformed declaration when
        # every listed account happens to override it.
        {:error, Report.manifest_error(manifest.project_id, mode, :invalid_logo)}

      not Branding.valid_project_theme?(manifest.branding) ->
        {:error, Report.manifest_error(manifest.project_id, mode, :unsupported_theme_option)}

      true ->
        {:ok, manifest}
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

  defp checks(declaration, user, profile, brand, logos, usernames) do
    resources = %{
      "account" => Identity.account(user, Map.get(declaration, "account", %{})),
      "profile" => Identity.profile(profile, Map.get(declaration, "profile", %{}), usernames)
    }

    resources =
      if brand do
        verdict =
          with :ok <- Map.get(logos, brand.logo, :ok), do: Branding.validate(brand, profile)

        Map.put(resources, "branding", verdict)
      else
        resources
      end

    resources =
      case Map.fetch(declaration, "smtp") do
        {:ok, attrs} -> Map.put(resources, "smtp", Integrations.smtp(user, attrs))
        :error -> resources
      end

    calendars = Map.get(declaration, "calendars", %{})
    resources = Enum.reduce(Map.keys(calendars), resources, &Map.put(&2, "calendars." <> &1, :ok))

    Enum.reduce(Integrations.calendars(user, calendars), resources, fn {name, code}, acc ->
      Map.put(acc, name, {:error, code})
    end)
  end
end
