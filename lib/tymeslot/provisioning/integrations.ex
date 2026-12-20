defmodule Tymeslot.Provisioning.Integrations do
  @moduledoc """
  Local validation of SMTP candidates and unattended CalDAV declarations.
  Connection tests, discovery and test budgets belong to the apply path.
  """

  alias Ecto.Changeset
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.EmailSending
  alias Tymeslot.EmailSending.{SendingIdentityQueries, SendingIdentitySchema, Settings}

  alias Tymeslot.Integrations.Calendar.{
    CalendarIntegrationQueries,
    Creation,
    CredentialFields,
    ProviderConfig
  }

  alias Tymeslot.Integrations.Calendar.CalDAV.Provider
  alias Tymeslot.Integrations.Shared.IntegrationNameValidator
  alias Tymeslot.Security.InputProcessor

  # The native plain-text sanitizer emits a security event above this byte
  # ceiling. Refuse operator input before reaching that webhook-enabled path.
  @max_native_input_bytes 1_000_000

  @doc """
  Checks the supplied SMTP fields, retained credentials and deployment setting.
  Apply must also check owner access, since a configured feature checker can
  have side effects and a new owner has no ID during preflight.
  """
  @spec smtp(UserSchema.t() | nil, map()) :: :ok | {:error, atom()}
  def smtp(_user, %{"enabled" => false} = attrs) when map_size(attrs) == 1, do: :ok

  def smtp(user, attrs) do
    cond do
      not EmailSending.deployment_enabled?() -> {:error, :smtp_feature_disabled}
      user && is_nil(user.verified_at) -> {:error, :smtp_test_failed}
      true -> smtp_candidate(user, attrs)
    end
  end

  defp smtp_candidate(user, attrs) do
    saved = user && SendingIdentityQueries.get_for_user(user.id)
    settings = saved || %SendingIdentitySchema{}
    params = Settings.with_security_port(attrs)
    candidate = SendingIdentitySchema.changeset(settings, params)

    if candidate.valid? and supplied_credentials_valid?(attrs) and
         readable?(candidate, :username) and readable?(candidate, :password),
       do: :ok,
       else: {:error, :invalid_manifest}
  end

  # Blank edits retain credentials in the dashboard form. In an operator
  # declaration only omission requests retention of a stored secret.
  defp supplied_credentials_valid?(attrs) do
    Enum.all?(Map.take(attrs, ["username", "password"]), fn {_key, value} ->
      is_binary(value) and String.trim(value) != ""
    end)
  end

  defp readable?(changeset, field) do
    case Changeset.get_change(changeset, field) do
      nil ->
        match?(
          {:ok, value} when is_binary(value) and value != "",
          SendingIdentitySchema.decrypt_credential(changeset.data, field)
        )

      _supplied ->
        true
    end
  end

  @doc """
  Validates calendar declarations against the native provider constraints and
  the owner's occupied provider accounts, including paused UI integrations.
  All existing integrations are unmanaged until the managed-key migration.
  """
  @spec calendars(UserSchema.t() | nil, map()) :: [{String.t(), atom()}]
  def calendars(_user, calendars) when map_size(calendars) == 0, do: []

  def calendars(user, calendars) do
    candidates =
      Enum.map(calendars, fn {key, attrs} -> {"calendars." <> key, calendar_id(attrs)} end)

    declared = Enum.frequencies(for {_key, {:ok, id}} <- candidates, do: id)
    occupied = occupied_ids(user)

    for {name, candidate} <- candidates,
        code = calendar_error(candidate, declared, occupied),
        code != nil,
        do: {name, code}
  end

  defp occupied_ids(nil), do: MapSet.new()

  defp occupied_ids(user) do
    for %{provider: "caldav", provider_account_id: id} <-
          CalendarIntegrationQueries.list_all_for_user_encrypted(user.id),
        into: MapSet.new(),
        do: id
  end

  defp calendar_error(:invalid, _declared, _occupied), do: :invalid_manifest

  defp calendar_error({:ok, id}, declared, occupied) do
    if declared[id] > 1 or MapSet.member?(occupied, id), do: :calendar_conflict
  end

  defp calendar_id(%{"provider" => "caldav", "base_url" => url} = attrs) do
    paths = Map.get(attrs, "calendar_paths", [])

    with true <- ProviderConfig.provider_enabled?(:caldav),
         {:ok, server} <- https_server(url),
         {:ok, _name} <-
           InputProcessor.validate_field(attrs["name"], IntegrationNameValidator,
             universal_opts: [log_events: false]
           ),
         true <- bounded_text?(attrs["username"]),
         {:ok, username} <- CredentialFields.username(attrs["username"], %{}),
         {:ok, password} <- CredentialFields.password(attrs["password"], %{}),
         :ok <-
           Provider.validate_config(%{base_url: server, username: username, password: password}),
         true <- valid_paths?(paths, URI.parse(server)),
         id = Creation.caldav_account_id(server, username),
         true <- length(String.to_charlist(id)) <= 255 do
      {:ok, id}
    else
      _invalid -> :invalid
    end
  end

  defp calendar_id(_incomplete), do: :invalid

  defp https_server(url) when is_binary(url) and byte_size(url) <= @max_native_input_bytes do
    case URI.new(String.trim(url)) do
      {:ok, %URI{scheme: "https", port: port}} when port in 1..65_535 ->
        CredentialFields.server_url(url, %{})

      _invalid ->
        :invalid
    end
  end

  defp https_server(_url), do: :invalid

  # These are individual selections for discovery. Do not pass them to the
  # creation form, where a collection URL can replace the supplied server.
  defp valid_paths?(paths, server) when is_list(paths) do
    with true <- Enum.all?(paths, &is_binary/1),
         joined = Enum.join(paths, ","),
         true <- bounded_text?(joined),
         {:ok, _value} <- CredentialFields.calendar_paths(joined, %{}) do
      Enum.all?(paths, &collection_path?(&1, server))
    else
      _invalid -> false
    end
  end

  defp valid_paths?(_paths, _server), do: false

  defp collection_path?(path, server) when is_binary(path) do
    case URI.new(String.trim(path)) do
      {:ok, %URI{scheme: nil, host: nil, path: "/" <> _path}} ->
        true

      {:ok, %URI{scheme: "https", host: host, port: port, userinfo: nil}} when is_binary(host) ->
        String.downcase(host) == String.downcase(server.host) and port == server.port

      _invalid ->
        false
    end
  end

  defp collection_path?(_path, _server), do: false

  defp bounded_text?(text), do: is_binary(text) and byte_size(text) <= @max_native_input_bytes
end
