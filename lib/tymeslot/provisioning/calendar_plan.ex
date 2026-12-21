defmodule Tymeslot.Provisioning.CalendarPlan do
  @moduledoc """
  Compares a management declaration to a CalDAV integration or event feed.
  Only settings that differ enter the write plan. Omitted credentials stay
  bound to the saved HTTPS origin. Credentials needed for a comparison or
  probe are opened in memory and excluded from inspection.
  """

  alias Plug.Crypto

  alias Tymeslot.Integrations.Calendar.{
    CalendarIntegrationSchema,
    Creation,
    CredentialFields,
    ProviderConfig,
    ProvisioningDiscovery,
    ProvisioningWrites,
    Reconnection
  }

  alias Tymeslot.Integrations.Calendar.CalDAV.Provider
  alias Tymeslot.Integrations.Calendar.ManagedAccount
  alias Tymeslot.Integrations.Calendar.Shared.PathUtils
  alias Tymeslot.Integrations.Shared.IntegrationNameValidator
  alias Tymeslot.Provisioning.SubscriptionPlan
  alias Tymeslot.Security.{Encryption, InputProcessor}
  alias Tymeslot.Utils.UriUtils

  # Prevent an oversized operator value from reaching the native sanitizer's
  # security-event path. Ordinary field lengths are enforced by its validators.
  @max_native_input_bytes 1_000_000
  @fields ~w(provider name base_url username password calendar_paths enabled)
  @enforce_keys [:stored, :account_id, :attrs, :verify]
  @derive {Inspect, only: []}
  defstruct @enforce_keys

  @type row :: CalendarIntegrationSchema.t() | nil
  @type selection :: :all | [String.t()]
  @type t :: %__MODULE__{
          stored: row(),
          account_id: ManagedAccount.target(),
          attrs: map(),
          verify: {ProvisioningDiscovery.connection(), selection()} | :subscription | nil
        }

  @doc """
  Validates supplied fields and builds a read-only candidate for the matching
  managed row. Operational refusals are reported by reconciliation so that
  other resources can proceed.
  """
  @spec prepare(row(), map()) ::
          {:ok, t()} | {:error, :invalid_manifest | :calendar_test_failed | :calendar_conflict}
  def prepare(nil, %{"provider" => "ics_url"} = attrs), do: prepare_subscription(nil, attrs)

  def prepare(%CalendarIntegrationSchema{provider: "ics_url"} = stored, attrs),
    do: prepare_subscription(stored, attrs)

  def prepare(stored, attrs) when is_non_struct_map(attrs) do
    with true <- ProviderConfig.provider_enabled?(:caldav),
         true <- Enum.all?(Map.keys(attrs), &(&1 in @fields)),
         true <- caldav?(stored, attrs),
         :ok <- validate_binding(stored),
         {:ok, plan} <- candidate(stored, attrs) do
      {:ok, plan}
    else
      {:error, code} = error when code in [:calendar_test_failed, :calendar_conflict] -> error
      _invalid -> {:error, :invalid_manifest}
    end
  end

  def prepare(_stored, _attrs), do: {:error, :invalid_manifest}

  defp prepare_subscription(stored, attrs) do
    case SubscriptionPlan.prepare(stored, attrs) do
      {:ok, account_id, changes, verify} ->
        {:ok, %__MODULE__{stored: stored, account_id: account_id, attrs: changes, verify: verify}}

      {:error, _code} = error ->
        error
    end
  end

  defp validate_binding(stored) do
    if ManagedAccount.consistent?(stored), do: :ok, else: {:error, :calendar_conflict}
  end

  defp candidate(stored, attrs) do
    with {:ok, changes} <- public_changes(stored, attrs),
         server = Map.get(changes, :base_url, stored && stored.base_url),
         {:ok, selection} <- selection(stored, attrs, server),
         {:ok, credentials} <- credential_changes(stored, server, attrs) do
      changes = Map.merge(changes, credentials)
      verified_plan(stored, server, changes, selection)
    end
  end

  defp verified_plan(stored, server, changes, selection) do
    with {:ok, verify} <- probe_config(stored, server, changes, selection),
         {:ok, account_id} <- account_id(stored, changes, verify),
         :ok <- validate_choices(stored, account_id, selection, verify) do
      attrs =
        if stored && stored.provider_account_id == account_id,
          do: changes,
          else: Map.put(changes, :provider_account_id, account_id)

      {:ok, %__MODULE__{stored: stored, account_id: account_id, attrs: attrs, verify: verify}}
    end
  end

  defp validate_choices(stored, account_id, selection, verify) do
    with :ok <- ProvisioningWrites.validate_account_move(stored, account_id) do
      paths =
        case {selection, verify} do
          {{:matching, paths}, _verify} -> paths
          {_selection, {_config, paths}} -> paths
          _untouched -> :all
        end

      if is_list(paths),
        do: ProvisioningWrites.validate_held_paths(stored, paths, account_id),
        else: :ok
    end
  end

  defp caldav?(nil, attrs), do: attrs["provider"] == "caldav"

  defp caldav?(%CalendarIntegrationSchema{provider: "caldav"}, attrs),
    do: Map.get(attrs, "provider", "caldav") == "caldav"

  defp caldav?(_stored, _attrs), do: false

  defp public_changes(stored, attrs) do
    with {:ok, name} <- chosen(attrs, "name", stored && stored.name, &validate_name/1),
         {:ok, server} <-
           chosen(attrs, "base_url", stored && stored.base_url, &https_server(&1, stored)),
         active = Map.get(attrs, "enabled", is_nil(stored) or stored.is_active),
         true <- is_boolean(active) do
      desired = %{name: name, base_url: server, is_active: active}

      if stored do
        {:ok, Map.reject(desired, fn {field, value} -> current_value(stored, field) == value end)}
      else
        {:ok, desired}
      end
    else
      _invalid -> :invalid
    end
  end

  defp current_value(stored, :base_url), do: normalize_base_url(stored.base_url)
  defp current_value(stored, field), do: Map.fetch!(stored, field)

  defp chosen(attrs, key, fallback, validator) do
    case Map.fetch(attrs, key) do
      {:ok, supplied} -> validator.(supplied)
      :error when is_binary(fallback) -> {:ok, fallback}
      :error -> :invalid
    end
  end

  defp validate_name(name) do
    if bounded_text?(name) do
      InputProcessor.validate_field(name, IntegrationNameValidator,
        universal_opts: [log_events: false]
      )
    end
  end

  defp https_server(url, stored) do
    with true <- bounded_text?(url),
         {:ok,
          %URI{scheme: "https", host: host, port: port, userinfo: nil, query: nil, fragment: nil}} <-
           URI.new(String.trim(url)),
         true <- is_binary(host) and port in 1..65_535 and not String.contains?(url, "||"),
         {:ok, server} <- CredentialFields.server_url(url, %{}, saved: stored && stored.base_url) do
      {:ok, normalize_base_url(server)}
    else
      _invalid -> :invalid
    end
  end

  defp normalize_base_url(url) do
    # The schema's normalizer strips DAV endpoint aliases and trailing slashes.
    # DNS names are case-insensitive, while collection path spelling is not.
    %URI{host: host} = uri = URI.parse(PathUtils.normalize_base_url(url))
    URI.to_string(%{uri | host: host && String.downcase(host), authority: nil})
  end

  defp credential_changes(%CalendarIntegrationSchema{base_url: server} = stored, server, attrs),
    do: compare_credentials(stored, attrs)

  defp credential_changes(stored, server, attrs) do
    with %CalendarIntegrationSchema{base_url: saved_url} <- stored,
         {:ok, origin} <- ProvisioningDiscovery.https_origin(server),
         {:ok, ^origin} <- ProvisioningDiscovery.https_origin(saved_url) do
      compare_credentials(stored, attrs)
    else
      _new_origin -> explicit_credentials(attrs)
    end
  end

  # Keep both supplied credentials on an origin change even if either has the
  # same value as before. The probe must never fall back to the saved pair.
  defp explicit_credentials(%{"username" => _username, "password" => _password} = attrs),
    do: compare_credentials(nil, attrs)

  defp explicit_credentials(_attrs), do: :invalid

  defp compare_credentials(stored, attrs) do
    Enum.reduce_while([:username, :password], {:ok, %{}}, fn field, {:ok, changes} ->
      case Map.fetch(attrs, Atom.to_string(field)) do
        {:ok, value} -> compare_credential(stored, field, value, changes)
        :error -> {:cont, {:ok, changes}}
      end
    end)
  end

  defp compare_credential(stored, field, value, changes) do
    with true <- bounded_text?(value),
         {:ok, valid} <- validate_credential(field, value) do
      case stored_credential(stored, field) do
        {:ok, current} ->
          edits =
            if Crypto.secure_compare(valid, current),
              do: changes,
              else: Map.put(changes, field, valid)

          {:cont, {:ok, edits}}

        :unavailable ->
          {:cont, {:ok, Map.put(changes, field, valid)}}
      end
    else
      _invalid -> {:halt, :invalid}
    end
  end

  defp validate_credential(:username, value), do: CredentialFields.username(value, %{})
  defp validate_credential(:password, value), do: CredentialFields.password(value, %{})

  defp stored_credential(nil, _field), do: :unavailable

  defp stored_credential(stored, field) do
    ciphertext = Map.fetch!(stored, encrypted_field(field))

    case Encryption.decrypt_with_status(ciphertext) do
      {:ok, value} when is_binary(value) and value != "" -> {:ok, value}
      _missing_or_unreadable -> :unavailable
    end
  end

  defp encrypted_field(:username), do: :username_encrypted
  defp encrypted_field(:password), do: :password_encrypted

  defp selection(stored, attrs, server) do
    case Map.fetch(attrs, "calendar_paths") do
      :error -> {:ok, :unchanged}
      {:ok, paths} -> requested_selection(stored, paths, server)
    end
  end

  defp requested_selection(stored, [_path | _rest] = paths, server) do
    with {:ok, normalized} <- normalize_paths(paths, server),
         {:ok, _validated} <- CredentialFields.calendar_paths(normalized, %{}) do
      if stored && same_selection?(stored, server, normalized),
        do: {:ok, {:matching, normalized}},
        else: {:ok, normalized}
    end
  end

  defp requested_selection(_stored, _paths, _server), do: :invalid

  defp normalize_paths(paths, server) do
    if Enum.all?(paths, &bounded_text?/1) and bounded_text?(Enum.join(paths, ",")) do
      normalize_collection_paths(paths, server)
    else
      :invalid
    end
  end

  defp normalize_collection_paths(paths, server) do
    Enum.reduce_while(paths, {:ok, []}, fn path, {:ok, normalized} ->
      case ProvisioningDiscovery.collection_path(server, path) do
        {:ok, path} -> {:cont, {:ok, [path | normalized]}}
        {:error, :invalid_path} -> {:halt, :invalid}
      end
    end)
  end

  defp same_selection?(stored, server, requested) do
    case normalize_paths(Reconnection.selected_paths(stored), server) do
      {:ok, current} ->
        MapSet.new(current, &UriUtils.safe_decode/1) ==
          MapSet.new(requested, &UriUtils.safe_decode/1)

      _unavailable ->
        false
    end
  end

  defp probe_config(stored, server, changes, selection) do
    if is_nil(stored) or is_list(selection) or connection_changed?(changes) do
      with {:ok, username} <- effective_credential(stored, changes, :username),
           {:ok, password} <- effective_credential(stored, changes, :password),
           true <- https_endpoint?(server, stored),
           config = %{
             base_url: server,
             username: username,
             password: password,
             saved_base_url: stored && stored.base_url
           },
           :ok <- Provider.validate_config(config),
           {:ok, paths} <- verification_paths(stored, selection) do
        {:ok, {config, paths}}
      end
    else
      {:ok, nil}
    end
  end

  defp connection_changed?(changes),
    do: Enum.any?([:base_url, :username, :password], &Map.has_key?(changes, &1))

  defp effective_credential(stored, changes, field) do
    case Map.fetch(changes, field) do
      {:ok, _value} = supplied -> supplied
      :error -> stored_credential(stored, field)
    end
  end

  defp https_endpoint?(server, stored), do: match?({:ok, _url}, https_server(server, stored))

  defp verification_paths(nil, :unchanged), do: {:ok, :all}

  defp verification_paths(stored, :unchanged) do
    normalize_paths(Reconnection.selected_paths(stored), stored.base_url)
  end

  defp verification_paths(_stored, {:matching, paths}), do: {:ok, paths}
  defp verification_paths(_stored, paths), do: {:ok, paths}

  defp account_id(stored, changes, verify) do
    account_id =
      if is_nil(stored) or Map.has_key?(changes, :base_url) or Map.has_key?(changes, :username) do
        {config, _selection} = verify
        Creation.caldav_account_id(config.base_url, config.username)
      else
        stored.provider_account_id
      end

    if is_binary(account_id) and length(String.to_charlist(account_id)) <= 255,
      do: {:ok, account_id},
      else: :invalid
  end

  defp bounded_text?(text),
    do: is_binary(text) and byte_size(text) <= @max_native_input_bytes and String.valid?(text)
end
