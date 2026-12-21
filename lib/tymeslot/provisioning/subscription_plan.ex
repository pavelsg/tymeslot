defmodule Tymeslot.Provisioning.SubscriptionPlan do
  @moduledoc "Validates managed feed declarations and compares them with local subscription state."

  alias Tymeslot.Integrations.Calendar.{
    CalendarIntegrationSchema,
    InputValidation,
    ManagedAccount,
    ProviderConfig,
    ProvisioningWrites
  }

  alias Tymeslot.Integrations.Calendar.Ics.Subscription
  alias Tymeslot.Integrations.Shared.IntegrationNameValidator
  alias Tymeslot.Security.InputProcessor

  @fields ~w(provider name subscription_url enabled)

  @doc "Plans a read-only subscription without fetching the URL or changing any state."
  @spec prepare(CalendarIntegrationSchema.t() | nil, map()) ::
          {:ok, ManagedAccount.target(), map(), :subscription | nil}
          | {:error, :invalid_manifest | :calendar_conflict}
  def prepare(stored, attrs) when is_non_struct_map(attrs) do
    with true <- ProviderConfig.provider_enabled?(:ics_url),
         true <- valid_fields?(attrs, stored),
         {:ok, name} <- name(attrs, stored),
         {:ok, changes, digest, verify} <- connection(stored, attrs, name),
         target = {:ics_url, digest},
         :ok <- ProvisioningWrites.validate_account_move(stored, target) do
      {:ok, target, edits(stored, attrs, name, changes), verify}
    else
      {:error, :calendar_conflict} = conflict -> conflict
      _invalid -> {:error, :invalid_manifest}
    end
  end

  def prepare(_stored, _attrs), do: {:error, :invalid_manifest}

  defp valid_fields?(attrs, stored) do
    Enum.all?(Map.keys(attrs), &(&1 in @fields)) and
      Map.get(attrs, "provider", stored && stored.provider) == "ics_url" and
      is_boolean(Map.get(attrs, "enabled", true))
  end

  defp edits(stored, attrs, name, changes) do
    active = Map.get(attrs, "enabled", is_nil(stored) or stored.is_active)
    desired = Map.merge(changes, %{name: name, is_active: active})
    if stored, do: Map.reject(desired, &unchanged?(stored, &1)), else: desired
  end

  defp name(%{"name" => name}, _stored) when is_binary(name) and byte_size(name) <= 1_000_000 do
    if String.valid?(name) do
      InputProcessor.validate_field(name, IntegrationNameValidator,
        universal_opts: [log_events: false, allow_html: false]
      )
    end
  end

  defp name(attrs, %CalendarIntegrationSchema{name: name})
       when not is_map_key(attrs, "name"), do: {:ok, name}

  defp name(_attrs, _stored), do: :invalid

  defp connection(stored, %{"subscription_url" => url}, name) when is_binary(url) do
    with true <- String.valid?(url),
         {:ok, normalized} <- InputValidation.validate_subscription_url(url),
         {:ok, %URI{userinfo: nil, fragment: nil}} <- URI.new(normalized) do
      digest = Subscription.account_id(normalized)

      case stored do
        %{provider_account_id: ^digest} ->
          {:ok, %{}, digest, nil}

        nil ->
          {:ok, Subscription.attributes(name, normalized, true, false), digest, :subscription}

        _existing ->
          changes =
            name
            |> Subscription.attributes(normalized, true, false)
            |> Map.take([:base_url, :subscription_url, :provider_account_id])

          {:ok, changes, digest, :subscription}
      end
    end
  end

  defp connection(%CalendarIntegrationSchema{provider_account_id: digest}, attrs, _name)
       when not is_map_key(attrs, "subscription_url"), do: {:ok, %{}, digest, nil}

  defp connection(_stored, _attrs, _name), do: :invalid

  defp unchanged?(stored, {field, value}), do: Map.get(stored, field) == value
end
