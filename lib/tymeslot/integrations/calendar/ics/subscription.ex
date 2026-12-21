defmodule Tymeslot.Integrations.Calendar.Ics.Subscription do
  @moduledoc "Builds and verifies read-only feed connections for the dashboard and provisioning."

  alias Tymeslot.Integrations.Calendar.{CalendarEntry, Connection}

  @doc "Identifies a normalized feed URL without storing its path or query in the account key."
  @spec account_id(String.t()) :: String.t()
  def account_id(url) when is_binary(url) do
    :sha256 |> :crypto.hash(url) |> Base.encode16(case: :lower)
  end

  @doc "Builds a new subscription from a validated feed URL and calendar preferences."
  @spec attributes(String.t(), String.t(), boolean(), boolean()) :: map()
  def attributes(name, url, blocks_availability, all_events_busy) do
    %URI{} = uri = URI.parse(url)

    origin =
      URI.to_string(%{uri | authority: nil, userinfo: nil, path: nil, query: nil, fragment: nil})

    %{
      name: name,
      provider: "ics_url",
      base_url: origin,
      subscription_url: url,
      provider_account_id: account_id(url),
      calendar_paths: [],
      calendar_list: [
        %CalendarEntry{
          id: "subscription",
          path: "subscription",
          name: "Subscribed calendar",
          type: "calendar",
          selected: true,
          read_only: true,
          blocks_availability: blocks_availability
        }
      ],
      is_active: true,
      all_events_busy: all_events_busy
    }
  end

  @doc "Checks feed reachability and parsing through the native user-scoped connection budget."
  @spec probe(String.t(), pos_integer()) :: {:ok, String.t()} | {:error, term()}
  def probe(url, user_id),
    do: Connection.probe(:ics_url, %{subscription_url: url}, {:user, user_id})
end
